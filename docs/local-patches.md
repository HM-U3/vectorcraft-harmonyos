# 本地补丁清单（升级上游时必须保留）

这份文档只回答一个问题：**从上游拉新版本时，哪些本地改动不能被覆盖、丢了会有什么症状、怎么确认它还在。**

这些点不属于"上游功能"，而是鸿蒙适配层与交互手感上的修复。过去出现过几次"改好 → 升级 →
又坏了 → 再改一遍"的循环，原因都一样：重新对齐上游时按新代码重写了一遍，顺手把这些补丁抹平了。
所以每一条都配一个**稳定锚点**（一段字符串，不是行号）和一句可复现的验证。

---

## 0. 升级上游的固定动作

```bash
# 1) 拉源码、对版本（这一步会覆盖 crates/ 与 apps/vectorcraft 里的文件）
# 2) 复核中文补丁：落点一定会漂，必须重新生成并验过
cd <源码树> && git apply --check <本工程>/tools/build_engine_zh/engine-zh.patch
# 3) 编 so（12 分钟左右的增量）
bash tools/build_engine_native/build_ohos.sh <源码树>
# 4) 逐条核对本文件列出的补丁
python tools/check-local-patches.py
# 5) 真机回归（下面每条都写了验什么）
```

`check-local-patches.py` 只做字符串核对：**在位 / 丢失 / 漂移**。它通过不等于功能正确
（比如符号取反对了但幅度不对），但能把"整条补丁被抹掉"这种事故拦在打包之前。

---

## 1. 鸿蒙宿主 `engine/vectorcraft-ohos/src/lib.rs`

宿主是把 ArkTS 的触摸、滚轮、IME 事件翻译成 egui 事件的地方。它对上游 crate 只读不写，
但**一旦宿主被"照新代码重写一遍"，下面四条最容易一起消失**，而且症状都像"上游 bug"。

### P1 触摸要双报：`PointerButton` + `Event::Touch`

| 项 | 内容 |
|---|---|
| 锚点 | `const TOUCH_FINGER: egui::TouchId` / `fn pointer(... finger: Option<egui::TouchId>)` / `egui::Event::Touch {` |
| 丢了会怎样 | egui 从没收到过 Touch，`has_touch_screen()` 恒为 false，`ScrollArea` 的拖内容滚动（`DragScroll::OnTouch`，默认值）全部不生效 —— **菜单、导出格式下拉、图层面板只能用那根 6px 滚动条**，手指在列表上滑毫无反应 |
| 改法要点 | 触摸事件**额外** push 一条 `Event::Touch{device_id, id, phase, pos, force: None}`；egui 文档要求触摸屏两者都报。device/finger 用固定常量即可（ArkTS 只报第一根手指） |
| 验证 | 手指按住文件菜单不动 → 内容不能位移；在菜单上滑 → 能滚到"退出"；导出为 → 格式下拉能滑到 EPS/DXF |

### P2 抬起后的下一帧补 `PointerGone`

| 项 | 内容 |
|---|---|
| 锚点 | `let mut pending_gone = false;` / `events.push(egui::Event::PointerGone);` |
| 丢了会怎样 | `pointer.delta()` 是「本帧位置 − 上一帧位置」。手指抬起后 egui 的指针还停在旧处，下次按下跳到别处时整段距离被算成**一帧内的大位移**，滚动容器直接吃它 —— 症状是**手指刚碰到列表，列表自己窜一段**（还带橡皮筋回弹，实测 178px） |
| 改法要点 | 抬起/取消后的**下一帧**发 `PointerGone`。不能同帧（抬起当帧没了 `interact_pos`，「点空白关闭下拉」判定会失效），也不能只在 Down 前发（`old_pos` 在 `begin_pass` 一开始就取好了） |
| 验证 | 按住任意菜单/下拉列表中部 1.2s → 内容一像素不动 |

### P3 关掉「自动切触控工作区」

| 项 | 内容 |
|---|---|
| 锚点 | `session.prefs.touch_workspace = false;` |
| 丢了会怎样 | P1 生效后 egui 认到触摸屏，引擎 `sync_touch_workspace` 会自动把工作区切成「触控」，把对齐面板浮在画布上 —— 和用户用惯的「基本功能」布局差很多，看起来像"升级后界面被改乱了" |
| 改法要点 | 只关"自动切"，**不要动 `has_touch_screen`**，也不要禁掉拖内容滚动；偏好设置里手动打开「触控工作区」仍然有效（它读同一份 prefs） |
| 验证 | 启动后右上角工作区仍是「基本功能」，画布上没有漂浮的对齐面板 |

