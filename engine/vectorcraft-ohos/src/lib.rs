//! VectorCraft 的鸿蒙原生宿主。
//!
//! 没有 WebView：ArkTS 的 `XComponent` 把 surface id 交过来，我们解析成 `OHNativeWindow`，
//! wgpu 通过 GLES/EGL 直接渲染进去。编辑器的 UI 仍是桌面 / Web 构建用的同一份
//! `vectorcraft-ui-egui`，只是由我们自己的循环驱动 `logic` / `ui` 两段，而不是 eframe 的 runner。
//!
//! 与 ArkTS 的分工：这里只做「系统能力代理」——文件选择、保存到用户可见位置、打开外链
//! 都排成请求，由 ArkTS 轮询取走并弹系统界面；结果再通过 `open_file` / `place_file` 送回来。

mod ndk;

macro_rules! logi {
    ($($arg:tt)*) => { crate::ndk::log(crate::ndk::LOG_INFO, &format!($($arg)*)) };
}
macro_rules! loge {
    ($($arg:tt)*) => { crate::ndk::log(crate::ndk::LOG_ERROR, &format!($($arg)*)) };
}

use std::path::{Path, PathBuf};
use std::sync::mpsc::{channel, Receiver, Sender, TryRecvError};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;

use egui::{Context, Pos2, RawInput, Rect, Vec2};
use napi_derive_ohos::napi;
use napi_ohos::bindgen_prelude::Buffer;
use raw_window_handle::{OhosDisplayHandle, OhosNdkWindowHandle, RawDisplayHandle, RawWindowHandle};
use vectorcraft_engine::Session as EngineSession;
use vectorcraft_ui_egui::place::PlaceInbox;
use vectorcraft_ui_egui::{Services, VectorcraftApp, i18n};

/// Files handed to the editor by ArkTS (system picker results); `VectorcraftApp::logic`
/// drains them through `Services::inbox`.
type Inbox = Arc<Mutex<Vec<(String, Vec<u8>)>>>;

enum Cmd {
    Resize { width: u32, height: u32, dpi: f32 },
    Stop,
}

struct Session {
    tx: Sender<Cmd>,
    join: std::thread::JoinHandle<()>,
}

static SESSION: OnceLock<Mutex<Option<Session>>> = OnceLock::new();

fn session() -> &'static Mutex<Option<Session>> {
    SESSION.get_or_init(|| Mutex::new(None))
}

/// App sandbox directory (`UIAbilityContext.filesDir`), set from ArkTS before `start`.
static DATA_DIR: Mutex<Option<PathBuf>> = Mutex::new(None);

static INBOX: OnceLock<Inbox> = OnceLock::new();

fn inbox() -> &'static Inbox {
    INBOX.get_or_init(|| Arc::new(Mutex::new(Vec::new())))
}

static PLACE_INBOX: OnceLock<PlaceInbox> = OnceLock::new();

fn place_inbox() -> &'static PlaceInbox {
    PLACE_INBOX.get_or_init(PlaceInbox::default)
}

/// Platform requests only ArkTS can fulfil (system pickers, opening links).
///
/// A poll queue rather than a callback: `Services`' hooks are plain synchronous closures, and
/// blocking the render thread on a modal dialog would freeze the UI while the user browses files.
static REQUESTS: Mutex<Vec<String>> = Mutex::new(Vec::new());

fn request(cmd: String) {
    logi!("[vectorcraft-ohos] request {cmd}");
    REQUESTS.lock().unwrap().push(cmd);
}

/// Drains pending platform requests (called from ArkTS on a short interval).
#[napi]
pub fn take_requests() -> Vec<String> {
    std::mem::take(&mut *REQUESTS.lock().unwrap())
}

/// Tells the native side where it may keep exports (the app sandbox).
#[napi]
pub fn set_data_dir(dir: String) {
    logi!("[vectorcraft-ohos] data dir {dir}");
    *DATA_DIR.lock().unwrap() = Some(PathBuf::from(dir));
}

/// Queues a file (from the ArkTS system picker) for the editor to open.
#[napi]
pub fn open_file(name: String, data: Buffer) -> bool {
    logi!("[vectorcraft-ohos] open_file {name} ({} bytes)", data.len());
    inbox().lock().unwrap().push((name, data.to_vec()));
    true
}

// 0.25 起 `placeFile` 取消：`PlaceArrival.drop` 从 `Option` 变成了必须给目标文档与落点的
// `DropAt`（拖放语义），而「文件 › 置入」已经改走 `Files::pick(purpose = "place")`
// （见下面的 OhosFiles → ArkTS 的 pickFor）。这里只留 `place_inbox` 给画布拖放。

/// Starts (or restarts) native rendering into an `XComponent` surface.
#[napi]
pub fn start(surface_id: f64, width: f64, height: f64, dpi: f64, locale: Option<String>) -> bool {
    stop();

    if let Some(tag) = locale.as_deref().filter(|t| !t.is_empty()) {
        // 系统语言：ArkTS 把设备语言传过来，界面按它选词条（中文设备即简体中文）。
        i18n::set_system_locales(&[tag]);
        logi!("[vectorcraft-ohos] system locale {tag}");
    }

    let surface_id = surface_id as u64;
    let width = width.max(1.0) as u32;
    let height = height.max(1.0) as u32;
    let dpi = if dpi > 0.1 { dpi as f32 } else { 1.0 };

    let (tx, rx) = channel();
    let spawned = std::thread::Builder::new().name("vectorcraft-render".to_owned()).spawn(move || run(surface_id, width, height, dpi, rx));

    match spawned {
        Ok(join) => {
            *session().lock().unwrap() = Some(Session { tx, join });
            true
        }
        Err(err) => {
            logi!("[vectorcraft-ohos] spawn failed: {err}");
            false
        }
    }
}

