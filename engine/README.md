# 引擎源码备份（鸿蒙原生宿主）

`.so` 是编译产物，源码在这里。改引擎时改**这个目录**，然后跑
`tools/build_engine_native/build_ohos.sh` —— 脚本会把它自动铺进上游源码树。

当前对齐的上游：**v0.25.3**（2026-12-07）。

## 目录

| 路径 | 是什么 | 来源 |
|---|---|---|
| `vectorcraft-ohos/` | 鸿蒙原生宿主 crate（cdylib）：surface 绑定、wgpu/GL 渲染循环、输入转发、系统能力请求队列 | **本项目原创**，上游没有这个目录 |
| `../tools/build_engine_zh/engine-zh.patch` | 引擎侧改动（首屏品牌、去社区外链、顶栏品牌图标与 Discord） | 本项目对上游打的补丁 |

> **0.25 的两处架构变化都在宿主侧解决，不进补丁**：
> ① 文件选择器从 `Services.open_async` 移到 `craft::host::Files`，宿主实现该 trait 并赋给公开的
> `VectorcraftApp.host`；每帧还要过 `craft::ui::shell::embed::before_input`（`app.logic` 已并入 `app.ui`）。
> ② 系统字库改用上游公开的 `vectorcraft_text::set_platform_font_files` 注入，不再补丁 `fontdb/dirs.rs`。

## 从零重建（换机器 / 源码目录丢失时）

```bash
# 1. 取上游源码
curl -L -o /tmp/v0.25.3.tar.gz \
  https://gh-proxy.com/https://github.com/storytold/vectorcraft/archive/refs/tags/v0.25.3.tar.gz
mkdir -p /d/vc-build/vc0253 && tar xzf /tmp/v0.25.3.tar.gz -C /d/vc-build/vc0253

# 2. 打鸿蒙适配补丁
cd /d/vc-build/vc0253/vectorcraft-0.25.3
git apply <本仓库>/tools/build_engine_zh/engine-zh.patch

# 3. 预拉依赖（egui / craft-libs 都是 git fork，必须先联网拉一次，见下方「git 依赖」）
export PATH="$HOME/.cargo/bin:$PATH"
cd /d/vc-build/vc0253/vectorcraft-0.25.3
env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY \
  CARGO_NET_GIT_FETCH_WITH_CLI=true cargo fetch

# 4. 交叉编译（会自动把 engine/vectorcraft-ohos 铺进 apps/，并写好 .cargo/config.toml）
bash <本仓库>/tools/build_engine_native/build_ohos.sh /d/vc-build/vc0253/vectorcraft-0.25.3 --hap
```

> `tools/build_engine_zh/gen_cjk_subset.py` 自 0.24 起**不再参与构建**：内嵌中文字体子集那套做法
> 已被上游的「系统字库自动回退」取代，脚本留着备查，编译不再调用。

## 注意

- **工作区路径必须纯 ASCII**（`/d/vc-build/...`）。MinGW 的 `ld` 处理不了中文路径。
- **`target/` 是编译缓存，删了不影响源码**。0.25 全量编译约 40–60 分钟（`lto = "thin"` +
  `codegen-units = 1`，1M 行工作区）；只改了宿主时 `cargo check` 几秒钟就能验证类型。
- **并发别开太高**：`CARGO_BUILD_JOBS=8` 时在本机会卡在两个 host 侧 rustc 上（jobserver 死锁），
  用 `CARGO_BUILD_JOBS=4` 稳。
- 改完引擎代码先改 `engine/vectorcraft-ohos/`，再跑脚本；`apps/` 下那份是编译时的临时副本。

## git 依赖（0.24 起的新情况）

0.24 把 egui / egui-wgpu / winit 换成了 storytold 自己的 fork，另外 craft-libs 也是 git 源。
第一次编译前必须先拉一次，否则离线构建会缺包：

```bash
export PATH="$HOME/.cargo/bin:$PATH"
cd <上游源码树> && env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY \
  CARGO_NET_GIT_FETCH_WITH_CLI=true cargo fetch
```

拉下来的东西在 `~/.cargo/git/db`（craft-libs / egui / winit），之后 `--offline` 也能用。
**wgpu 仍是 crates.io 的 30.x**，没有跟着换。

## engine-zh.patch 里到底是什么（0.25.3 基准，2 个文件）

| 文件 | 改了什么 |
|---|---|
| `crates/ui-egui/src/canvas/home.rs` | 首屏标题改成「矢量工坊」；社区链接列表置空、去掉「社区」标题（Discord 在境内不可访问，外链属站外导流） |
| `crates/ui-egui/src/chrome.rs` | `leading()` 里加 `!cfg!(target_env = "ohos")`，鸿蒙不画品牌图标；`Trailing::SHOWN` 去掉 Discord |

> **字体不再需要补丁**：0.25 的 `system_font_dirs()` 会并上 `platform_font_files()`，宿主在
> `VectorcraftApp::new` 之前调 `vectorcraft_text::set_platform_font_files(ohos_system_fonts)`
> 列出 `/system/fonts` 即可。0.24 那支 `fontdb/dirs.rs` 补丁已删除。
> 界面生僻字的兜底由上游 `crates/ui-egui/src/ui_fonts.rs` 完成：每帧检测 UI 字体缺的字形，
> 后台去系统字库找并挂到 egui 各字体家族末尾。

补丁是「上游 0.25.3 → 本工程」的完整差值，**用 `git apply --check` 验证过**。
发现补丁打不上时按下方办法重新生成（比对基准用解压出来的干净源码）：

```bash
# 干净源码 vs 当前源码树，只取上游文件（apps/vectorcraft-ohos 由脚本投放，Cargo.lock 由 cargo 重生成）
diff -rq --exclude=target --exclude=vectorcraft-ohos --exclude=.cargo <干净源码> <当前源码树>
```

**`Cargo.lock` 不在补丁里**：宿主 crate 一铺进 `apps/`，cargo 就会把 `napi` 依赖写进 lock；
它在离线缓存齐备时能自动重算，不需要跟着补丁走。