### P4 软键盘要看两路输入，不能只看 egui 控件焦点

| 项 | 内容 |
|---|---|
| 锚点 | `ctx.egui_wants_keyboard_input() \|\| app.session.tool_wants_text()` |
| 丢了会怎样 | 文字工具在画布上的就地输入用的是**引擎自己的插入符**，egui 没有任何控件持有焦点 → 只看 `egui_wants_keyboard_input()` 永远是 false → **虚拟键盘弹不出来**，画布上打不了字 |
| 验证 | 点画布落一个文字对象 → 系统软键盘弹出；对话框里的输入框同样能弹 |

---

## 2. ArkTS 界面 `entry/src/main/ets/pages/Index.ets`

### P5 滚轮垂直方向取反

| 项 | 内容 |
|---|---|
| 锚点 | `native.wheel(dx * 2.6, -dy * 2.6` |
| 丢了会怎样 | ArkUI 的垂直轴按屏幕坐标给（**滚轮向下为正**），egui 的滚轮量继承桌面 OS 惯例（**正值=向上滚**，`ScrollArea` 内部是 `offset -= delta`）。原样透传 → **往上滚列表反而往下走** |
| 改法要点 | **只取反 Y**。水平轴两边同为"向右为正"，不要去动 X。`2.6` 是把 ArkUI 的 vp 步长放大到 egui 的手感，也不要顺手改 |
| 验证 | 鼠标接上，在菜单/属性面板上往下滚 → 内容跟着往下走 |

### P6 选择器**不传** `fileSuffixFilters`

| 项 | 内容 |
|---|---|
| 锚点 | `viewPicker.select({ maxSelectNumber: 1 })`；**文件里不应再出现** `fileSuffixFilters` |
| 丢了会怎样 | 过滤会把 PSD、TXT 之类直接**藏起来**，用户看到的是"文件不存在"而不是"不支持"，于是反复报"导入 PSD 又坏了" |
| 改法要点 | 全部列出，选中后在代码里判后缀，不支持的给提示（见 P8）。`描述\|.a,.b` 那种写法本身没错，是产品上决定不筛，别再"优化"回来 |
| 验证 | 打开选择器 → docx/pptx/xlsx/zip/txt/psd/svg 全部可见 |

### P7 「打开 / 置入」的字节直接回报引擎，不要在 ArkTS 侧误当置入

| 项 | 内容 |
|---|---|
| 锚点 | `native.pickContents(id, p.name, p.bytes);` + `native.pickCommit(id);`；**文件里不应再出现** `place \|\| !isDoc` |
| 丢了会怎样 | 0.24 时这里写成 `place \|\| !isDoc`（"非矢量就置入"），从欢迎页打开 PSD/PNG 会得到**「命令 file.place 当前不可用：没有打开的文档」**——因为 `file.place` 要求已经有文档 |
| 改法要点 | 0.25 起 ArkTS **不再区分**打开与置入：读出字节连同票号回报给 `craft::host::Files`，由引擎按格式处理（raster 走 `fileio::load::raster_doc` 按图片尺寸新建文档，`purpose == "place"` 的请求走置入）。两条路都不要退回"ArkTS 先判一次是不是矢量" |
| 验证 | 欢迎页 → 打开 → 选一个 PSD → 新文档按图片尺寸建立；文件 › 置入 → 图片进入当前文档 |

### P11 RAW / HEIC 等引擎不认的格式先经系统解码

| 项 | 内容 |
|---|---|
| 锚点 | `private async readForOpen(uri: string)` + `await this.decodeWithSystem(uri, name)` |
| 背景 | 用户明确要求「能打开 RAW」。RAW 不在引擎格式表里，但**不需要为它改引擎**：落在 `!isDoc && !isNativeBitmap` 分支的格式一律先让系统 ImageKit 解成 JPEG 再打开，RAW 走的就是这条 |
| 改法要点 | 别把 RAW 后缀塞进 `DOC_EXTS`（那会当矢量解析直接失败），也不要为它单独加一条"不支持"。系统解不了时提示「无法打开 … 不支持该文件格式（或文件已损坏）」即可；解出来的是位图，不是 RAW 原始数据，这是预期 |
| 验证 | 打开一个 `.dng` / `.cr2` → 按图片尺寸新建文档；打不开的格式有明确提示 |