/// Stops rendering and joins the render thread.
#[napi]
pub fn stop() {
    let taken = session().lock().unwrap().take();
    if let Some(s) = taken {
        let _ = s.tx.send(Cmd::Stop);
        let _ = s.join.join();
    }
}

/// Tells the renderer that the surface changed size.
#[napi]
pub fn resize(width: f64, height: f64, dpi: f64) {
    if let Some(s) = session().lock().unwrap().as_ref() {
        let _ = s.tx.send(Cmd::Resize {
            width: width.max(1.0) as u32,
            height: height.max(1.0) as u32,
            dpi: if dpi > 0.1 { dpi as f32 } else { 1.0 },
        });
    }
}

#[napi]
pub fn is_running() -> bool {
    session().lock().unwrap().is_some()
}

/// Touch input from the ArkTS `XComponent` (`onTouch`), in logical points relative to it.
/// `phase`: 0 = down, 1 = move, 2 = up, 3 = cancel.
#[napi]
pub fn touch(phase: i32, x: f64, y: f64) {
    let kind = match phase {
        0 => TouchKind::Down,
        1 => TouchKind::Move,
        2 => TouchKind::Up,
        _ => TouchKind::Cancel,
    };
    input().lock().unwrap().push(InputEvent::Touch { kind, pos: egui::pos2(x as f32, y as f32) });
}

/// Mouse / stylus (`onMouse`). `phase`: 0 = press, 1 = move, 2 = release, 3 = cancel.
/// `button`: 0 = primary, 1 = secondary, 2 = middle.
#[napi]
pub fn mouse(phase: i32, button: i32, x: f64, y: f64) {
    let kind = match phase {
        0 => TouchKind::Down,
        1 => TouchKind::Move,
        2 => TouchKind::Up,
        _ => TouchKind::Cancel,
    };
    let button = match button {
        1 => egui::PointerButton::Secondary,
        2 => egui::PointerButton::Middle,
        _ => egui::PointerButton::Primary,
    };
    input().lock().unwrap().push(InputEvent::Mouse { kind, button, pos: egui::pos2(x as f32, y as f32) });
}

/// Wheel / trackpad scroll (points).
#[napi]
pub fn wheel(dx: f64, dy: f64, ctrl: bool, shift: bool, alt: bool) {
    let modifiers = egui::Modifiers { ctrl, shift, alt, ..Default::default() };
    input().lock().unwrap().push(InputEvent::Wheel { delta: egui::vec2(dx as f32, dy as f32), modifiers });
}

/// Keyboard. `phase`: 0 = down, 1 = up. `text` is the characters the key produced, if any.
#[napi]
pub fn key(phase: i32, code: i32, ctrl: bool, shift: bool, alt: bool, text: String) {
    let modifiers = egui::Modifiers { ctrl, shift, alt, ..Default::default() };
    if let Some(k) = map_key(code) {
        input().lock().unwrap().push(InputEvent::Key { key: k, pressed: phase == 0, modifiers });
    }
    if !text.is_empty() && !ctrl && !alt {
        input().lock().unwrap().push(InputEvent::Text(text));
    }
}

/// HarmonyOS `KeyCode` (18+) → egui key. Modifiers are carried separately.
fn map_key(code: i32) -> Option<egui::Key> {
    use egui::Key;
    Some(match code {
        2012 => Key::ArrowUp,
        2013 => Key::ArrowDown,
        2014 => Key::ArrowLeft,
        2015 => Key::ArrowRight,
        2049 => Key::Tab,
        2050 => Key::Space,
        2054 => Key::Enter,
        2055 => Key::Backspace,
        2070 => Key::Escape,
        2071 => Key::Delete,
        2062 => Key::Home,
        2063 => Key::End,
        2064 => Key::PageUp,
        2065 => Key::PageDown,
        // KEYCODE_0 .. KEYCODE_9
        c @ 2000..=2009 => [
            Key::Num0,
            Key::Num1,
            Key::Num2,
            Key::Num3,
            Key::Num4,
            Key::Num5,
            Key::Num6,
            Key::Num7,
            Key::Num8,
            Key::Num9,
        ][(c - 2000) as usize],
        // KEYCODE_A .. KEYCODE_Z
        c @ 2017..=2042 => [
            Key::A,
            Key::B,
            Key::C,
            Key::D,
            Key::E,
            Key::F,
            Key::G,
            Key::H,
            Key::I,
            Key::J,
            Key::K,
            Key::L,
            Key::M,
            Key::N,
            Key::O,
            Key::P,
            Key::Q,
            Key::R,
            Key::S,
            Key::T,
            Key::U,
            Key::V,
            Key::W,
            Key::X,
            Key::Y,
            Key::Z,
        ][(c - 2017) as usize],
        _ => return None,
    })
}

/// Committed text from the system IME (the hidden ArkTS `TextInput` proxy).
#[napi]
pub fn ime_text(text: String) {
    if text.is_empty() {
        return;
    }
    input().lock().unwrap().push(InputEvent::Text(text));
}

/// Backspaces from the IME (its own delete key never reaches `onKeyEvent`).
#[napi]
pub fn ime_backspace(count: i32) {
    let mut q = input().lock().unwrap();
    for _ in 0..count.max(0) {
        q.push(InputEvent::Key { key: egui::Key::Backspace, pressed: true, modifiers: egui::Modifiers::default() });
        q.push(InputEvent::Key { key: egui::Key::Backspace, pressed: false, modifiers: egui::Modifiers::default() });
    }
}

