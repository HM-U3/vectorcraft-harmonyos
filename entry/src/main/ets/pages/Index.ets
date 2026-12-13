import { common } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { picker, fileIo as fs } from '@kit.CoreFileKit';
import { image } from '@kit.ImageKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { i18n } from '@kit.LocalizationKit';
import { inputMethod } from '@kit.IMEKit';
import display from '@ohos.display';
import native from 'libvectorcraft_native.so';
import { AppConstants, SurfaceMetrics } from '../common/Constants';

/** 一个待打开/置入的文件：文件名 + 字节（RAW、HEIC 等已被系统转成 JPEG 的也算）。 */
interface OpenPayload {
  name: string;
  bytes: ArrayBuffer;
}

/**
 * VectorCraft 主页面
 *
 * 结构：一个全屏 Stack，底层是承载编辑引擎的 XComponent（Rust 原生渲染，
 * wgpu 走 GLES/EGL 画进 surface，没有 WebView），上层是根据窗口宽度自适应的
 * 原生外壳（PC 侧栏 / 平板顶栏 / 手机底栏）。
 *
 * 这一层只做「系统能力代理」：引擎要弹文件选择器、保存到用户可见位置、打开外链时，
 * Rust 侧排成请求，这里定时 take_requests() 取走并弹系统界面；结果再交回 native。
 */
@Entry
@Component
struct Index {
  private xController: XComponentController = new XComponentController();
  private mainWindow: window.Window | undefined = undefined;
  private dataDir: string = '';
  private started: boolean = false;
  private pollTimer: number = -1;
  private busy: boolean = false;
  /** 导出文件名 → 用户上次选定的保存位置，第二次保存不再弹框。 */
  private savedTo: Map<string, string> = new Map();

  // ------------------------------------------------------------------
  // 文件格式能力：引擎能解什么、系统能解什么
  // ------------------------------------------------------------------

  /** 引擎（Rust 的 image crate）自己就能解的位图后缀，字节原样透传即可。 */
  private static readonly NATIVE_BITMAP_EXTS: string[] =
    ['png', 'jpg', 'jpeg', 'webp', 'gif', 'bmp', 'tif', 'tiff', 'tga', 'psd'];

  /**
   * 引擎能「打开」的矢量文档后缀 —— 必须与引擎格式表一致（`fileio::formats::FILE_FORMATS`
   * 里 `read: true` 且 `raster: false` 的那些），这些走 openFile，其余一律按位图置入。
   *
   * EPS 排在前面是因为一个 PDF 兼容的 `.ai` 内部其实也是 PostScript，引擎按内容判断。
   * `psd` 不算文档：引擎把它当位图（raster），置入才对。
   */
  private static readonly DOC_EXTS: string[] =
    ['vc', 'json', 'svg', 'svgz', 'pdf', 'ai', 'ait', 'eps', 'epsf', 'vctemplate', 'dxf', 'emf', 'wmf'];

  /** 中转位图的最长边：手机照片动辄 6000 px，全尺寸解码在平板上要吃掉几百 MB。 */
  private static readonly BITMAP_MAX_SIDE: number = 4096;

  @StorageProp('engineState') engineState: string = AppConstants.STATE_IDLE;
  @StorageProp('engineMessage') engineMessage: string = '';
  @StorageProp('winWidthVp') winWidthVp: number = 0;
  @StorageProp('deviceType') deviceType: string = 'phone';
  // 原生桥写回的「保存 / 导出」结果，弹 toast 让用户知道文件去了哪
  @StorageProp('saveStatus') @Watch('onSaveStatus') saveStatus: string = '';

  @State pageLoaded: boolean = false;
  @State fatalError: string = '';
  @State showAbout: boolean = false;
  @State fullScreen: boolean = false;
  @State statusText: string = '正在准备…';
  // 手动维护的按压态：某些场景（点击后立即弹出覆盖层）拿不到 touch Up，
  // 用 stateStyles 的 pressed 会卡在深色背景上不恢复，所以自己记一个 key
  @State pressedKey: string = '';
  // IME 代理：只在引擎需要文字输入时才让隐藏输入框进树
  @State imeValue: string = '';
  @State showIme: boolean = false;
  private imeActive: boolean = false;
  /**
   * 最后一次触点时间（毫秒）。用来区分「引擎自己把焦点给了文本框」和「用户点了文本框」：
   * 新建文档面板一打开就自动聚焦名称字段，如果照单弹键盘，键盘会挡住右侧的预设详情。
   */
  private lastTouchMs: number = 0;
  /** 上次兜底收键盘的时间，避免每帧都发 IPC。 */
  private lastHideMs: number = 0;
  /** 本段触摸的起点与「是否已滑成拖拽」：真手指点一下也会带几像素 Move，不能见 Move 就判拖拽。 */
  private touchDownX: number = 0;
  private touchDownY: number = 0;
  private touchMoved: boolean = false;
  /** 修饰键按下状态（getModifierKeyState 在部分场景返回 undefined，自己跟踪更可靠）。 */
  private ctrlDown: boolean = false;
  private shiftDown: boolean = false;
  private altDown: boolean = false;
  /** 上一个已处理的轴事件指纹，用于给父子容器的重复派发去重。 */
  private lastAxisKey: string = '';
  /** 当前这次滚动（BEGIN→END）里是否已经报过数值。 */
  private gestureHadValue: boolean = false;

  aboutToAppear(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.mainWindow = AppStorage.get<window.Window>('mainWindow');
    this.dataDir = ctx.filesDir;
    native.setDataDir(this.dataDir);
  }

  /** 页面显示后把焦点交给渲染区，否则键盘事件收不到。 */
  onPageShow(): void {
    setTimeout(() => {
      try {
        this.getUIContext().getFocusController().requestFocus('vc_root');
      } catch (err) {
        console.error('[VectorCraft] requestFocus 失败: ' + JSON.stringify(err));
      }
    }, 200);
  }

