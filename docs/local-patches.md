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

### P7 「打开」位图走 `openFile`，不要塞进 `placeFile`

| 项 | 内容 |
|---|---|
| 锚点 | `place ? native.placeFile(sendName, bytes) : native.openFile(sendName, bytes)` |
| 丢了会怎样 | 若写成 `place \|\| !isDoc`（"非矢量就置入"），从欢迎页打开 PSD/PNG 会得到**「命令 file.place 当前不可用：没有打开的文档」**——因为 `file.place` 要求已经有文档 |
| 改法要点 | 引擎 `document.open` 遇到 raster 格式会用 `fileio::load::raster_doc` **按图片尺寸新建文档**，这正是"打开图片"应有的行为。置入才走 place |
| 验证 | 欢迎页 → 打开 → 选一个 PSD → 弹出置入框显示尺寸/ppi → 确认后新文档按图片尺寸建立 |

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

## 3. 引擎中文补丁 `tools/build_engine_zh/engine-zh.patch`

| 项 | 内容 |
|---|---|
| 锚点 | 文件存在且 `git apply --check` 通过（相对当前源码树） |
| 丢了会怎样 | 打不上补丁就只能放弃中文/品牌名/系统字库回退：界面回英文、**画布上输入生僻字显示空白**（egui 字体栈只挂了内嵌 CJK 子集，不会自己去系统目录找字） |
| 改法要点 | 补丁是"干净上游 → 本工程"的完整差值。上游一动上下文就漂，**必须重新生成**，不能靠 `patch -l` 硬顶。基准目录与生成命令见 `docs/technical-notes.md` 第 2 章；`Cargo.lock` 不进补丁 |
| 验证 | 编完 so 装真机 → 界面为中文、菜单是「文件/编辑/对象」、画布输入生僻字有字形 |

---

## 4. 工程配置（不在代码 diff 里，但同样会被"重来一遍"弄丢）

| # | 项 | 锚点 | 丢了会怎样 |
|---|---|---|---|
| C1 | 单工程双 product | `build-profile.json5` 里 `signingConfigs` 有 `default` + `market`，`targets[].applyToProducts` 含两者 | 发布签名被 debug 覆盖 → 打出的 app 装不了机、AGC 报 993。**本机签名版靠 `git update-index --skip-worktree build-profile.json5` 保护**，重装/重置工作区后要重新设置 |
| C2 | 引擎 so 不入库 | `.gitignore` 的 `entry/libs/**/*.so` | 107MB 超 GitHub 单文件 100MB 限制，push 直接失败；so 走 Releases 附件分发 |
| C3 | 版本号递增 | `AppScope/app.json5` 的 `versionName` / `versionCode` | AGC 拒收同 versionCode。改动累积到"有实质新功能"时就要升（EPS 支持、交互修复都算），别一直停在 2.1.x |

---

## 5. 一句话备忘（贴在脑子里）

- **触摸**：双报 Touch、抬起后补 PointerGone、别自动切触控工作区。
- **滚轮**：只反 Y。
- **打开文件**：不筛后缀；位图走 openFile；不支持就说"无法打开"。
- **打字**：IME 看两路 + 双次请求焦点。
- **字体**：中文补丁里必须挂系统字库，否则生僻字空白。
- **PSD/PNG 往返必然丢矢量**：这是格式本质，不是 bug；要留可编辑内容存 `.vc`。