/// Whether the editor wants the system keyboard right now (ArkTS shows / hides its hidden input).
#[napi]
pub fn wants_text_input() -> bool {
    *WANTS_TEXT.lock().unwrap()
}

static WANTS_TEXT: Mutex<bool> = Mutex::new(false);

#[derive(Clone, Copy)]
enum TouchKind {
    Down,
    Move,
    Up,
    Cancel,
}

enum InputEvent {
    Touch { kind: TouchKind, pos: Pos2 },
    Mouse { kind: TouchKind, button: egui::PointerButton, pos: Pos2 },
    Wheel { delta: Vec2, modifiers: egui::Modifiers },
    Key { key: egui::Key, pressed: bool, modifiers: egui::Modifiers },
    Text(String),
}

static INPUT: OnceLock<Mutex<Vec<InputEvent>>> = OnceLock::new();

fn input() -> &'static Mutex<Vec<InputEvent>> {
    INPUT.get_or_init(|| Mutex::new(Vec::new()))
}

/// Platform services the editor needs: the system pickers, sandbox writes and link opening.
///
/// Save / export has no desktop dialog here: the bytes land in `<sandbox>/exports/` and ArkTS
/// offers a user-visible location afterwards (and remembers it for later saves).
fn build_services() -> Services {
    let dir = DATA_DIR.lock().unwrap().clone();
    Services {
        // 0.25 起这里不再有 open_async / place_async / open_url：
        // 「打开 / 置入 / 保存」走下面 `OhosFiles`（craft::host::Files），导出仍走 download。
        inbox: Some(inbox().clone()),
        place_inbox: Some(place_inbox().clone()),
        download: Some(Box::new(move |name: &str, bytes: &[u8]| write_export(dir.as_deref(), name, bytes))),
        ..Default::default()
    }
}

/// Writes an export into `<sandbox>/exports/` and asks ArkTS to copy it where the user wants it.
fn write_export(base: Option<&Path>, path: &str, bytes: &[u8]) -> Result<(), String> {
    let base = base.map(Path::to_path_buf).unwrap_or_else(std::env::temp_dir);
    let out = base.join("exports");
    std::fs::create_dir_all(&out).map_err(|e| e.to_string())?;
    let name = Path::new(path).file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or_else(|| "export.svg".to_owned());
    let target = out.join(&name);
    std::fs::write(&target, bytes).map_err(|e| e.to_string())?;
    logi!("[vectorcraft-ohos] wrote {}", target.display());
    request(format!("saveAs:{name}"));
    Ok(())
}

/// 触摸屏的固定标识。ArkTS 只报第一根手指，一个设备 + 一个手指 id 就够。
const TOUCH_DEVICE: egui::TouchDeviceId = egui::TouchDeviceId(0);
const TOUCH_FINGER: egui::TouchId = egui::TouchId(0);

/// HarmonyOS 的系统字库文件清单（`/system/fonts` 下的 ttf/ttc/otf）。
///
/// 签名是上游要求的 `fn() -> Vec<String>`（函数指针，不是闭包）。0.25 的
/// `system_font_dirs()` 会并上这份列表，所以不必再改上游的 `fontdb/dirs.rs`。
fn ohos_system_fonts() -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    if let Ok(entries) = std::fs::read_dir("/system/fonts") {
        for entry in entries.flatten() {
            let path = entry.path();
            let is_font = path
                .extension()
                .and_then(|e| e.to_str())
                .map(|e| matches!(e.to_ascii_lowercase().as_str(), "ttf" | "ttc" | "otf" | "otc"))
                .unwrap_or(false);
            if is_font {
                out.push(path.to_string_lossy().to_string());
            }
        }
    }
    out
}

/// 界面的中文字面：鸿蒙把系统字体全放在 `/system/fonts`，而 craft 0.25 的按需补字形
/// （`SystemCandidates`）只认 Linux/Windows/macOS 的**硬编码**路径表，`/system/fonts` 一条都不在
/// 里面 —— 于是语言切到中文后整屏变成豆腐块（拉丁字母正常，因为那来自 craft 自带面）。
///
/// 这里直接把系统的中文面读进来当 App 面挂到 proportional / semibold 上。20 MB 只读一次并缓存，
/// 各面共享同一份 `Arc` 字节，不会重复占内存。
fn ohos_cjk_face() -> Option<egui::FontData> {
    static FACE: std::sync::OnceLock<Option<Vec<u8>>> = std::sync::OnceLock::new();
    let bytes = FACE.get_or_init(|| {
        // 按「简体优先」挑：SC → Harboll/系统默认 → TC（繁体面同样覆盖常用简体字）。
        const CANDIDATES: [&str; 3] = [
            "/system/fonts/HarmonyOS_Sans_SC.ttf",
            "/system/fonts/HarmonyOS_Sans.ttf",
            "/system/fonts/HarmonyOS_Sans_TC.ttf",
        ];
        for path in CANDIDATES {
            match std::fs::read(path) {
                Ok(bytes) => {
                    logi!("[vectorcraft-ohos] ui CJK face {path} ({} bytes)", bytes.len());
                    return Some(bytes);
                }
                Err(err) => logi!("[vectorcraft-ohos] ui CJK face {path}: {err}"),
            }
        }
        loge!("[vectorcraft-ohos] 没找到系统中文面，界面中文会显示成方框");
        None
    });
    bytes.clone().map(egui::FontData::from_owned)
}