  aboutToDisappear(): void {
    this.stopEngine();
  }

  // ------------------------------------------------------------------
  // 布局尺寸
  // ------------------------------------------------------------------

  private effectiveWidth(): number {
    if (this.winWidthVp > 0) {
      return this.winWidthVp;
    }
    // 首帧兜底：按设备形态估算
    if (this.deviceType === '2in1') {
      return 1280;
    }
    if (this.deviceType === 'tablet') {
      return 900;
    }
    return 400;
  }

  private isWide(): boolean {
    return this.effectiveWidth() >= AppConstants.BREAKPOINT_WIDE;
  }

  private isMedium(): boolean {
    return this.effectiveWidth() >= AppConstants.BREAKPOINT_MEDIUM && !this.isWide();
  }

  /** 宽屏不再有左侧栏：画布直接铺满窗口。 */
  private sidebarWidth(): number {
    return 0;
  }

  private topBarHeight(): number {
    return this.isMedium() ? 48 : 0;
  }

  private bottomBarHeight(): number {
    return (!this.isWide() && !this.isMedium()) ? 62 : 0;
  }

  // ------------------------------------------------------------------
  // 交互
  // ------------------------------------------------------------------

  private toast(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message, duration: 2200 });
    } catch (err) {
      console.error('[VectorCraft] toast 失败: ' + JSON.stringify(err));
    }
  }

  onSaveStatus(): void {
    if (this.saveStatus.length > 0) {
      this.toast(this.saveStatus);
    }
  }

  // ------------------------------------------------------------------
  // 引擎生命周期（原生渲染：wgpu/GLES 直接画进 XComponent surface）
  // ------------------------------------------------------------------

  private setEngineState(state: string, message: string): void {
    AppStorage.setOrCreate(AppConstants.KEY_ENGINE_STATE, state);
    AppStorage.setOrCreate(AppConstants.KEY_ENGINE_MESSAGE, message);
  }

  /** 系统语言（BCP 47）：引擎据此挑界面词条，中文设备即简体中文。 */
  private systemLocale(): string {
    try {
      const tag: string = i18n.System.getSystemLanguage();
      if (tag.length > 0) {
        return tag;
      }
    } catch (err) {
      console.info('[VectorCraft] 读取系统语言失败: ' + JSON.stringify(err));
    }
    return 'zh-Hans';
  }

  private surfaceMetrics(): SurfaceMetrics {
    const rect = this.xController.getXComponentSurfaceRect();
    let width: number = rect.surfaceWidth;
    let height: number = rect.surfaceHeight;
    let dpi: number = 1.0;
    try {
      const d = display.getDefaultDisplaySync();
      if (width <= 0 || height <= 0) {
        width = d.width;
        height = d.height;
      }
      dpi = d.densityDPI / 160;
    } catch (err) {
      dpi = 1.0;
    }
    return { width: width, height: height, dpi: dpi };
  }

  /** XComponent 表面就绪后调用：把 surface 交给 Rust，起渲染线程。 */
  private startEngine(): void {
    if (this.started) {
      return;
    }
    this.fatalError = '';
    try {
      const surfaceId: string = this.xController.getXComponentSurfaceId();
      const m: SurfaceMetrics = this.surfaceMetrics();
      this.setEngineState(AppConstants.STATE_LOADING, '正在启动原生渲染');
      const ok: boolean = native.start(Number(surfaceId), m.width, m.height, m.dpi, this.systemLocale());
      console.info('[VectorCraft] native.start surface=' + surfaceId + ' size=' + m.width + 'x' + m.height
        + ' dpi=' + m.dpi + ' -> ' + ok);
      if (!ok) {
        this.fatalError = '原生渲染启动失败（surface ' + surfaceId + '）。请查看 hilog（vectorcraft-ohos）中的详细日志。';
        this.setEngineState(AppConstants.STATE_ERROR, this.fatalError);
        return;
      }
      this.started = true;
      this.startPolling();
      // 引擎先画首帧再撤遮罩，避免闪一下空白的 surface
      setTimeout(() => {
        if (this.started && this.fatalError.length === 0) {
          this.pageLoaded = true;
          this.setEngineState(AppConstants.STATE_READY, '');
        }
      }, 260);
    } catch (err) {
      const e = err as BusinessError;
      console.error('[VectorCraft] native.start 异常: ' + JSON.stringify(e));
      this.fatalError = '原生渲染启动异常：' + e.message;
      this.setEngineState(AppConstants.STATE_ERROR, this.fatalError);
    }
  }

  private stopEngine(): void {
    if (this.pollTimer >= 0) {
      clearInterval(this.pollTimer);
      this.pollTimer = -1;
    }
    try {
      native.stop();
    } catch (err) {
      console.error('[VectorCraft] native.stop 异常: ' + JSON.stringify(err));
    }
    this.started = false;
  }

  /** 「重新加载引擎」：停掉渲染线程再原地重启，等价于重开应用、回到首页。 */
  private reloadEngine(): void {
    this.pageLoaded = false;
    this.fatalError = '';
    this.statusText = '正在重新加载引擎…';
    this.stopEngine();
    setTimeout(() => {
      this.startEngine();
    }, 120);
  }

  /** 回到编辑器首页：原生引擎没有 URL 可导航，重启即回到首页。 */
  private backToEditor(): void {
    this.reloadEngine();
  }

  /** 轮询 Rust 侧排队的系统能力请求（打开 / 放置 / 保存 / 外链）。 */
  private startPolling(): void {
    if (this.pollTimer >= 0) {
      return;
    }
    this.pollTimer = setInterval(() => {
      let reqs: string[] = [];
      try {
        reqs = native.takeRequests();
      } catch (err) {
        return;
      }
      for (const req of reqs) {
        // 0.25：「打开 / 置入 / 保存」都带票号（craft::host::Files）。0.24 的
        // pickOpen / pickPlace 裸请求随 `Services.open_async` 一起被上游删掉了。
        if (req.startsWith('pickOpen:')) {
          // 0.25：引擎菜单的「打开 / 置入」走 craft::host::Files，带票号来，办完要回报。
          const parts: string[] = req.split(':');
          this.pickFor(Number(parts[1]), parts[2] === '1', parts[3] === '1');
        } else if (req.startsWith('pickSave:')) {
          // 「保存 / 另存为 .vc」：沙箱里已写好 exports/<name>，复制出去后回报票号。
          const parts: string[] = req.split(':');
          this.pickSave(Number(parts[1]), parts.slice(2).join(':'));
        } else if (req.startsWith('saveAs:')) {
          this.saveAs(req.substring('saveAs:'.length));
        } else if (req.startsWith('openUrl:')) {
          this.openUrl(req.substring('openUrl:'.length));
        }
      }
      this.syncImeFocus();
    }, 80);
  }

  /**
   * 0.25：引擎的「打开 / 置入」（含欢迎页的 Open 按钮）。
   *
   * 系统选择器读出字节后连同票号回报给 Rust 的 Files 服务，由引擎自己的 file_asks
   * 续跑打开/置入命令。位图由引擎按图片尺寸新建文档，矢量按矢量打开。
   */
  private async pickFor(id: number, place: boolean, many: boolean): Promise<void> {
    if (this.busy) {
      native.pickFailed(id, '另一个文件对话框还没处理完');
      return;
    }
    this.busy = true;
    try {
      const viewPicker = new picker.DocumentViewPicker(this.getUIContext().getHostContext() as common.Context);
      // 同样不筛后缀：所有文件都列出来（用户明确要求，别再改回 fileSuffixFilters）。
      let uris: string[] = await viewPicker.select({ maxSelectNumber: many ? 20 : 1 });
      if (uris.length === 0) {
        native.pickCancel(id);
        return;
      }
      // 先把整批读出来再一次性提交：逐个直接回报的话，引擎可能在两次调用之间就把
      // 第一个文件的答案取走，后面的图被丢掉（多选置入时尤其明显）。
      const payloads: OpenPayload[] = [];
      for (const uri of uris) {
        const payload: OpenPayload | undefined = await this.readForOpen(uri);
        if (payload === undefined) {
          continue; // 已 toast 过原因；多选时跳过这个，别拖垮整批
        }
        payloads.push(payload);
      }
      if (payloads.length === 0) {
        // 一个都读不出来：按取消回报，错误提示已经给过，避免引擎再弹一次。
        native.pickCancel(id);
        return;
      }
      for (const p of payloads) {
        native.pickContents(id, p.name, p.bytes);
      }
      native.pickCommit(id);
    } catch (err) {
      const e = err as BusinessError;
      console.error('[VectorCraft] 引擎打开失败: ' + JSON.stringify(e));
      native.pickFailed(id, e.message);
    } finally {
      this.busy = false;
    }
  }

  /**
   * 0.25：引擎的「保存 / 另存为」。沙箱里已写好 exports/<name>，复制到用户选的位置后
   * 把票号回报成 Saved —— 引擎据此把文档标记为已保存。
   */
  private async pickSave(id: number, name: string): Promise<void> {
    if (this.busy) {
      native.pickFailed(id, '另一个文件对话框还没处理完');
      return;
    }
    this.busy = true;
    try {
      const src: string = this.dataDir + '/exports/' + name;
      const file = fs.openSync(src, fs.OpenMode.READ_ONLY);
      const size: number = fs.statSync(file.fd).size;
      const buffer: ArrayBuffer = new ArrayBuffer(size);
      fs.readSync(file.fd, buffer);
      fs.closeSync(file);

      let uri: string = this.savedTo.get(name) ?? '';
      if (uri.length === 0) {
        const viewPicker = new picker.DocumentViewPicker(this.getUIContext().getHostContext() as common.Context);
        const uris: string[] = await viewPicker.save({ newFileNames: [name] });
        if (uris.length === 0) {
          native.pickCancel(id);
          return;
        }
        uri = uris[0];
        this.savedTo.set(name, uri);
      }
      const out = fs.openSync(uri, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      fs.writeSync(out.fd, buffer);
      fs.closeSync(out);

      AppStorage.setOrCreate(AppConstants.KEY_SAVE_STATUS, '已保存 ' + name);
      native.pickSaved(id, src);
      console.info('[VectorCraft] pickSaved ' + name + ' -> ' + uri);
    } catch (err) {
      const e = err as BusinessError;
      console.error('[VectorCraft] 保存失败: ' + JSON.stringify(e));
      native.pickFailed(id, e.message);
    } finally {
      this.busy = false;
    }
  }

  /**
   * 把一个选中的文件读成「名字 + 字节」。
   *
   * 引擎不认识的后缀（HEIC、RAW、无后缀…）先让系统解码成 JPEG —— RAW 走的就是这条：
   * 系统能解就按位图打开，解不了会 toast「无法打开 … 不支持该文件格式」。
   */
  private async readForOpen(uri: string): Promise<OpenPayload | undefined> {
    const name: string = Index.fileNameOf(uri);
    const ext: string = Index.extOf(name);
    const isDoc: boolean = Index.DOC_EXTS.indexOf(ext) >= 0;
    const isNativeBitmap: boolean = Index.NATIVE_BITMAP_EXTS.indexOf(ext) >= 0;
    if (!isDoc && !isNativeBitmap) {
      const jpeg: ArrayBuffer | undefined = await this.decodeWithSystem(uri, name);
      if (jpeg === undefined) {
        return undefined;
      }
      // 后缀换成 .jpg：打开/置入对话框显示的是这个名字，堆成 photo.dng.jpg 很难看。
      const dot: number = name.lastIndexOf('.');
      return { name: (dot > 0 ? name.substring(0, dot) : name) + '.jpg', bytes: jpeg };
    }
    const bytes: ArrayBuffer | undefined = Index.readBytes(uri);
    if (bytes === undefined) {
      this.toast('读取 ' + name + ' 失败');
      return undefined;
    }
    return { name: name, bytes: bytes };
  }

  /** picker 返回的 uri 末段就是文件名，可能带百分号编码；解不开就原样用。 */
  private static fileNameOf(uri: string): string {
    const tail: string = uri.split('/').pop() ?? '';
    try {
      const decoded: string = decodeURIComponent(tail);
      return decoded.length > 0 ? decoded : 'drawing.svg';
    } catch (err) {
      return tail.length > 0 ? tail : 'drawing.svg';
    }
  }

  /** 后缀名（小写、不含点）；没有后缀时返回空串。 */
  private static extOf(name: string): string {
    const dot: number = name.lastIndexOf('.');
    return dot >= 0 ? name.substring(dot + 1).toLowerCase() : '';
  }

  /** 整份读进内存 —— 引擎的接口收的是字节，没有流式路径。 */
  private static readBytes(uri: string): ArrayBuffer | undefined {
    let file: fs.File | undefined = undefined;
    try {
      file = fs.openSync(uri, fs.OpenMode.READ_ONLY);
      const size: number = fs.statSync(file.fd).size;
      const buffer: ArrayBuffer = new ArrayBuffer(size);
      fs.readSync(file.fd, buffer);
      return buffer;
    } catch (err) {
      const e = err as BusinessError;
      console.error('[VectorCraft] 读取文件失败: ' + JSON.stringify(e));
      return undefined;
    } finally {
      if (file !== undefined) {
        fs.closeSync(file);
      }
    }
  }

  /**
   * 引擎不认的位图格式（iPhone 的 HEIC / HEIF、无后缀文件）先让系统解成 JPEG。
   *
   * 这里不传 `desiredSize`：有些容器（含 HEIC 的多图序列）只解得出其中一帧，
   * 而 `getImageInfo` 报的是主图尺寸，照它算缩放可能把结果放大。先按原生尺寸解，
   * 量到真实尺寸再缩，最稳。
   */
  private async decodeWithSystem(uri: string, name: string): Promise<ArrayBuffer | undefined> {
    let file: fs.File | undefined = undefined;
    let source: image.ImageSource | undefined = undefined;
    let pixels: image.PixelMap | undefined = undefined;
    let packer: image.ImagePacker | undefined = undefined;
    try {
      file = fs.openSync(uri, fs.OpenMode.READ_ONLY);
      source = image.createImageSource(file.fd);
      const opts: image.DecodingOptions = { editable: true };
      pixels = await source.createPixelMap(opts);
      const real: image.ImageInfo = pixels.getImageInfoSync();
      const w: number = real.size.width;
      const h: number = real.size.height;
      if (w <= 0 || h <= 0) {
        throw new Error('尺寸无效');
      }
      const longest: number = Math.max(w, h);
      if (longest > Index.BITMAP_MAX_SIDE) {
        const k: number = Index.BITMAP_MAX_SIDE / longest;
        await pixels.scale(k, k);
      }
      packer = image.createImagePacker();
      const packing: image.PackingOption = { format: 'image/jpeg', quality: 95 };
      const jpeg: ArrayBuffer = await packer.packing(pixels, packing);
      console.info('[VectorCraft] 系统解码 ' + name + ' ' + w + 'x' + h + ' -> JPEG ' + jpeg.byteLength + 'B');
      return jpeg;
    } catch (err) {
      const e = err as BusinessError;
      console.error('[VectorCraft] 解码 ' + name + ' 失败: ' + JSON.stringify(e));
      this.toast('无法打开 ' + name + '：不支持该文件格式（或文件已损坏）');
      return undefined;
    } finally {
      if (packer !== undefined) {
        await packer.release();
      }
      if (pixels !== undefined) {
        await pixels.release();
      }
      if (source !== undefined) {
        await source.release();
      }
      if (file !== undefined) {
        fs.closeSync(file);
      }
    }
  }

  /**
   * 引擎导出完成：沙箱里已经有 exports/<name>，这里复制到用户选定的位置。
   * 同一个文件名只问一次，之后的保存直接覆盖上次的位置。
   */
  private async saveAs(name: string): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    try {
      const src: string = this.dataDir + '/exports/' + name;
      const file = fs.openSync(src, fs.OpenMode.READ_ONLY);
      const size: number = fs.statSync(file.fd).size;
      const buffer: ArrayBuffer = new ArrayBuffer(size);
      fs.readSync(file.fd, buffer);
      fs.closeSync(file);
      const bytes: Uint8Array = new Uint8Array(buffer.slice(0));

      let uri: string = this.savedTo.get(name) ?? '';
      if (uri.length === 0) {
        const viewPicker = new picker.DocumentViewPicker(this.getUIContext().getHostContext() as common.Context);
        const uris: string[] = await viewPicker.save({ newFileNames: [name] });
        if (uris.length === 0) {
          return;
        }
        uri = uris[0];
        this.savedTo.set(name, uri);
      }
      const out = fs.openSync(uri, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      fs.writeSync(out.fd, buffer);
      fs.closeSync(out);

      AppStorage.setOrCreate(AppConstants.KEY_SAVE_STATUS, '已保存 ' + name);
      console.info('[VectorCraft] saved ' + name + ' -> ' + uri + ' (' + buffer.byteLength + 'B)');
    } catch (err) {
      const e = err as BusinessError;
      console.error('[VectorCraft] 保存失败: ' + JSON.stringify(e));
      AppStorage.setOrCreate(AppConstants.KEY_SAVE_STATUS, '保存失败：' + e.message);
    } finally {
      this.busy = false;
    }
  }

  /** 引擎里的外链用系统浏览器打开。 */
  private openUrl(url: string): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      ctx.openLink(url).catch((err: BusinessError) => {
        console.error('[VectorCraft] 打开链接失败: ' + JSON.stringify(err));
      });
    } catch (err) {
      console.error('[VectorCraft] openLink 异常: ' + JSON.stringify(err));
    }
  }

  /** 鼠标滚轮 / 触控板轴事件 → egui 滚轮（Ctrl+滚轮 = 缩放）。 */
  private onWheel(event: AxisEvent): void {
    if (!this.started) {
      return;
    }
    if (event.action === AxisAction.CANCEL) {
      return;
    }
    let dx: number = 0;
    let dy: number = 0;
    try {
      dy = event.getVerticalAxisValue();
      dx = event.getHorizontalAxisValue();
    } catch (err) {
      return;
    }
    if (event.action === AxisAction.BEGIN) {
      this.gestureHadValue = false;
    }
    const hasValue: boolean = dx !== 0 || dy !== 0;
    if (hasValue && event.action === AxisAction.UPDATE) {
      this.gestureHadValue = true;
    }
    if (hasValue && event.action === AxisAction.END && this.gestureHadValue) {
      return;
    }
    if (!hasValue) {
      return;
    }
    // 同一个轴事件可能被 XComponent 和外层容器各派发一次：时间戳 + 动作 + 数值全同才去重
    const key: string = event.timestamp + '|' + event.action + '|' + dx + '|' + dy;
    if (this.lastAxisKey === key) {
      return;
    }
    this.lastAxisKey = key;
    // ArkUI 的垂直轴是屏幕坐标方向：滚轮向下为正。egui 的滚轮量继承桌面 OS 惯例，
    // 正值表示向上滚（egui-winit 直接透传 winit 的「远离用户为正」，ScrollArea 里是
    // offset -= delta），所以只有 Y 要取反。X 两边同为向右为正，不取反。
    // 乘 2.6 是把 ArkUI 的 vp 步长放大到 egui 上合适的手感。
    try {
      native.wheel(dx * 2.6, -dy * 2.6, this.ctrlDown, this.shiftDown, this.altDown);
    } catch (err) {
      console.error('[VectorCraft] native.wheel 异常: ' + JSON.stringify(err));
    }
  }

  /** IME 上屏文本：和上一版做差，增量交给引擎（否则会重复插入）。 */
  private onImeChange(value: string): void {
    if (value === this.imeValue) {
      return;
    }
    const prev: string = this.imeValue;
    try {
      let p: number = 0;
      const n: number = Math.min(prev.length, value.length);
      while (p < n && prev.charCodeAt(p) === value.charCodeAt(p)) {
        p++;
      }
      const removed: number = prev.length - p;
      if (removed > 0) {
        native.imeBackspace(removed);
      }
      if (value.length > p) {
        native.imeText(value.substring(p));
      }
    } catch (err) {
      console.error('[VectorCraft] IME 转发失败: ' + JSON.stringify(err));
    }
    this.imeValue = value;
  }

  /** 把焦点交给隐藏输入框（拿到焦点系统才弹软键盘）。节点刚建好要等一帧才可聚焦，故带延迟。 */
  private focusIme(delay: number): void {
    setTimeout(() => {
      if (!this.imeActive) {
        return;
      }
      try {
        this.getUIContext().getFocusController().requestFocus('vc_ime');
      } catch (e) {
        console.error('[VectorCraft] IME 焦点失败: ' + JSON.stringify(e));
      }
    }, delay);
  }

  /** 引擎需要文字输入时才把焦点给隐藏输入框，否则系统会莫名弹输入法。 */
  private syncImeFocus(): void {
    let wants: boolean = false;
    try {
      wants = native.wantsTextInput();
    } catch (err) {
      return;
    }
    if (!wants) {
      // 引擎不需要文字输入：收起键盘。这里**不能**只在状态翻转时收一次 —— 隐藏输入框被移除后
      // 系统面板可能还留在屏幕上（那时再 stopInputSession 会报 12800003「编辑框未聚焦」），
      // 于是每 500ms 兜底收一次，直到面板真的下去。
      if (this.imeActive) {
        this.imeActive = false;
        this.showIme = false;
        this.imeValue = '';
      }
      if (Date.now() - this.lastHideMs > 500) {
        this.lastHideMs = Date.now();
        try {
          this.getUIContext().getFocusController().requestFocus('vc_root');
        } catch (err) {
          console.warn('[VectorCraft] 归还焦点失败: ' + JSON.stringify(err));
        }
        try {
          inputMethod.getController().hideSoftKeyboard().catch(() => {});
        } catch (err) {
          console.warn('[VectorCraft] 收起输入法异常: ' + JSON.stringify(err));
        }
      }
      return;
    }
    if (this.imeActive) {
      return;
    }
    // 只有用户刚点过界面才弹键盘：新建文档面板一打开就会自动聚焦名称字段，
    // 那不是用户点的，弹出来只会挡住右侧的预设详情。
    if (Date.now() - this.lastTouchMs > 500) {
      return;
    }
    this.imeActive = true;
    this.showIme = true;
    // 主路径 50ms、兜底 240ms：个别机型首帧还没完成布局，一次请求会被丢掉
    this.focusIme(50);
    this.focusIme(240);
  }

  /** 修饰键自己跟踪：getModifierKeyState 在某些场景返回 undefined。 */
  private trackModifiers(event: KeyEvent): void {
    const down: boolean = event.type === KeyType.Down;
    if (event.keyCode === 2072 || event.keyCode === 2073) {
      this.ctrlDown = down;
    } else if (event.keyCode === 2047 || event.keyCode === 2048) {
      this.shiftDown = down;
    } else if (event.keyCode === 2045 || event.keyCode === 2046) {
      this.altDown = down;
    }
  }

  private onKey(event: KeyEvent): void {
    if (!this.started) {
      return;
    }
    this.trackModifiers(event);
    let ctrl: boolean = this.ctrlDown;
    let shift: boolean = this.shiftDown;
    let alt: boolean = this.altDown;
    const modState = event.getModifierKeyState;
    if (modState) {
      try {
        const c: boolean | undefined = modState(['ctrl']);
        const s: boolean | undefined = modState(['shift']);
        const a: boolean | undefined = modState(['alt']);
        if (c !== undefined) {
          ctrl = c === true;
        }
        if (s !== undefined) {
          shift = s === true;
        }
        if (a !== undefined) {
          alt = a === true;
        }
      } catch (err) {
        ctrl = this.ctrlDown;
        shift = this.shiftDown;
        alt = this.altDown;
      }
    }
    this.ctrlDown = ctrl;
    this.shiftDown = shift;
    this.altDown = alt;
    const phase: number = event.type === KeyType.Down ? 0 : 1;
    let text: string = '';
    if (phase === 0 && event.keyText !== undefined) {
      const kt: string = event.keyText;
      if (kt.length === 1 && kt.charCodeAt(0) >= 32) {
        text = kt;
      }
    }
    try {
      native.key(phase, event.keyCode, ctrl, shift, alt, text);
    } catch (err) {
      console.error('[VectorCraft] native.key 异常: ' + JSON.stringify(err));
    }
  }

  private openHelp(): void {
    try {
      this.getUIContext().getRouter().pushUrl({ url: 'pages/Help' });
    } catch (err) {
      console.error('[VectorCraft] 打开使用说明失败: ' + JSON.stringify(err));
      this.toast('无法打开使用说明');
    }
  }

  // ------------------------------------------------------------------
  // 最近文件
  // ------------------------------------------------------------------

  private toggleFullScreen(): void {
    const win = this.mainWindow;
    if (!win) {
      this.toast('当前环境不支持全屏切换');
      return;
    }
    this.fullScreen = !this.fullScreen;
    win.setWindowLayoutFullScreen(this.fullScreen).catch((err: BusinessError) => {
      console.error('[VectorCraft] 全屏切换失败: ' + JSON.stringify(err));
    });
    // 2in1（PC）上同时切换窗口装饰栏
    try {
      if (this.deviceType === '2in1') {
        win.setWindowDecorVisible(!this.fullScreen);
      }
    } catch (err) {
      console.info('[VectorCraft] setWindowDecorVisible 不可用: ' + JSON.stringify(err));
    }
    // 系统栏显隐
    try {
      win.setSpecificSystemBarEnabled('status', !this.fullScreen);
      win.setSpecificSystemBarEnabled('navigationIndicator', !this.fullScreen);
    } catch (err) {
      console.info('[VectorCraft] 系统栏控制不可用: ' + JSON.stringify(err));
    }
  }

  private stateColor(): Resource {
    if (this.fatalError.length > 0 || this.engineState === AppConstants.STATE_ERROR) {
      return $r('app.color.danger');
    }
    if (this.engineState === AppConstants.STATE_READY) {
      return $r('app.color.accent');
    }
    return $r('app.color.text_secondary');
  }

  private engineStateLabel(): string {
    if (this.fatalError.length > 0) {
      return '启动失败';
    }
    if (this.engineState === AppConstants.STATE_READY) {
      return '引擎就绪 · 原生渲染';
    }
    if (this.engineState === AppConstants.STATE_ERROR) {
      return '引擎报错';
    }
    if (this.engineState === AppConstants.STATE_LOADING) {
      return '正在加载引擎';
    }
    return '正在准备…';
  }

  // ------------------------------------------------------------------
  // 视图
  // ------------------------------------------------------------------

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      // 1. 编辑引擎承载区（原生渲染）
      Column() {
        this.EngineHost()
      }
      .width('100%')
      .height('100%')
      .padding({
        left: this.sidebarWidth(),
        top: this.topBarHeight(),
        bottom: this.bottomBarHeight()
      })
      .backgroundColor($r('app.color.shell_bg'))

      // 2. 自适应原生外壳（宽屏不加任何侧栏，画布用满窗口）
      if (this.isMedium()) {
        this.TopBar()
      } else if (!this.isWide()) {
        this.BottomBar()
      }

      // 3. 引擎首帧之前的原生过渡遮罩
      if (!this.pageLoaded && this.fatalError.length === 0 && this.engineState !== AppConstants.STATE_ERROR) {
        this.SplashOverlay()
      }

      // 4. 关于面板
      if (this.showAbout) {
        this.AboutOverlay()
      }

      // 5. 致命错误面板
      if (this.fatalError.length > 0 || this.engineState === AppConstants.STATE_ERROR) {
        this.ErrorOverlay()
      }
    }
    .width('100%')
    .height('100%')
    .id('vc_root')
    .focusable(true)
    .defaultFocus(true)
    .onKeyEvent((event: KeyEvent) => {
      this.onKey(event);
    })
    .onAxisEvent((event: AxisEvent) => {
      this.onWheel(event);
    })
    .backgroundColor($r('app.color.shell_bg'))
  }

  @Builder
  EngineHost() {
    Stack({ alignContent: Alignment.TopStart }) {
      XComponent({ id: 'vc_native', type: XComponentType.SURFACE, controller: this.xController })
        .width('100%')
        .height('100%')
        .onLoad(() => {
          this.startEngine();
        })
        .onTouch((event: TouchEvent) => {
          if (!this.started) {
            return;
          }
          const t: TouchObject | undefined =
            event.touches.length > 0 ? event.touches[0] : event.changedTouches[0];
          if (!t) {
            return;
          }
          // 「点击」还是「拖拽」按位移判：真手指点一下就抬起也会带 1~3 像素 Move，
          // 见到 Move 就判拖拽的话，文字工具点画板永远呼不出键盘。
          if (event.type === TouchType.Down) {
            this.touchDownX = t.x;
            this.touchDownY = t.y;
            this.touchMoved = false;
            this.lastTouchMs = Date.now();
          } else if (event.type === TouchType.Move && !this.touchMoved) {
            const dx: number = t.x - this.touchDownX;
            const dy: number = t.y - this.touchDownY;
            // 12vp（≈26 设备像素）以内仍算一次点击，超过才是画布手势。
            if (dx * dx + dy * dy > 26 * 26) {
              this.touchMoved = true;
              this.lastTouchMs = 0;
            }
          } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
            // 没滑动的抬起，就是一次点击。
            this.lastTouchMs = this.touchMoved ? 0 : Date.now();
          }
          let phase: number = 1;
          if (event.type === TouchType.Down) {
            phase = 0;
          } else if (event.type === TouchType.Up) {
            phase = 2;
          } else if (event.type === TouchType.Cancel) {
            phase = 3;
          }
          try {
            native.touch(phase, t.x, t.y);
            if (phase !== 1) {
              console.info('[VectorCraft] touch phase=' + phase + ' x=' + t.x + ' y=' + t.y);
            }
          } catch (err) {
            console.error('[VectorCraft] native.touch 异常: ' + JSON.stringify(err));
          }
        })
        .onMouse((event: MouseEvent) => {
          if (!this.started) {
            return;
          }
          let phase: number = 1;
          if (event.action === MouseAction.Press) {
            phase = 0;
          } else if (event.action === MouseAction.Release) {
            phase = 2;
          } else if (event.action !== MouseAction.Move) {
            return;
          }
          let button: number = 0;
          if (event.button === MouseButton.Right) {
            button = 1;
          } else if (event.button === MouseButton.Middle) {
            button = 2;
          }
          try {
            native.mouse(phase, button, event.x, event.y);
          } catch (err) {
            console.error('[VectorCraft] native.mouse 异常: ' + JSON.stringify(err));
          }
        })
        // 滚轮/触控板轴事件必须挂在 XComponent 上：指针整屏都在它上面，不冒泡到外层
        .onAxisEvent((event: AxisEvent) => {
          this.onWheel(event);
        })
        .onAreaChange(() => {
          if (!this.started) {
            return;
          }
          const m: SurfaceMetrics = this.surfaceMetrics();
          try {
            native.resize(m.width, m.height, m.dpi);
          } catch (err) {
            console.error('[VectorCraft] native.resize 异常: ' + JSON.stringify(err));
          }
        })
        .onDestroy(() => {
          this.stopEngine();
        })

      // IME 代理：引擎聚焦到文本输入时才会进组件树（否则会自己抢焦点弹输入法）
      if (this.showIme) {
        TextInput({ text: this.imeValue })
          .id('vc_ime')
          .width(2)
          .height(2)
          .opacity(0.01)
          .backgroundColor(Color.Transparent)
          .caretColor(Color.Transparent)
          .enablePreviewText(false)
          .onAppear(() => {
            this.focusIme(0);
          })
          .onChange((value: string) => {
            this.onImeChange(value);
          })
      }
    }
    .width('100%')
    .height('100%')
  }

  // ---------------- 宽屏：左侧栏 ----------------

  // ---------------- 中屏：顶部栏 ----------------

  @Builder
  TopBar() {
    Row() {
      Text('矢量工坊')
        .fontSize(15)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.text_primary'))

      Row() {
        Circle().width(6).height(6).fill(this.stateColor())
        Text(this.engineStateLabel())
          .fontSize(11)
          .fontColor($r('app.color.text_secondary'))
          .margin({ left: 6 })
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .margin({ left: 12 })
      .layoutWeight(1)

      this.IconButton($r('app.media.ic_home'), 'tb-home', () => {
        this.backToEditor();
      })
      this.IconButton($r('app.media.ic_reload'), 'tb-reload', () => {
        this.reloadEngine();
      })
      this.IconButton($r('app.media.ic_help'), 'tb-help', () => {
        this.openHelp();
      })
      this.IconButton($r('app.media.ic_info'), 'tb-about', () => {
        this.showAbout = true;
      })
    }
    .width('100%')
    .height(this.topBarHeight())
    .padding({ left: 14, right: 10 })
    .backgroundColor($r('app.color.panel_bg'))
    .border({ width: { bottom: 1 }, color: $r('app.color.divider') })
  }

  // ---------------- 窄屏：底部栏 ----------------

  @Builder
  BottomBar() {
    Column() {
      Row() {
        this.PillButton($r('app.media.ic_home'), '首页', () => {
          this.backToEditor();
        })
        this.PillButton($r('app.media.ic_help'), '说明', () => {
          this.openHelp();
        })
        this.PillButton($r('app.media.ic_info'), '关于', () => {
          this.showAbout = true;
        })
      }
      .padding({ left: 8, right: 8, top: 6, bottom: 6 })
      .backgroundColor($r('app.color.panel_bg'))
      .borderRadius(24)
      .border({ width: 1, color: $r('app.color.divider') })
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .height(this.bottomBarHeight())
    .justifyContent(FlexAlign.Center)
    .align(Alignment.Bottom)
    .backgroundColor($r('app.color.shell_bg'))
  }

  // ---------------- 复用小部件 ----------------

  @Builder
  IconButton(icon: Resource, key: string, action: () => void) {
    Image(icon)
      .width(34)
      .height(34)
      .padding(7)
      .borderRadius(9)
      .backgroundColor(this.pressedKey === key ? $r('app.color.panel_bg_hover') : Color.Transparent)
      .onTouch((event: TouchEvent) => {
        if (event.type === TouchType.Down) {
          this.pressedKey = key;
        } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
          if (this.pressedKey === key) {
            this.pressedKey = '';
          }
        }
      })
      .onClick(() => {
        if (this.pressedKey === key) {
          this.pressedKey = '';
        }
        action();
      })
  }

  @Builder
  PillButton(icon: Resource, label: string, action: () => void) {
    Row() {
      Image(icon)
        .width(16)
        .height(16)
        .draggable(false)
      Text(label)
        .fontSize(12)
        .fontColor($r('app.color.text_primary'))
        .margin({ left: 6 })
        .maxLines(1)
    }
    .padding({ left: 12, right: 12, top: 7, bottom: 7 })
    .margin({ left: 4, right: 4 })
    .borderRadius(18)
    .backgroundColor($r('app.color.panel_bg_hover'))
    .onClick(() => {
      action();
    })
  }

  // ---------------- 覆盖层 ----------------

  @Builder
  SplashOverlay() {
    Column() {
      Image($r('app.media.app_icon'))
        .width(72)
        .height(72)
        .borderRadius(18)
      Text('正在启动矢量工坊')
        .fontSize(16)
        .fontColor($r('app.color.text_primary'))
        .margin({ top: 20 })
      Text(this.engineStateLabel())
        .fontSize(12)
        .fontColor($r('app.color.text_secondary'))
        .margin({ top: 8 })
      LoadingProgress()
        .width(44)
        .height(44)
        .color($r('app.color.accent'))
        .margin({ top: 18 })
      Text('正在初始化原生渲染（wgpu · GLES）')
        .fontSize(11)
        .fontColor($r('app.color.text_secondary'))
        .margin({ top: 14 })
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .backgroundColor($r('app.color.shell_bg'))
  }

  @Builder
  AboutOverlay() {
    Column() {
      Column() {
        Image($r('app.media.app_icon'))
          .width(64)
          .height(64)
          .borderRadius(16)
        Text('矢量工坊 · 鸿蒙版')
          .fontSize(17)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_primary'))
          .margin({ top: 14 })
        Text('v2.3.0 · VectorCraft 0.25.3 引擎')
          .fontSize(12)
          .fontColor($r('app.color.text_secondary'))
          .margin({ top: 4 })

        Divider().color($r('app.color.divider')).strokeWidth(1).margin({ top: 16, bottom: 16 })

        this.AboutLine('编辑引擎', 'VectorCraft 0.24.1（原生）')
        this.AboutLine('上游项目', 'storytold/vectorcraft')
        this.AboutLine('界面语言', '简体中文（可在引擎内切换）')
        this.AboutLine('许可协议', 'MIT / Apache-2.0')
        this.AboutLine('渲染方式', 'wgpu · OpenGL ES 原生绘制')
        this.AboutLine('运行形态', this.platformLabel())

        Row() {
          Button('使用说明')
            .fontSize(14)
            .fontColor($r('app.color.text_primary'))
            .backgroundColor($r('app.color.panel_bg_hover'))
            .layoutWeight(1)
            .height(40)
            .borderRadius(20)
            .onClick(() => {
              this.showAbout = false;
              this.openHelp();
            })
          Button('关闭')
            .fontSize(14)
            .fontColor($r('app.color.text_primary'))
            .backgroundColor($r('app.color.accent'))
            .layoutWeight(1)
            .height(40)
            .borderRadius(20)
            .margin({ left: 10 })
            .onClick(() => {
              this.showAbout = false;
            })
        }
        .width('100%')
        .margin({ top: 20 })
      }
      .width(this.isWide() ? 400 : '88%')
      .padding(24)
      .backgroundColor($r('app.color.panel_bg'))
      .borderRadius(18)
      .alignItems(HorizontalAlign.Center)
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .backgroundColor('rgba(0,0,0,0.55)')
    .onClick(() => {
      this.showAbout = false;
    })
  }

  @Builder
  AboutLine(key: string, value: string) {
    Row() {
      Text(key)
        .fontSize(12)
        .fontColor($r('app.color.text_secondary'))
      Blank()
      Text(value)
        .fontSize(12)
        .fontColor($r('app.color.text_primary'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .width('100%')
    .margin({ bottom: 10 })
  }

  private platformLabel(): string {
    if (this.deviceType === '2in1') {
      return '鸿蒙电脑 / 二合一';
    }
    if (this.deviceType === 'tablet') {
      return '鸿蒙平板';
    }
    return '鸿蒙手机';
  }

  @Builder
  ErrorOverlay() {
    Column() {
      Column() {
        Image($r('app.media.ic_warning'))
          .width(44)
          .height(44)
        Text('矢量引擎启动失败')
          .fontSize(17)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_primary'))
          .margin({ top: 12 })
        Text(this.fatalError.length > 0 ? this.fatalError : this.engineMessage)
          .fontSize(12)
          .fontColor($r('app.color.text_secondary'))
          .margin({ top: 10 })
          .maxLines(6)
          .textOverflow({ overflow: TextOverflow.Ellipsis })

        Row() {
          Button('重新加载')
            .fontSize(13)
            .backgroundColor($r('app.color.accent'))
            .fontColor(Color.White)
            .layoutWeight(1)
            .height(38)
            .borderRadius(19)
            .onClick(() => {
              this.reloadEngine();
            })
          Button('重新启动引擎')
            .fontSize(13)
            .backgroundColor($r('app.color.panel_bg_hover'))
            .fontColor($r('app.color.text_primary'))
            .layoutWeight(1)
            .height(38)
            .borderRadius(19)
            .margin({ left: 10 })
            .onClick(() => {
              this.reloadEngine();
            })
        }
        .width('100%')
        .margin({ top: 20 })
      }
      .width(this.isWide() ? 420 : '88%')
      .padding(24)
      .backgroundColor($r('app.color.panel_bg'))
      .borderRadius(18)
      .alignItems(HorizontalAlign.Center)
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .backgroundColor($r('app.color.shell_bg'))
  }
}