### P8 打不开时给明确提示

| 项 | 内容 |
|---|---|
| 锚点 | `'无法打开 ' + name + '：不支持该文件格式（或文件已损坏）'` |
| 丢了会怎样 | 退回"无法解码…格式损坏"这类含糊措辞，用户分不清"不支持"和"文件坏了" |
| 验证 | 选一个 `zz-unsupported.txt` → toast 出现上面那句 |

### P9 IME 焦点要请求两次 + `onAppear` 兜底

| 项 | 内容 |
|---|---|
| 锚点 | `this.focusIme(50);` 与 `this.focusIme(240);` 同时存在；`.onAppear(() => {` 里再请求一次 |
| 丢了会怎样 | 隐藏输入框的节点刚进树那一帧还没完成布局，**单次 `requestFocus` 会被丢掉** → 软键盘时灵时不灵 |
| 验证 | 反复切工具 → 点画布打字，每次都能弹出键盘 |

---

## 3. 引擎中文/品牌补丁 `tools/build_engine_zh/engine-zh.patch`

| 项 | 内容 |
|---|---|
| 锚点 | 文件存在且 `git apply --check` 通过（相对当前源码树） |
| 现在改什么 | `crates/ui-egui/src/canvas/home.rs`（首屏标题 = 矢量工坊、去掉社区外链）、`crates/ui-egui/src/chrome.rs`（鸿蒙不画品牌图标、`Trailing::SHOWN` 去掉 Discord） |
| 丢了会怎样 | 首屏显示 VectorCraft（与应用名不一致，审核会挑）、出现 Discord / 社区外链（境内打不开，审核判无效功能） |
| 改法要点 | 补丁是"干净上游 → 本工程"的完整差值。上游一动上下文就漂，**必须重新生成**，不能靠 `patch -l` 硬顶。基准目录与生成命令见 `docs/technical-notes.md` 第 2 章；`Cargo.lock` 不进补丁 |
| 验证 | 编完 so 装真机 → 界面为中文、首屏写「矢量工坊」、没有 Discord 图标、画布输入生僻字有字形 |

### P13 系统字库改为宿主注入（0.25 起不再补丁 `fontdb/dirs.rs`）

| 项 | 内容 |
|---|---|
| 锚点 | `vectorcraft_text::set_platform_font_files(ohos_system_fonts);` + `fn ohos_system_fonts() -> Vec<String>` |
| 背景 | 0.24 时补丁①给 `fontdb/dirs.rs` 加 ohos 分支，每次升级都漂。0.25 的 `system_font_dirs()` 会并上 `platform_font_files()`，上游已经有公开注入点，**改用宿主注入、补丁①删除** |
| 改法要点 | 必须在 `VectorcraftApp::new` **之前**调用（它一进去就 `FontDb::global().scan_in_background()`）。签名是函数指针 `fn() -> Vec<String>`，列出 `/system/fonts` 下的 ttf/ttc/otf 即可 |
| 验证 | 画布上输入生僻字有字形，不是空白 |

## 3.5 0.25 的架构适配（不是"补丁"，但没有它就编译不过 / 菜单点不动）

### P15 宿主必须自己 `embed::install` 一次（**漏了就全英文 + 按钮全失效**）

| 项 | 内容 |
|---|---|
| 锚点 | `craft::ui::shell::embed::install(&ctx, spec, &fonts)`，在 `Context::default()` 之后、`VectorcraftApp::new` 之前 |
| 背景 | 0.24 的运行时是 `app.logic(&ctx)` 每帧自己驱动；0.25 把它拆成 `embed::before_input` + 一条安装好的运行时插件。eframe 宿主在 `app::run` 里装（`crates/ui-shell/src/shell/app.rs`），**自己写循环的宿主必须照做**，否则 `frame_input` 返回的语言/host 没人接收、指针事件也进不了 craft 的输入插件 |
| 症状 | 界面渲染完全正常，但**整屏英文**（`i18n::current()` 停在 EN）、**任何按钮/菜单/面板都点不动**、CJK 标题变豆腐块（`follow_language` 没跑，UI 字体没换） |
| 改法要点 | `let fonts = craft::ui::fonts::UiFonts::new(&craft::ui::fonts::I18nScripts);`<br>`let spec = craft::ui::InstallSpec::new(craft::host::target::ShellInfo::default(), Arc::new(craft::window::system::NoWindows));`<br>`craft::ui::shell::embed::install(&ctx, spec, &fonts)?;`<br>鸿蒙没有 winit，窗口系统用 `NoWindows`（指针位置/显示器一律"不知道"）；`before_ui` 不用调（它只管 eframe 的窗口尺寸/最大化） |
| 验证 | 起始日志出现 `[vectorcraft-ohos] craft runtime installed`；界面按系统语言显示中文；菜单能点开 |