/// 界面字体栈：官方 `configure_ui_fonts`（自带 craft 面 + 按需补字形）之上再补一个中文面。
///
/// 必须每帧检查语言是否变了 —— craft 的 `follow_language` 在语言切换时会用
/// `SystemCandidates` 重建一套（把我们补的面丢掉），所以这里也照它的样子重建一遍。
fn ui_fonts_for(ctx: &Context, lang: vectorcraft_ui_egui::i18n::Lang) -> craft::ui::fonts::UiFonts<'static> {
    use craft::ui::fonts::{FontRef, SEMIBOLD};
    let fonts = vectorcraft_ui_egui::configure_ui_fonts(ctx, lang, None);
    match ohos_cjk_face() {
        Some(data) => fonts.app_face("ohos-cjk", data, &[FontRef::proportional(), FontRef::named(SEMIBOLD)]),
        None => fonts,
    }
}

/// 把一个按下/移动/抬起翻成 egui 的指针事件。触摸固定走主键，鼠标带上真实按键
/// （右键要能弹出引擎自己的上下文菜单）。
///
/// 触摸还要**额外**上报 [`egui::Event::Touch`]（egui 文档要求触摸屏两者都报）：egui 只有
/// 收到过 Touch 事件才会把 `has_touch_screen()` 翻成真，而所有 `ScrollArea` 的
/// 「拖内容滚动」默认挂在它上面（`DragScroll::OnTouch`）—— 缺了这条，菜单、下拉列表、
/// 侧栏面板都只能去抓那 6px 的滚动条，手指在列表上滑动毫无反应。
fn pointer(events: &mut Vec<egui::Event>, kind: TouchKind, button: egui::PointerButton, pos: Pos2, finger: Option<egui::TouchId>) {
    if let Some(id) = finger {
        let phase = match kind {
            TouchKind::Down => egui::TouchPhase::Start,
            TouchKind::Move => egui::TouchPhase::Move,
            TouchKind::Up => egui::TouchPhase::End,
            TouchKind::Cancel => egui::TouchPhase::Cancel,
        };
        events.push(egui::Event::Touch { device_id: TOUCH_DEVICE, id, phase, pos, force: None });
    }
    match kind {
        TouchKind::Down => {
            events.push(egui::Event::PointerMoved(pos));
            events.push(egui::Event::PointerButton { pos, button, pressed: true, modifiers: egui::Modifiers::default() });
        }
        TouchKind::Move => events.push(egui::Event::PointerMoved(pos)),
        TouchKind::Up => {
            events.push(egui::Event::PointerButton { pos, button, pressed: false, modifiers: egui::Modifiers::default() });
        }
        TouchKind::Cancel => events.push(egui::Event::PointerGone),
    }
}

