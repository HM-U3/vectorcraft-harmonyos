# 引擎源码备份（鸿蒙原生宿主）

`.so` 是编译产物，源码在这里。改引擎时改**这个目录**，然后跑
`tools/build_engine_native/build_ohos.sh` —— 脚本会把它自动铺进上游源码树。

当前对齐的上游：**v0.27.0**（2026-12-21；源码树 `/d/vc-build/vc0270`）。

## 目录

| 路径 | 是什么 | 来源 |
|---|---|---|
| `vectorcraft-ohos/` | 鸿蒙原生宿主 crate（cdylib）：surface 绑定、wgpu/GL 渲染循环、输入转发、系统能力请求队列 | **本项目原创**，上游没有这个目录 |
| `../tools/build_engine_zh/engine-zh.patch` | 引擎侧品牌改动（首屏标题「矢量工坊」、去社区外链、顶栏品牌图标与 Discord） | 本项目对上游打的补丁 |
| `ui-zh.patch` | 学习卡片/教程/帮助搜索/首屏预设名渲染过 `tl!`（上游那几处是写死的英文数据） | 同上 |
| `placeholder-zh.patch` | 新建文字/用占位文本填充时按界面语言插入中文示例段落 | 同上 |
| `zh-extra.tsv` | 中文词条补全（`源串<TAB>译文`，1341 条；上游 `zh-hans.tsv` 缺一大截） | 本项目翻译 |
| `patches/nix-0.26.4-ohos/` | nix 0.26.4 的副本：把 `target_env = "musl"` 判定扩成 `any(musl, ohos)` | 0.27 适配（见下） |

> **0.25 的两处架构变化都在宿主侧解决，不进补丁**：
> ① 文件选择器从 `Services.open_async` 移到 `craft::host::Files`，宿主实现该 trait 并赋给公开的
> `VectorcraftApp.host`；每帧还要过 `craft::ui::shell::embed::before_input`（`app.logic` 已并入 `app.ui`）。
> ② 系统字库改用上游公开的 `vectorcraft_text::set_platform_font_files` 注入，不再补丁 `fontdb/dirs.rs`。
>
> **0.27 的三处适配（宿主代码零改动）**：
> ① 上游新增 `rust-toolchain.toml` 钉死 `1.100.0`（本机只有 msvc 版、没有 OHOS 目标）——
> 构建脚本用 `RUSTUP_TOOLCHAIN=stable-x86_64-pc-windows-gnu`（1.101）覆盖。
> ② `ui-egui` 的 craft features 多了 `tablet`，宿主 `Cargo.toml` 同步加上（两边必须完全一致）。
> ③ 新增 `vectorcraft-cut`（刻字机）→ serialport → nix 0.26.4 不认 `target_env="ohos"`；
> `tools/apply-ohos-deps.py` 把 `patches/nix-0.26.4-ohos` 同步进源码树并在 `[patch.crates-io]` 挂上。

## 从零重建（换机器 / 源码目录丢失时）

```bash
# 1. 取上游源码（直连 GitHub 很慢，用镜像；v0.27.0 当时是并行从 jsDelivr 拉的 3695 个文件，
#    不经它也能建：gh-proxy 的 archive 或 git 浅克隆，慢但能用）
curl -L -o /tmp/v0.27.0.tar.gz \
  https://gh-proxy.com/https://github.com/storytold/vectorcraft/archive/refs/tags/v0.27.0.tar.gz
mkdir -p /d/vc-build/vc0270 && tar xzf /tmp/v0.27.0.tar.gz -C /d/vc-build/vc0270

# 2. 打补丁（顺序：engine-zh → ui-zh → placeholder-zh，三者有重叠文件）
cd /d/vc-build/vc0270/vectorcraft-0.27.0
git apply <本仓库>/tools/build_engine_zh/engine-zh.patch
git apply <本仓库>/engine/ui-zh.patch
git apply <本仓库>/engine/placeholder-zh.patch

# 3. 预拉依赖（egui / craft-libs / winit 都是 git fork，必须先拉那三个新 rev，走 gh-proxy 最快）
#    cargo fetch 不加 --locked：上游新增了 apps/vectorcraft-ql 成员，lock 需要重算
export PATH="$HOME/.cargo/bin:$PATH"
cd /d/vc-build/vc0270/vectorcraft-0.27.0
cargo fetch

# 4. 交叉编译（脚本会自动：铺宿主、补词条、注入 nix 补丁、覆盖工具链、写好 .cargo/config.toml）
bash <本仓库>/tools/build_engine_native/build_ohos.sh /d/vc-build/vc0270/vectorcraft-0.27.0 --hap
```

