# 矢量工坊 · VectorCraft for HarmonyOS

[![upstream](https://img.shields.io/badge/upstream-storytold%2Fvectorcraft-2f81f7?logo=github&logoColor=white)](https://github.com/storytold/vectorcraft)
[![license](https://img.shields.io/badge/license-MIT%20OR%20Apache--2.0-3da639)](LICENSE-MIT)
[![platform](https://img.shields.io/badge/platform-HarmonyOS%205%2B-0a59f7)](https://developer.huawei.com/consumer/cn/)

把开源矢量插画编辑器 **[VectorCraft](https://github.com/storytold/vectorcraft)**（Rust）移植到
**HarmonyOS 5+**：引擎交叉编译成鸿蒙原生库，直接画在 `XComponent` 的 surface 上，
界面完整中文化，适配鸿蒙平板与鸿蒙电脑（2in1）的触摸操作。

![主界面](docs/screenshots/native/01-home.png)

## 功能

- 钢笔、铅笔、曲率、形状生成器、实时上色等矢量工具；路径查找器、混合、封套扭曲、渐变网格
- 文字：区域文字、路径文字、字符 / 段落面板、复合字体
- 多画板、图层与外观、符号、画笔、色板与颜色组、印前检查、分色与叠印
- 打开 / 导出 SVG、PDF、EPS、PSD、AI、DXF、PNG、JPEG、WebP 等格式
- 脚本与动作（ExtendScript 兼容子集）

## 环境要求

- DevEco Studio 5.0+（HarmonyOS SDK API 12 及以上）
- 设备：HarmonyOS 5.0+ 的 arm64-v8a 平板 / 2in1 / 手机

## 快速开始

```bash
git clone https://github.com/HM-U3/vectorcraft-harmonyos.git vectorcraft
cd vectorcraft

# 引擎原生库单独分发（约 230 MB，不进仓库），必须补上这一步
mkdir -p entry/libs/arm64-v8a
curl -L -o entry/libs/arm64-v8a/libvectorcraft_native.so \
  https://github.com/HM-U3/vectorcraft-harmonyos/releases/latest/download/libvectorcraft_native.so
```

1. DevEco Studio `File → Open…` 选**本仓库目录本身**，等一次 Sync（无第三方依赖，不用联网装包）。
2. 配置签名（仅首次）：`File → Project Structure → Signing Configs` → 勾选
   **Automatically generate signature** → 登录华为账号 → `Apply`。该步会改写
   `build-profile.json5`，**不要提交**（提交前跑 `python tools/check-before-publish.py`）。
3. 连上设备，点 ▶ Run。只做编译验证可走 `Build → Build Hap(s)`，不配签名也能出 HAP。

## 已知限制

- 上游仍是 alpha，功能完整度与稳定性以上游为准。
- 首次启动需加载约 230 MB 原生库，冷启动几秒。
- 系统字库缺字形时该字显示为空；打印需先导出 PDF（桌面打印服务在鸿蒙上不可用）。
- 「最近文件」按真实路径记录，鸿蒙沙箱里不可用；重开请从文件管理器打开 `.vectorcraft`。

## 许可与署名

- 本工程与分发的 `libvectorcraft_native.so` 沿用上游 **MIT / Apache-2.0 双许可**：
  [LICENSE-MIT](LICENSE-MIT)、[LICENSE-APACHE](LICENSE-APACHE)。原生库由上游 Rust 源码重新编译，
  改动仅限中文字体、默认语言与鸿蒙系统字库路径。
- 内嵌字体 **Noto Sans SC**（SIL OFL 1.1），以子集形式并改名 `VectorCraft Sans SC`，
  许可原文见 `tools/build_engine_zh/fonts/LICENSE-NotoSansSC.txt`。
- `VectorCraft` / `ArtCraft` 名称与标识为上游团队商标；本工程为非官方移植，与上游无隶属或背书关系。
- 构建与排错细节见 [`docs/technical-notes.md`](docs/technical-notes.md)。