fn run(surface_id: u64, mut width: u32, mut height: u32, mut dpi: f32, rx: Receiver<Cmd>) {
    let window = ndk::create_native_window(surface_id);
    if window.is_null() {
        loge!("[vectorcraft-ohos] no native window for surface {surface_id}");
        return;
    }
    let Some(handle) = core::ptr::NonNull::new(window).map(OhosNdkWindowHandle::new) else {
        return;
    };

    let instance =
        wgpu::Instance::new(wgpu::InstanceDescriptor { backends: wgpu::Backends::GL, ..wgpu::InstanceDescriptor::new_without_display_handle() });

    let surface = match unsafe {
        instance.create_surface_unsafe(wgpu::SurfaceTargetUnsafe::RawHandle {
            raw_display_handle: Some(RawDisplayHandle::Ohos(OhosDisplayHandle::new())),
            raw_window_handle: RawWindowHandle::OhosNdk(handle),
        })
    } {
        Ok(surface) => surface,
        Err(err) => {
            loge!("[vectorcraft-ohos] create_surface failed: {err}");
            return;
        }
    };

    let adapter = match pollster::block_on(instance.request_adapter(&wgpu::RequestAdapterOptions {
        power_preference: wgpu::PowerPreference::HighPerformance,
        force_fallback_adapter: false,
        compatible_surface: Some(&surface),
        apply_limit_buckets: false,
    })) {
        Ok(adapter) => adapter,
        Err(err) => {
            loge!("[vectorcraft-ohos] no adapter: {err}");
            return;
        }
    };
    let info = adapter.get_info();
    logi!("[vectorcraft-ohos] adapter '{}' backend {:?}", info.name, info.backend);

    let (device, queue) = match pollster::block_on(adapter.request_device(&wgpu::DeviceDescriptor {
        label: Some("vectorcraft-ohos"),
        required_features: wgpu::Features::empty(),
        required_limits: adapter.limits(),
        experimental_features: wgpu::ExperimentalFeatures::disabled(),
        memory_hints: wgpu::MemoryHints::default(),
        trace: wgpu::Trace::Off,
    })) {
        Ok(pair) => pair,
        Err(err) => {
            loge!("[vectorcraft-ohos] request_device failed: {err}");
            return;
        }
    };

    let caps = surface.get_capabilities(&adapter);
    if caps.formats.is_empty() {
        loge!("[vectorcraft-ohos] surface reported no formats");
        return;
    }
    let format = caps.formats[0];
    let alpha_mode = caps.alpha_modes.first().copied().unwrap_or(wgpu::CompositeAlphaMode::Auto);
    let present_mode = if caps.present_modes.contains(&wgpu::PresentMode::Fifo) { wgpu::PresentMode::Fifo } else { caps.present_modes[0] };
    let mut config = wgpu::SurfaceConfiguration {
        usage: wgpu::TextureUsages::RENDER_ATTACHMENT,
        format,
        color_space: wgpu::SurfaceColorSpace::Auto,
        width,
        height,
        present_mode,
        alpha_mode,
        view_formats: vec![],
        desired_maximum_frame_latency: 2,
    };
    surface.configure(&device, &config);

    let ctx = Context::default();
    // 系统字库注入要在 `VectorcraftApp::new` 之前（它一进去就 `FontDb::global().scan_in_background()`）。
    // 0.25 的 `system_font_dirs()` 会并上 `platform_font_files()`，所以在这里列出 /system/fonts
    // 即可，画布与导出共用这份字体库 —— 生僻字不再是空白。
    vectorcraft_text::set_platform_font_files(ohos_system_fonts);
    let mut session = EngineSession::new();
    // 我们把触摸如实上报成 Touch 事件（见 pointer），于是 egui 认这是一块触摸屏，引擎就会
    // 自动把工作区切成为触屏设计的「触控」——它会把对齐面板浮在画布上，和桌面版那套
    // 用户已经用惯的布局差很多。这里只关掉「自动切」，拖内容滚动照旧；想在偏好设置里
    // 打开「启用触控工作区」也仍然有效（`sync_touch_workspace` 看的是这份 prefs）。
    session.prefs.touch_workspace = false;
    let mut app = VectorcraftApp::new(session, build_services());
    // 0.25：文件选择器从 `Services` 挪到了 `craft::host::Host`。`host` 是公开字段，
    // 用 `with_files` 只换掉文件服务、保留它自己建好的 i18n/settings/jobs —— 不用给上游打补丁。
    app.host = Arc::new(app.host.with_files(files().clone()));
    // 0.25 起 craft 的运行时必须由宿主**自己装一次**（eframe 宿主在 `app::run` 里装），
    // 而且必须在 App 建好之后装：字体栈要按 `app.ui_language()` 选（CJK 行靠它决定）。
    //
    // 不装的话：`frame_input` 返回的语言/host 没人接收、指针事件也进不了 craft 的输入插件，
    // 菜单、按钮、面板一律点不动 —— 界面看着完全正常却全是死的。
    // 鸿蒙没有 winit 那套窗口系统，用 `NoWindows`（指针位置/显示器信息一律“不知道”）。
    let mut lang = app.ui_language();
    let fonts = ui_fonts_for(&ctx, lang);
    let spec = craft::ui::InstallSpec::new(craft::host::target::ShellInfo::default(), Arc::new(craft::window::system::NoWindows));
    match craft::ui::shell::embed::install(&ctx, spec, &fonts) {
        Ok(_stack) => logi!("[vectorcraft-ohos] craft runtime installed (ui language {lang:?})"),
        Err(err) => {
            loge!("[vectorcraft-ohos] runtime install failed: {err}");
            return;
        }
    }
    logi!("[vectorcraft-ohos] surface {}x{} @{dpi:.2}x, {format:?}, present {present_mode:?}", width, height);

    let renderer = Arc::new(egui::mutex::RwLock::new(egui_wgpu::Renderer::new(&device, format, egui_wgpu::RendererOptions::default())));

    let mut frames: u64 = 0;
    let mut skipped: u64 = 0;
    // 上一帧有手指抬起，下一帧要给 egui 补一个 `PointerGone`（见事件循环里的说明）。
    let mut pending_gone = false;
    // 最后一次「按下」的位置（跨帧保留）：判断软键盘该不该弹，见下面 WANTS_TEXT 的赋值。
    let mut last_press: Option<Pos2> = None;

    'render: loop {
        loop {
            match rx.try_recv() {
                Ok(Cmd::Stop) => break 'render,
                Ok(Cmd::Resize { width: w, height: h, dpi: d }) => {
                    width = w;
                    height = h;
                    dpi = d;
                    config.width = w;
                    config.height = h;
                    surface.configure(&device, &config);
                }
                Err(TryRecvError::Empty) => break,
                Err(TryRecvError::Disconnected) => break 'render,
            }
        }

        let mut events: Vec<egui::Event> = Vec::new();
        // 上一帧触摸抬起过：先告诉 egui 指针已经离开。egui 的 `pointer.delta()` 是「本帧位置
        // − 上一帧位置」，而手指抬起后它的指针仍停在旧处，下一次按下（常常离得很远）就会把
        // 这一段距离算成一帧内的大位移；触摸屏上 ScrollArea 的「拖内容滚动」正吃这个 delta，
        // 于是手指刚碰上去列表就自己窜一段、还带橡皮筋回弹。清掉旧位置后按下那帧的 delta 才是 0。
        // 只能晚一帧发：抬起那一帧要是没了 interact_pos，点外部关闭下拉/浮层的判定会失效。
        if pending_gone {
            events.push(egui::Event::PointerGone);
            pending_gone = false;
        }
        for ev in input().lock().unwrap().drain(..) {
            match ev {
                InputEvent::Touch { kind, pos } => {
                    // 抬起/取消后的下一帧补一个 PointerGone（见上）。
                    pending_gone |= matches!(kind, TouchKind::Up | TouchKind::Cancel);
                    if matches!(kind, TouchKind::Down) {
                        last_press = Some(pos);
                    }
                    pointer(&mut events, kind, egui::PointerButton::Primary, pos, Some(TOUCH_FINGER))
                }
                InputEvent::Mouse { kind, button, pos } => {
                    if matches!(kind, TouchKind::Down) {
                        last_press = Some(pos);
                    }
                    pointer(&mut events, kind, button, pos, None)
                }
                InputEvent::Wheel { delta, modifiers } => events.push(egui::Event::MouseWheel {
                    unit: egui::MouseWheelUnit::Point,
                    delta,
                    phase: egui::TouchPhase::Move,
                    modifiers,
                    // egui 0.37 起滚轮事件要标明来源。我们是从 ArkTS 的双指手势合成出来的，
                    // 既不是物理滚轮也不是触控板，按「平台未说明」上报，保持旧行为。
                    source: egui::MouseWheelSource::Unknown,
                }),
                InputEvent::Key { key, pressed, modifiers } => {
                    events.push(egui::Event::Key { key, physical_key: None, pressed, repeat: false, modifiers })
                }
                InputEvent::Text(text) => events.push(egui::Event::Text(text)),
            }
        }

        let mut raw_input = RawInput {
            screen_rect: Some(Rect::from_min_size(Pos2::ZERO, Vec2::new(width as f32 / dpi, height as f32 / dpi))),
            events,
            ..Default::default()
        };
        // egui reads the density from the root viewport's info; setting it only through
        // `Context::set_pixels_per_point` is overwritten on the next pass.
        raw_input
            .viewports
            .insert(egui::ViewportId::ROOT, egui::ViewportInfo { native_pixels_per_point: Some(dpi), ..Default::default() });
        // egui 0.37 起这个钩子要先拿到 Context（它在里面读视口与像素密度）。
        app.raw_input(&ctx, &mut raw_input);
        // 0.25：`VectorcraftApp::logic` 已并入 `app.ui`，但每帧仍要先过 craft 的 embed 层 ——
        // 它把上一帧收集到的菜单命令、字体预览结束等 `FrameOutput` 交给 `frame_input`，
        // 并把我们的 Host（含 Files）安装进 Context。漏了这一步，菜单点了不执行、文件对话框也不开。
        craft::ui::shell::embed::before_input(&ctx, |out| app.frame_input(out));
        // 0.25 的官方宿主（eframe 的 `logic`）每帧都会调 `app.tick`：界面语言就在里面
        // （`i18n::set_current`）、还有后台保存/导出、插件事件、恢复、字体与剪贴板轮询、
        // 偏好持久化。漏掉它 → 整屏英文、标题豆腐块、后台任务永不推进。
        app.tick(&ctx);
        // craft 的 `follow_language` 在语言切换时会用系统候选重建字体栈（把宿主补的中文面丢掉），
        // 所以切语言后这里再装一次。
        if app.ui_language() != lang {
            lang = app.ui_language();
            logi!("[vectorcraft-ohos] ui language -> {lang:?}");
            ui_fonts_for(&ctx, lang).install(&ctx);
        }

        let output = ctx.run_ui(raw_input, |ui| {
            app.ui(ui);
        });

        // 两类文字输入都要唤起系统输入法：
        // 1. egui 自己的输入控件（各种对话框里的单行/多行框）—— egui 有控件焦点即成立；
        // 2. 文字工具在画布上的就地输入 —— 那是引擎自己的插入符，egui 没有任何控件持有焦点，
        //    只看 `egui_wants_keyboard_input()` 会永远拿到 false（这正是「呼不出虚拟键盘」的原因）。
        // 软键盘只在两种情况下出现：
        //  ① 文字工具在画布上等输入（引擎自己的插入符，egui 没有控件持有焦点）；
        //  ② egui 里有控件持有键盘焦点，**而且**那个控件就是用户刚点中的那一个。
        // ② 的第二半是关键：新建文档面板一打开就自动聚焦名称字段，若照「有人持有焦点」就弹键盘，
        // 键盘会直接盖住右侧的预设详情。用户去点那个字段时，按下的位置落在它的矩形内，才弹。
        let wants_text = if app.session.tool_wants_text() {
            true
        } else if ctx.egui_wants_keyboard_input() {
            match (last_press, ctx.memory(|m| m.focused())) {
                (Some(pos), Some(id)) => ctx.read_response(id).is_some_and(|r| r.rect.expand(6.0).contains(pos)),
                _ => false,
            }
        } else {
            false
        };
        *WANTS_TEXT.lock().unwrap() = wants_text;

        let jobs = ctx.tessellate(output.shapes, output.pixels_per_point);

        // Font atlas and image textures arrive as deltas; without this the glyph meshes sample an
        // empty atlas and every label renders invisible.
        let mut ui_renderer = renderer.write();
        for (id, deltas) in &output.textures_delta.set {
            for delta in deltas {
                ui_renderer.update_texture(&device, &queue, *id, delta);
            }
        }
        for id in &output.textures_delta.free {
            ui_renderer.free_texture(id);
        }

        let screen = egui_wgpu::ScreenDescriptor { size_in_pixels: [width, height], pixels_per_point: output.pixels_per_point };
        let mut encoder = device.create_command_encoder(&wgpu::CommandEncoderDescriptor { label: Some("vectorcraft-ohos") });
        let staged = ui_renderer.update_buffers(&device, &queue, &mut encoder, &jobs, &screen);

        let frame = match surface.get_current_texture() {
            wgpu::CurrentSurfaceTexture::Success(frame) | wgpu::CurrentSurfaceTexture::Suboptimal(frame) => frame,
            wgpu::CurrentSurfaceTexture::Timeout | wgpu::CurrentSurfaceTexture::Occluded => {
                skipped += 1;
                if skipped % 60 == 1 {
                    logi!("[vectorcraft-ohos] surface not ready (timeout/occluded) x{skipped}");
                }
                std::thread::sleep(Duration::from_millis(4));
                continue;
            }
            wgpu::CurrentSurfaceTexture::Outdated => {
                logi!("[vectorcraft-ohos] surface outdated, reconfiguring");
                surface.configure(&device, &config);
                continue;
            }
            wgpu::CurrentSurfaceTexture::Lost | wgpu::CurrentSurfaceTexture::Validation => {
                loge!("[vectorcraft-ohos] surface lost/invalid, stopping");
                break;
            }
        };

        let view = frame.texture.create_view(&wgpu::TextureViewDescriptor::default());
        {
            let mut pass = encoder
                .begin_render_pass(&wgpu::RenderPassDescriptor {
                    label: Some("egui"),
                    color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                        view: &view,
                        resolve_target: None,
                        ops: wgpu::Operations {
                            load: wgpu::LoadOp::Clear(wgpu::Color { r: 0.05, g: 0.06, b: 0.09, a: 1.0 }),
                            store: wgpu::StoreOp::Store,
                        },
                        depth_slice: None,
                    })],
                    depth_stencil_attachment: None,
                    timestamp_writes: None,
                    occlusion_query_set: None,
                    multiview_mask: None,
                })
                .forget_lifetime();
            ui_renderer.render(&mut pass, &jobs, &screen);
        }

        queue.submit(staged.into_iter().chain(std::iter::once(encoder.finish())));
        queue.present(frame);

        frames += 1;
        if frames % 120 == 0 {
            logi!("[vectorcraft-ohos] presented {frames} frames (skipped {skipped}), primitives {}", jobs.len());
        }
        std::thread::sleep(Duration::from_millis(16));
    }

    logi!("[vectorcraft-ohos] render loop stopped after {frames} frames");
}