> `tools/build_engine_zh/gen_cjk_subset.py` 自 0.24 起**不再参与构建**：内嵌中文字体子集那套做法
> 已被上游的「系统字库自动回退」取代，脚本留着备查，编译不再调用。

## 注意

- **工作区路径必须纯 ASCII**（`/d/vc-build/...`）。MinGW 的 `ld` 处理不了中文路径。
- **`target/` 是编译缓存，删了不影响源码**。0.25 全量编译约 40–60 分钟（默认 profile，thin LTO +
  `codegen-units = 1`，1M 行工作区）；只改了宿主时 `cargo check` 几分钟能验证类型。
- **并发别开太高**：`CARGO_BUILD_JOBS=8` 时在本机会卡在两个 host 侧 rustc 上（jobserver 死锁），
  用 `CARGO_BUILD_JOBS=4` 稳。
- 改完引擎代码先改 `engine/vectorcraft-ohos/`，再跑脚本；`apps/` 下那份是编译时的临时副本。

## git 依赖

0.24 起 egui / egui-wgpu / winit 换成 storytold 的 fork，craft-libs 也是 git 源；0.27 三个 rev 都换了
（craft-libs `98f178f`、egui `327a96f`、winit `60d49be`）。第一次编译前必须把这三个 commit 拉进
`~/.cargo/git/db/*`，否则 `cargo fetch` 卡在 `git fetch`：

```bash
# 直连 GitHub 慢/断时，用 gh-proxy 镜像 fetch 指定 commit
cd ~/.cargo/git/db/craft-libs-* && \
  git -c url."https://gh-proxy.com/https://github.com/".insteadOf="https://github.com/" \
  fetch --depth 1 --no-tags https://github.com/storytold/craft-libs.git <rev>
```

**wgpu 仍是 crates.io 的 30.x**，没有跟着换。

## engine-zh.patch 里到底是什么（0.27.0 基准，2 个文件）

| 文件 | 改了什么 |
|---|---|
| `crates/ui-egui/src/canvas/home.rs` | 首屏标题改成「矢量工坊」；社区链接列表置空、去掉「社区」标题（Discord 在境内不可访问，外链属站外导流） |
| `crates/ui-egui/src/chrome.rs` | `leading()` 里加 `!cfg!(target_env = "ohos")`，鸿蒙不画品牌图标；`Trailing::SHOWN` 去掉 Discord |

> **字体不再需要补丁**：0.25 的 `system_font_dirs()` 会并上 `platform_font_files()`，宿主在
> `VectorcraftApp::new` 之前调 `vectorcraft_text::set_platform_font_files(ohos_system_fonts)`
> 列出 `/system/fonts` 即可。0.24 那支 `fontdb/dirs.rs` 补丁已删除。
> 界面生僻字的兜底由上游 `crates/ui-egui/src/ui_fonts.rs` 完成：每帧检测 UI 字体缺的字形，
> 后台去系统字库找并挂到 egui 各字体家族末尾；鸿蒙 `/system/fonts` 不在上游的候选路径表里，
> 另外由宿主的 `ui_fonts_for()` 把 `HarmonyOS_Sans_SC.ttf` 挂到 proportional / semibold。

三种补丁都是「上游对应版本 → 本工程」的完整差值。**重新生成必须对着干净源码**（`vc0253.tar.gz`
或 `pristine0270` 备份，按 `engine-zh → ui-zh → placeholder-zh` 依次 `git apply` 后逐文件比对）。
**`Cargo.lock` 不在补丁里**：宿主 crate 一铺进 `apps/`、`[patch.crates-io]` 一挂上，cargo 会自动重算。
