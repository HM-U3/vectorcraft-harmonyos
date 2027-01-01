#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
本地补丁核对 —— 从上游拉新版本、或者大改宿主之后跑一遍。

只做字符串锚点核对：逐条确认 docs/local-patches.md 里那些"丢了会重新坏掉"的
本地改动还在不在原位。不改文件、不联网、不依赖第三方库。

用法：
    python tools/check-local-patches.py            # 在工程根执行
    python tools/check-local-patches.py -v         # 额外打印每条命中的锚点

退出码：0 全部在位；1 有补丁丢失或被抹掉。

说明：
- 锚点用字符串而不是行号，行号每次改代码都会漂。
- 脚本通过不代表功能正确（例如滚轮取反方向对了但幅度改错它看不出来），
  它拦的是"整条补丁被重写掉了"这种事故。功能验证见文档里每条的「验证」行。
- engine-zh.patch 只能确认文件存在；能不能打上要对着源码树跑
  `git apply --check`，脚本最后会提醒。
"""

import io
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

HOST = "engine/vectorcraft-ohos/src/lib.rs"
EUI = "entry/src/main/ets/pages/Index.ets"
PROFILE = "build-profile.json5"
ENTRY_PROFILE = "entry/build-profile.json5"
GITIGNORE = ".gitignore"
PATCH = "tools/build_engine_zh/engine-zh.patch"
DOC = "docs/local-patches.md"

# must: 必须全部出现；forbid: 一个都不能出现（防止"优化"回来）
CHECKS = [
    ("P1", "触摸双报 Event::Touch（拖内容滚动的前提）", HOST, [
        "const TOUCH_DEVICE: egui::TouchDeviceId",
        "const TOUCH_FINGER: egui::TouchId",
        "finger: Option<egui::TouchId>",
        "egui::Event::Touch {",
    ], []),
    ("P2", "抬起后下一帧补 PointerGone（防一按就窜）", HOST, [
        "let mut pending_gone = false;",
        "events.push(egui::Event::PointerGone);",
        "pending_gone |= matches!(kind, TouchKind::Up | TouchKind::Cancel)",
    ], []),
    ("P3", "关掉自动切触控工作区", HOST, [
        "session.prefs.touch_workspace = false;",
    ], []),
    # 两路都要看：文字工具在画布上的插入符（egui 没有控件持有焦点）+ egui 自己聚焦的输入框；
    # 后者还要求「按下的位置落在焦点控件里」，否则面板自动聚焦就会把键盘顶上来。
    ("P4", "软键盘看两路输入（egui 控件 + 文字工具插入符）", HOST, [
        "app.session.tool_wants_text()",
        "ctx.egui_wants_keyboard_input()",
        "ctx.read_response(id).is_some_and(|r| r.rect.expand(6.0).contains(pos))",
    ], []),
    ("P5", "滚轮只取反 Y", EUI, [
        "native.wheel(dx * 2.6, -dy * 2.6",
    ], ["native.wheel(dx * 2.6, dy * 2.6"]),
    # 注释里会提到这个参数名，只看真正的参数写法（`fileSuffixFilters:` / `fileSuffixFilters =`）
    ("P6", "选择器不再传 fileSuffixFilters", EUI, [
        "viewPicker.select({ maxSelectNumber: many ? 20 : 1 })",
    ], ["fileSuffixFilters:", "fileSuffixFilters ="]),
    # 0.25 起不再由 ArkTS 分「打开 / 置入」：字节连票号回报引擎，由引擎按格式处理
    # （位图新建文档、矢量按矢量打开、place 请求走置入）。语义不变，落点变了。
    ("P7", "打开/置入的字节直接回报引擎，不在 ArkTS 侧误当置入", EUI, [
        "native.pickContents(id, p.name, p.bytes);",
        "native.pickCommit(id);",
    ], ["place || !isDoc"]),
    ("P8", "不支持格式的提示文案", EUI, [
        "不支持该文件格式（或文件已损坏）",
    ], []),
    ("P9", "IME 焦点双次请求 + onAppear 兜底", EUI, [
        "this.focusIme(50);",
        "this.focusIme(240);",
        ".onAppear(() => {",
    ], []),
    # 用户明确要求的两条：选择器显示全部文件（P6），RAW 也能打开（走系统解码成位图）。
    ("P11", "RAW/HEIC 等引擎不认的格式先经系统解码", EUI, [
        "private async readForOpen(uri: string)",
        "await this.decodeWithSystem(uri, name)",
    ], []),
    # 用户明确要求：只给真机/平板用，不要在电脑模拟器（x86_64）里跑，也不要为它多打一套 so。
    ("P14", "只打 arm64-v8a，排除模拟器 x86_64 的 so", ENTRY_PROFILE, [
        '"nativeLib"',
        '"**/x86_64/*.so"',
    ], []),
]

# 0.25 的架构适配：文件选择器归 craft::host::Files，每帧要过 craft 的 embed 层。
HOST_025 = [
    ("P12", "craft::host::Files 适配（打开/置入/保存带票号）", HOST, [
        "impl Files for OhosFiles",
        "app.host = Arc::new(app.host.with_files(files().clone()));",
        "craft::ui::shell::embed::before_input(&ctx, |out| app.frame_input(out));",
    ], ["open_async:", "place_async:"]),
    ("P13", "系统字库用 set_platform_font_files 注入（不再补丁 fontdb）", HOST, [
        "vectorcraft_text::set_platform_font_files(ohos_system_fonts);",
        "fn ohos_system_fonts() -> Vec<String>",
    ], []),
    # 0.25 起运行时由宿主安装：漏了就会「界面全英文 + 所有按钮失效」。
    ("P15", "宿主自己 embed::install 安装 craft 运行时", HOST, [
        "craft::ui::shell::embed::install(&ctx, spec, &fonts)",
        "craft::ui::InstallSpec::new(",
        "craft::window::system::NoWindows",
    ], []),
    # 语言（i18n::set_current）在 tick 里，官方宿主每帧都调；漏了就是整屏英文 + 标题豆腐块。
    ("P16", "每帧调 app.tick（语言/后台任务都在里面）", HOST, [
        "app.tick(&ctx);",
        "if app.ui_language() != lang {",
    ], []),
    # craft 的 CJK 候选只认桌面路径，鸿蒙 /system/fonts 不在其中；宿主自己把中文面挂进字体栈。
    ("P17", "界面字体栈补系统中文面（否则切中文整屏方框）", HOST, [
        "fn ui_fonts_for(ctx: &Context, lang:",
        "app_face(\"ohos-cjk\"",
        "/system/fonts/HarmonyOS_Sans_SC.ttf",
    ], []),
    # 上游 zh-hans.tsv 缺一大截；译文在 engine/zh-extra.tsv，编译前由脚本补进源码树。
    ("P18", "中文词条：zh-extra.tsv 补进上游语言目录", "tools/apply-zh-extra.py", [
        "engine\", \"zh-extra.tsv\"",
        "if (\"\", source) in have:",
    ], []),
    ("P18b", "构建脚本每次编译前都补中文词条", "tools/build_engine_native/build_ohos.sh", [
        "python \"$ZH_TOOL\" \"$SRC\"",
    ], []),
    # 学习卡片/教程是「英文数据」，上游有意不翻；宿主侧的渲染要过一遍 tl!。
    ("P19", "学习内容与帮助搜索的标题走译文", "engine/ui-zh.patch", [
        "tl!(skill.title)",
        "tl!(tutorial.title)",
        "tl!(s.name.as_str())",
    ], []),
    # 新建文字对象时插进文档的示例段落也要按界面语言给中文，否则首次用文字工具就是整段英文。
    ("P20", "占位文本按语言选中英文/中文（引擎侧）", "engine/placeholder-zh.patch", [
        "PLACEHOLDER_ZH",
        "fill_with_placeholder(t: &mut TextObject, language: &str)",
        "is_chinese(language)",
    ], []),
]

# 0.27 的适配（同样是"没它编不过 / 退回英文"的点）
HOST_027 = [
    # 0.27 的 ui-egui 多开了一个 craft feature `tablet`，宿主的 feature 必须与它完全一致。
    ("P21", "宿主 Cargo.toml 跟着上游开 tablet feature", "engine/vectorcraft-ohos/Cargo.toml", [
        '"tablet"',
        '"tablet"',
    ], []),
    # 0.27 新增的 vectorcraft-cut 会拉进 serialport → nix 0.26.4，nix 不认 target_env="ohos"。
    ("P22", "OHOS 依赖补丁：修补过的 nix 0.26.4 注入上游 Cargo.toml", "tools/apply-ohos-deps.py", [
        'engine', 'patches', 'nix-0.26.4-ohos',
        'nix = { path = "patches/nix-0.26.4-ohos" }',
        '[patch.crates-io]',
    ], []),
    ("P22b", "构建脚本每次编译前都应用 OHOS 依赖补丁", "tools/build_engine_native/build_ohos.sh", [
        'python "$DEP_TOOL" "$SRC"',
    ], []),
    # 0.27 起上游带 rust-toolchain.toml 钉死 1.100.0（只有 msvc，没有 OHOS 目标），必须覆盖。
    ("P23", "构建脚本覆盖 rust-toolchain.toml 的工具链", "tools/build_engine_native/build_ohos.sh", [
        "RUSTUP_TOOLCHAIN",
        "stable-x86_64-pc-windows-gnu",
    ], []),
]

# 配置类：只提示，不算未通过（换台机器 clone 下来本来就是另一套配置）
SOFT_CHECKS = [
    ("C1", "单工程双 product（本机签名版）", PROFILE, ["\"market\"", "applyToProducts"], []),
    ("C2", "引擎 so 不入库", GITIGNORE, ["entry/libs/**/*.so"], []),
    ("C3", "版本号字段在", "AppScope/app.json5", ["versionName", "versionCode"], []),
]


def read(rel):
    full = os.path.join(ROOT, rel)
    if not os.path.exists(full):
        return None
    with io.open(full, "r", encoding="utf-8", errors="replace") as f:
        return f.read()


def check(item, verbose):
    ident, title, rel, must, forbid = item
    text = read(rel)
    if text is None:
        return "FAIL", "%s %s" % (ident, title), "文件不存在：" + rel, []
    miss = [m for m in must if m not in text]
    hit_forbid = [f for f in forbid if f in text]
    notes = []
    if verbose:
        notes = ["命中 " + m for m in must if m in text]
    if miss:
        detail = "缺 %d 处锚点：%s" % (len(miss), " | ".join(miss))
        if hit_forbid:
            detail += "；另有不该出现的：" + " | ".join(hit_forbid)
        return "FAIL", "%s %s" % (ident, title), detail, notes
    if hit_forbid:
        return "FAIL", "%s %s" % (ident, title), "出现不该有的代码：" + " | ".join(hit_forbid), notes
    return "PASS", "%s %s" % (ident, title), "%d/%d 锚点在位" % (len(must), len(must)), notes


def main(argv):
    verbose = "-v" in argv or "--verbose" in argv

    patch_text = read(PATCH)
    doc_text = read(DOC)
    results = []

    if doc_text is None:
        results.append(("FAIL", "清单文档", "找不到 " + DOC + "，先把它从仓库恢复", []))
    if patch_text is None:
        results.append(("FAIL", "P10 中文/品牌补丁", "找不到 " + PATCH, []))
    elif len(patch_text) < 800:
        results.append(("FAIL", "P10 中文/品牌补丁", "%s 只有 %d 字节，像是被清空了" % (PATCH, len(patch_text)), []))
    else:
        results.append(("PASS", "P10 中文/品牌补丁文件", "%d 字节（home.rs 品牌与外链、chrome.rs 品牌图标与 Discord；"
                        "系统字库改由宿主 set_platform_font_files 注入）。落点是否还打得上要对着源码树跑 "
                        "git apply --check" % len(patch_text), []))

    for item in CHECKS:
        results.append(check(item, verbose))
    for item in HOST_025:
        results.append(check(item, verbose))
    for item in HOST_027:
        results.append(check(item, verbose))

    # 光有 excludes 还不够：libs 目录里真的躺了一套 x86_64 才会被打进包。
    libs_dir = os.path.join(ROOT, "entry", "libs")
    if os.path.isdir(libs_dir):
        abis = sorted(d for d in os.listdir(libs_dir)
                      if os.path.isdir(os.path.join(libs_dir, d)))
        extra = [a for a in abis if a != "arm64-v8a"]
        if extra:
            results.append(("FAIL", "P14b entry/libs 只留 arm64-v8a",
                            "多出架构目录：" + " | ".join(extra) + "（模拟器用不到，白占体积）", []))
        else:
            results.append(("PASS", "P14b entry/libs 只留 arm64-v8a", "当前：" + (", ".join(abis) or "空"), []))
    else:
        results.append(("PASS", "P14b entry/libs 只留 arm64-v8a", "目录不存在（未投放 so）", []))

    soft = []
    for item in SOFT_CHECKS:
        level, title, detail, notes = check(item, verbose)
        soft.append((level, title, detail, notes))

    order = {"FAIL": 0, "PASS": 1}
    results.sort(key=lambda r: order.get(r[0], 2))
    mark = {"FAIL": "[丢失]", "PASS": "[在位]"}
    for level, title, detail, notes in results:
        line = "%s %s" % (mark[level], title)
        if detail:
            line += "：" + detail
        print(line)
        for n in notes:
            print("         " + n)
        if level == "FAIL":
            print("         -> 对照 docs/local-patches.md 恢复这条，别按新代码重写")

    print("")
    soft_fail = [s for s in soft if s[0] == "FAIL"]
    if soft:
        print("本机配置（不算未通过）：")
        for level, title, detail, _ in soft:
            print("  %s %s：%s" % ("[注意]" if level == "FAIL" else "[在位]", title, detail))
        print("")

    fails = sum(1 for r in results if r[0] == "FAIL")
    print("补丁通过 %d 项，丢失 %d 项。" % (len(results) - fails, fails))
    if fails:
        print("有本地补丁丢了。按 docs/local-patches.md 恢复后再编 so / 打包。")
        return 1
    if soft_fail:
        print("补丁都在。上面本机配置的注意项按需处理（C1 关系到发布签名）。")
    else:
        print("本地补丁全部在位。别忘了真机回归：菜单拖动、滚轮方向、画布打字、PSD 打开。")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