// ==================== 0.25 的文件选择器（craft::host::Files） ====================
//
// 上游 0.25 把「打开 / 置入 / 保存」从 `Services` 搬进了 craft::host：引擎要弹系统对话框时调
// `Files::pick` / `Files::save` 拿一个票号，之后每帧 `file_asks::poll` 用 `take_answer` 取结果。
// 系统选择器只能在 ArkTS 侧弹，所以这一层只做三件事：
//   1. 把请求翻成一条文本消息排进 `request()` 通道（ArkTS 每 80ms 轮询）；
//   2. 保存时先把字节写进沙箱 `exports/`，由 ArkTS 复制到用户选的位置；
//   3. ArkTS 办完调下面的 `pick_*` 回报，答案存进 `answers` 等引擎来取。
//
// 协议（冒号分隔；鸿蒙文件名不允许冒号，保存名取最后一段即可）：
//   打开 `pickOpen:<id>:<place 0|1>:<many 0|1>`，保存 `pickSave:<id>:<exports 里的文件名>`。
// 回报：`pickContents` / `pickSaved` / `pickCancel` / `pickFailed`。
//
// 「打开」回答 `Picked::Contents`（文件名 + 字节）而不是路径：鸿蒙上用户选的是 SAF uri，
// Rust 侧没有可重开的文件路径，而引擎的 `file_asks::open_params` 对 Contents 会生成
// `{name, dataBase64}` —— 与 0.24 时 `openFile(name, bytes)` 走的是同一条打开路径，
// 位图照旧由引擎按图片尺寸新建文档，矢量照旧按矢量打开。