### P12 `craft::host::Files` + 每帧过 craft 的 embed 层

| 项 | 内容 |
|---|---|
| 锚点 | `impl Files for OhosFiles`、`app.host = Arc::new(app.host.with_files(files().clone()));`、`craft::ui::shell::embed::before_input(&ctx, \|out\| app.frame_input(out));`；**不应再出现** `open_async:` / `place_async:` |
| 背景 | 0.25 把文件选择器从 `Services` 搬进 `craft::host::Files`（pick 拿票号 → 之后每帧 `take_answer` 取结果），`VectorcraftApp::logic` 并入 `app.ui`，`raw_input_hook` 改名 `raw_input` |
| 改法要点 | ① `VectorcraftApp.host` 是公开字段，用 `with_files` 只换文件服务，**不用给上游打补丁**；② 每帧必须调 `embed::before_input`，否则菜单命令不执行、文件对话框不开；③ 打开/置入回答 `Picked::Contents`（名字+字节），保存先写沙箱 `exports/` 再由 ArkTS 复制出去、回报 `Picked::Saved`；④ `can_pick()` 必须为 true，否则「打开/保存」菜单被禁用；⑤ `placeFile` 这条旧入口已删（`PlaceArrival.drop` 变成必须给落点的 `DropAt`） |
| 验证 | 文件 › 打开 / 置入 / 保存 / 另存为都能弹出系统选择器并生效；多选置入多张图也正常 |

---

## 3.6 中文翻译补全（上架前必做）

上游 0.25 的 `crates/ui-egui/src/i18n/zh-hans.tsv` 只覆盖了菜单和一部分面板。界面里**真正会出现**
的 577 条 `tl!(...)` 字面量在中文目录里没有条目（0.27 又新增约 390 条，已一并补齐） —— 缺条目不报错，那句话就继续显示英文。

| | 改法 | 校验 |
|---|---|---|
| P18 | 译文放 `engine/zh-extra.tsv`（`源串<TAB>译文`），`tools/apply-zh-extra.py` 在每次编译前补进上游 `zh-hans.tsv`；幂等，重复运行不加重复行 | `python tools/check-local-patches.py` 的 P18/P18b |
| P19 | 学习卡片/教程是上游写死的「英文数据」（`catalog.rs` 注释明说每个语言都原样显示），宿主侧 `canvas/home.rs`、`panels/learn.rs`、`panels/discover.rs` 的标题与步骤补 `tl!`，见 `engine/ui-zh.patch` | 同上 P19 + 真机看首屏「学习」区 |

**还没覆盖的**：craft 框架自带的 3779 条 `words!` 词条里有 2965 条任何语言都没有译文（上游只有英文默认值），
例如新建文档的 `Blank Document Presets ({n})`、偏好设置里的整页文案。要翻得按 `craft-libs` 的
`words!` 清单批量补，属于独立工程；已补的少数几条（`New Document`、`Blank Document Presets ({n})`、
`Your Recent Items ({n})`、`Saved Presets`）同样走 `engine/zh-extra.tsv`。

**单位名不要翻**：`Unit::label()` 同时用于 `Unit::named()` 反解析（持久化 JSON 里存的就是英文名），
翻译会破坏读档，所以单位下拉保留 Points/Pixels/Millimeters 这类名称。

## 3.7 0.27 升级适配（2026-12/2027-01，Rust 1.100+）