use craft::host::{FileError, Files, PickAnswer, PickId, PickKind, PickRequest, Picked, PendingPick, WriteIntent};
use std::collections::HashMap;

struct OhosFiles {
    state: Mutex<FilesState>,
}

#[derive(Default)]
struct FilesState {
    next: u64,
    /// 还没回答的请求，按发出顺序（`pending_pick` 要最老那个）。
    pending: Vec<(PickId, PickRequest, bool)>,
    answers: Vec<PickAnswer>,
    last_folders: HashMap<String, PathBuf>,
    /// 多选时先收集在这里，`pick_commit` 一次性变成答案。
    /// 否则引擎可能在两次 N-API 调用之间就把第一个文件的答案取走，后面的图被丢掉。
    staging: HashMap<u64, Vec<(String, Vec<u8>)>>,
}

static FILES: OnceLock<Arc<OhosFiles>> = OnceLock::new();

fn files() -> &'static Arc<OhosFiles> {
    FILES.get_or_init(|| Arc::new(OhosFiles { state: Mutex::new(FilesState::default()) }))
}

impl OhosFiles {
    fn queue(&self, request: PickRequest, saving: bool, sandbox_name: Option<String>) -> PickId {
        let id = {
            let mut st = self.state.lock().unwrap();
            st.next += 1;
            let id = PickId(st.next);
            st.pending.push((id, request.clone(), saving));
            id
        };
        if saving {
            // 参数名 request 遮蔽了同模块的 `request()` 函数，这里显式走 crate 路径。
            crate::request(format!("pickSave:{}:{}", id.0, sandbox_name.unwrap_or_default()));
        } else {
            let place = if request.purpose == "place" { 1 } else { 0 };
            // OpenMany（多文档打开、多图置入）：ArkTS 选多个，逐个回报，answer() 合并成一条。
            let many = if matches!(request.kind, PickKind::OpenMany) { 1 } else { 0 };
            crate::request(format!("pickOpen:{}:{}:{}", id.0, place, many));
        }
        id
    }

    fn answer(&self, id: u64, picked: Picked) {
        let mut st = self.state.lock().unwrap();
        let Some(pos) = st.pending.iter().position(|(i, _, _)| i.0 == id) else {
            return; // 已被 forget（文档关了等），答案直接丢
        };
        let (_, request, _) = st.pending.remove(pos);
        if let Some(p) = picked.first_path()
            && let Some(dir) = p.parent()
            && !dir.as_os_str().is_empty()
        {
            st.last_folders.insert(request.purpose.clone(), dir.to_path_buf());
        }
        st.answers.push(PickAnswer { id: PickId(id), request, picked });
    }
}

fn file_error(e: std::io::Error) -> FileError {
    FileError::Other(e.to_string())
}

impl Files for OhosFiles {
    fn pick(&self, request: PickRequest) -> PickId {
        self.queue(request, false, None)
    }

    fn take_answer(&self, id: PickId) -> Option<Picked> {
        let mut st = self.state.lock().unwrap();
        let pos = st.answers.iter().position(|a| a.id == id)?;
        Some(st.answers.remove(pos).picked)
    }

    fn forget(&self, id: PickId) {
        let mut st = self.state.lock().unwrap();
        st.pending.retain(|(i, _, _)| *i != id);
        st.answers.retain(|a| a.id != id);
        st.staging.remove(&id.0);
    }

    fn pending_pick(&self) -> Option<PendingPick> {
        let st = self.state.lock().unwrap();
        st.pending.first().map(|(_, request, _)| PendingPick { request: request.clone(), sheet: false })
    }

    fn read(&self, path: &Path) -> Result<Vec<u8>, FileError> {
        std::fs::read(path).map_err(file_error)
    }

    fn write(&self, path: &Path, bytes: &[u8], _intent: WriteIntent) -> Result<bool, FileError> {
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent).map_err(file_error)?;
        }
        std::fs::write(path, bytes).map_err(file_error)?;
        // 写回的是沙箱 exports/ 里的文件（用户之前选过目的地的那次保存）：同样要同步出去，
        // 否则 Ctrl+S 只更新了沙箱副本，用户那份不动。
        let exports = DATA_DIR.lock().unwrap().as_ref().map(|d| Path::new(d).join("exports"));
        if exports.as_ref().is_some_and(|e| path.starts_with(e))
            && let Some(name) = path.file_name()
        {
            request(format!("saveAs:{}", name.to_string_lossy()));
        }
        Ok(false)
    }

    fn exists(&self, path: &Path) -> bool {
        path.exists()
    }

    fn last_folder(&self, purpose: &str) -> Option<PathBuf> {
        self.state.lock().unwrap().last_folders.get(purpose).cloned()
    }

    fn save(&self, request: PickRequest, bytes: Vec<u8>) -> PickId {
        // 字节已经在 Rust 手里：先落到沙箱 exports/，ArkTS 弹「保存到」选择器后复制出去。
        let name = request
            .file_name
            .as_deref()
            .and_then(|n| Path::new(n).file_name())
            .map(|n| n.to_string_lossy().to_string())
            .unwrap_or_else(|| "Untitled.vc".to_owned());
        let base = DATA_DIR.lock().unwrap().clone().map(PathBuf::from).unwrap_or_else(std::env::temp_dir);
        let out = base.join("exports");
        let written = std::fs::create_dir_all(&out).and_then(|()| std::fs::write(out.join(&name), &bytes));
        if let Err(e) = written {
            // 沙箱都写不进去就别排队了：直接留一个 Failed 答案，引擎下一帧取走报错。
            let mut st = self.state.lock().unwrap();
            st.next += 1;
            let id = PickId(st.next);
            st.answers.push(PickAnswer { id, request: request.clone(), picked: Picked::Failed(e.to_string()) });
            return id;
        }
        self.queue(request, true, Some(name))
    }

    /// 我们确实能弹系统选择器（ArkTS 侧）。注意回答用的是 `Contents` 而不是可重开的路径，
    /// 这个 flag 在上游是「有没有选择器」的门禁：`file_asks::can` 为 false 时「打开/保存」
    /// 菜单项直接不可用，所以必须为 true。
    fn can_pick(&self) -> bool {
        true
    }

    /// 不是浏览器：保存是写文件 + ArkTS 复制，不是触发一次下载。
    fn browser_saves(&self) -> bool {
        false
    }
}

/// ArkTS 选好了要打开/置入的文件：先把字节收进 staging。
/// 多选时连续调用多次，最后必须调一次 `pick_commit` 才会交给引擎。
#[napi]
pub fn pick_contents(id: f64, name: String, data: Buffer) {
    let f = files();
    let mut st = f.state.lock().unwrap();
    st.staging.entry(id as u64).or_default().push((name, data.to_vec()));
}

/// 这一票的文件都读完了：一次性作为 `Picked::Contents` 交给引擎。
/// 一个都没读出来（staging 为空）按取消处理，原因 ArkTS 已经 toast 过。
#[napi]
pub fn pick_commit(id: f64) {
    let f = files();
    let collected = { f.state.lock().unwrap().staging.remove(&(id as u64)) };
    match collected {
        Some(v) if !v.is_empty() => f.answer(id as u64, Picked::Contents(v)),
        _ => f.answer(id as u64, Picked::Cancelled),
    }
}

/// ArkTS 已把沙箱文件复制到用户选定的位置。`path` 记沙箱路径 —— 引擎把它存成文档的
/// session path，之后 Ctrl+S 走 `Files::write` 写回这里，我们再同步到用户那份。
#[napi]
pub fn pick_saved(id: f64, path: String) {
    files().answer(id as u64, Picked::Saved { path: PathBuf::from(path), file_type: None });
}

/// 用户在选择器里点了取消。
#[napi]
pub fn pick_cancel(id: f64) {
    files().answer(id as u64, Picked::Cancelled);
}

/// 选择器打不开、或复制失败。
#[napi]
pub fn pick_failed(id: f64, message: String) {
    files().answer(id as u64, Picked::Failed(message));
}