| # | 项 | 锚点 | 丢了会怎样 |
|---|---|---|---|
| P21 | 宿主 craft features 同步 | `engine/vectorcraft-ohos/Cargo.toml` 的 `"tablet"` | 上游约定宿主 features 必须与 `crates/ui-egui` 完全一致；0.27 多开了 `tablet`，漏了可能缺功能或编译不过 |
| P22 | OHOS 依赖补丁 | `tools/apply-ohos-deps.py` + `engine/patches/nix-0.26.4-ohos/` | 0.27 新增的 vectorcraft-cut → serialport → nix ^0.26；nix 0.26.4 的 cfg 不认 `target_env="ohos"`，`__fsword_t`/`O_FSYNC`/`ST_RELATIME` 全缺 → 编不过。补丁把它的 `musl` 判定扩到 `ohos`（鸿蒙用 musl libc） |
| P22b | 构建脚本自动注入 | `build_ohos.sh` 调 `python "$DEP_TOOL" "$SRC"` | 只留补丁不注入等于没打；还要在工作区 `Cargo.toml` 的 `[patch.crates-io]` 加 `nix = { path = "patches/nix-0.26.4-ohos" }` |
| P23 | 工具链覆盖 | `build_ohos.sh` 里 `RUSTUP_TOOLCHAIN=stable-x86_64-pc-windows-gnu` | 0.27 带 `rust-toolchain.toml` 钉死 `1.100.0`（本机那份是 msvc，没有 aarch64-unknown-linux-ohos 目标，且 MSVC 链接器不在 PATH）→ 编译会在 build script 阶段炸掉。`rustup` 认环境变量优先于目录文件 |

**0.27 的变化清单（对齐时值得知道的）**：
- 上游 `zh-hans.tsv` 自己没怎么涨，但新功能又加了 **390 条** `tl!(...)` 字面量（Repeater 面板、Create Font、刻字机对话框、PDF 打印、SVG Source、段落面板等）→ 已全部译完并进 `engine/zh-extra.tsv`（现 1341 条，`apply-zh-extra.py` 幂等补上）。
- `apps/` 多了 `vectorcraft-ql`、`vectorcraft-plugin-worker` 等成员，`Cargo.lock` 必须重算（`cargo fetch` 别带 `--locked`）。
- `vectorcraft-cut` 的刻字机「发送」在非 wasm 下恒开 `device` feature，鸿蒙上照样编译（所以不能靠关 feature 绕过 nix）。
- 宿主 `lib.rs` 不用改：`InstallSpec::new`、`embed::install/before_input`、`app.tick/ui/frame_input/ui_language`、`configure_ui_fonts`、`Files` trait（新方法都有默认实现）签名都没变；`WriteIntent` 新增 `Copy` 变体，但宿主 `write()` 不看 intent。

## 4. 工程配置（不在代码 diff 里，但同样会被"重来一遍"弄丢）

| # | 项 | 锚点 | 丢了会怎样 |
|---|---|---|---|
| C1 | 单工程双 product | `build-profile.json5` 里 `signingConfigs` 有 `default` + `market`，`targets[].applyToProducts` 含两者 | 发布签名被 debug 覆盖 → 打出的 app 装不了机、AGC 报 993。**本机签名版靠 `git update-index --skip-worktree build-profile.json5` 保护**，重装/重置工作区后要重新设置 |
| C2 | 引擎 so 不入库 | `.gitignore` 的 `entry/libs/**/*.so` | 107MB 超 GitHub 单文件 100MB 限制，push 直接失败；so 走 Releases 附件分发 |
| C3 | 版本号递增 | `AppScope/app.json5` 的 `versionName` / `versionCode` | AGC 拒收同 versionCode。改动累积到"有实质新功能"时就要升（EPS 支持、交互修复都算），别一直停在 2.1.x |
| C4 | 只打 arm64-v8a | `entry/build-profile.json5` 的 `buildOption.nativeLib.filter.excludes` 含 `**/x86_64/*.so`；`entry/libs` 下只有 `arm64-v8a` | 用户明确只要平板真机、不要在电脑模拟器（x86_64）里跑。漏了配置时，三方 SDK 夹带的 x86_64 so 会照进 HAP，体积直接翻倍；且模拟器能跑会诱导后续为它单独出包 |

---

## 5. 一句话备忘（贴在脑子里）

- **触摸**：双报 Touch、抬起后补 PointerGone、别自动切触控工作区。
- **滚轮**：只反 Y。
- **打开文件**：不筛后缀；字节直接回报引擎，别在 ArkTS 侧判"非矢量就置入"；不支持就说"无法打开"。
- **RAW**：能打开是靠"系统先解成 JPEG"这条通用分支，不要为它改引擎、也不要列进 DOC_EXTS。
- **打字**：IME 看两路 + 双次请求焦点。
- **字体**：0.25 起用 `set_platform_font_files` 在宿主注入 /system/fonts，不再补丁 fontdb。
- **0.25 适配**：`app.host.with_files(...)` + 每帧 `embed::before_input`，缺了菜单就点不动。
- **PSD/PNG 往返必然丢矢量**：这是格式本质，不是 bug；要留可编辑内容存 `.vc`。
