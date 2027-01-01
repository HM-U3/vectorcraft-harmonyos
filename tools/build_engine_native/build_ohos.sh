#!/usr/bin/env bash
# 交叉编译鸿蒙原生引擎，并把 libvectorcraft_native.so 放进本工程。
#
#   bash tools/build_engine_native/build_ohos.sh <VectorCraft Rust 源码目录> [选项]
#
# 选项：
#   --app <目录>   要投放 .so 的鸿蒙工程（默认：本仓库根目录）
#   --hap          投放后再跑一次 hvigor assembleHap
#   --debug        编 debug 而不是 release
#   --fast         快速迭代：把 release 的 codegen-units 从 1 提到 16。
#                  上游 [profile.release] 是 codegen-units = 1 + thin LTO，改一行 Rust
#                  就要整条 LTO 链路重跑、且单线程吃不满多核（实测 1.5 小时）。
#                  给 16 后每个 crate 的 codegen 并行，约 20 分钟出包，代价是 so 略大、
#                  运行性能略降。正式出包不要带这个参数。
#
# 环境变量：
#   OHOS_SDK   DevEco SDK 的 openharmony 目录
#              （默认 "D:/ohsdk/default/openharmony"；本机 SDK 现位于 "C:/Program Files/Huawei/DevEco Studio/sdk"，/d/ohsdk 仍保留
#               的目录联接，SDK 路径带空格会让 cc-rs 把 --sysroot 切碎）
#   HVIGOR     hvigorw 路径（默认 "C:/Program Files/Huawei/DevEco Studio/tools/hvigor/bin/hvigorw.bat"）
set -euo pipefail

APP="$(cd "$(dirname "$0")/../.." && pwd)"
SRC=""
DO_HAP=0
PROFILE=release
FAST=0
STRIP_ONLY=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --app) APP="$2"; shift 2 ;;
    --hap) DO_HAP=1; shift ;;
    --debug) PROFILE=debug; shift ;;
    --fast) FAST=1; shift ;;
    --strip-only) STRIP_ONLY=1; shift ;;
    -*) echo "未知参数: $1" >&2; exit 2 ;;
    *) SRC="$1"; shift ;;
  esac
done

if [[ -z "$SRC" ]]; then
  echo "用法: bash tools/build_engine_native/build_ohos.sh <VectorCraft Rust 源码目录> [--hap]" >&2
  exit 2
fi
SRC="$(cd "$SRC" && pwd)"

SDK="${OHOS_SDK:-D:/ohsdk/default/openharmony}"
HVIGOR="${HVIGOR:-C:/Program Files/Huawei/DevEco Studio/tools/hvigor/bin/hvigorw.bat}"
TARGET=aarch64-unknown-linux-ohos
NDK="$SDK/native"

if [[ ! -d "$NDK/sysroot" ]]; then
  echo "错误：在 $SDK 下找不到 NDK（native/sysroot）。请设置 OHOS_SDK。" >&2
  exit 1
fi

# 目标链接器必须写进源码树的 .cargo/config.toml（cargo 只认这一处，环境变量
# CC_* 只管 C 依赖的编译）。换机器时路径不同，这里按当前 OHOS_SDK 覆盖该块。
write_cargo_config() {
  local cfg="$SRC/.cargo/config.toml"
  mkdir -p "$SRC/.cargo"
  if [[ -f "$cfg" ]] && grep -q "^\[target.aarch64-unknown-linux-ohos\]" "$cfg"; then
    echo "==> .cargo/config.toml 已含 HarmonyOS 目标块，保持不变（如路径变了请删掉该块后重跑）"
    return
  fi
  cat >> "$cfg" <<EOF

# HarmonyOS 原生目标（本机 DevEco SDK 路径）
[target.aarch64-unknown-linux-ohos]
linker = "$NDK/llvm/bin/clang"
rustflags = [
    "-Clink-arg=--target=aarch64-linux-ohos",
    "-Clink-arg=--sysroot=$NDK/sysroot",
    "-Clink-arg=-D__MUSL__",
    "-Clink-arg=-fuse-ld=lld",
    "-Clink-arg=-lnative_window",
    "-Clink-arg=-lhilog_ndk.z",
]
EOF
  echo "==> 已写入 $cfg 的 HarmonyOS 目标块"
}

write_cargo_config

# Git Bash 下 PATH 里没有 cargo/rustup，补一条（Windows 的 rustup 装在 ~/.cargo/bin）。
# 必须放在所有 rustup / cargo 调用之前。
if ! command -v cargo >/dev/null 2>&1 && [[ -x "$HOME/.cargo/bin/cargo" ]]; then
  export PATH="$HOME/.cargo/bin:$PATH"
fi

# 0.27 起上游加了 rust-toolchain.toml，把工具链钉在 1.100.0（只有 msvc 版、没有 OHOS 目标）。
# 交叉编译必须用装了 aarch64-unknown-linux-ohos 的 gnu 工具链；rustup 认这个环境变量优先于
# 目录里的 rust-toolchain.toml。
export RUSTUP_TOOLCHAIN="${RUSTUP_TOOLCHAIN:-stable-x86_64-pc-windows-gnu}"

# 宿主 crate 随本仓库一起维护（engine/vectorcraft-ohos），编译前铺进上游源码树。
# 上游没有这个目录 —— 它是本项目新写的，所以必须从这里同步过去，改代码也改这边。
#
# 必须逐文件比对再复制：`cp -R` 会刷新所有文件的 mtime，cargo 看到 mtime 变了就认为
# 源码有改动 → 触发一次完整重新链接（thin LTO + codegen-units=1，实测 2 小时）。
sync_host() {  # $1 = 源目录, $2 = 目标目录
  local src="$1" dst="$2" rel changed=0
  mkdir -p "$dst"
  while IFS= read -r rel; do
    if ! cmp -s "$src/$rel" "$dst/$rel" 2>/dev/null; then
      mkdir -p "$dst/$(dirname "$rel")"
      cp -p "$src/$rel" "$dst/$rel"
      changed=$((changed + 1))
    fi
  done < <(cd "$src" && find . -type f)
  if [[ "$changed" == "0" ]]; then
    echo "==> 宿主 crate 无改动，跳过（保留 mtime，不触发重链接）"
  else
    echo "==> 宿主 crate 同步了 $changed 个文件 → $dst"
  fi
}

HOST="$(cd "$(dirname "$0")/../.." && pwd)/engine/vectorcraft-ohos"
if [[ "$STRIP_ONLY" == "0" ]]; then
  if [[ -d "$HOST" ]]; then
    sync_host "$HOST" "$SRC/apps/vectorcraft-ohos"
  else
    echo "警告：找不到 $HOST，将沿用源码树里现有的 apps/vectorcraft-ohos" >&2
  fi

  # 中文词条：上游 zh-hans.tsv 缺一大截（界面上会继续显示英文），engine/zh-extra.tsv 里的译文
  # 在每次编译前补进去；幂等，已存在的键不会重复写。
  ZH_TOOL="$(cd "$(dirname "$0")/../.." && pwd)/tools/apply-zh-extra.py"
  if [[ -f "$ZH_TOOL" ]]; then
    python "$ZH_TOOL" "$SRC"
  fi

  # 0.27 依赖修补：serialport → nix 0.26.4 不认 target_env="ohos"，用 engine/patches 里
  # 的副本替换（把 musl 判定扩到 ohos），并在工作区 Cargo.toml 的 [patch.crates-io] 挂上。
  DEP_TOOL="$(cd "$(dirname "$0")/../.." && pwd)/tools/apply-ohos-deps.py"
  if [[ -f "$DEP_TOOL" ]]; then
    python "$DEP_TOOL" "$SRC"
  fi

  if ! rustup target list --installed | grep -qx "$TARGET"; then
    echo "==> 安装 Rust 目标 $TARGET"
    rustup target add "$TARGET"
  fi
else
  echo "==> --strip-only：跳过宿主同步与编译，直接处理已有产物"
fi

export OHOS_NDK_HOME="$SDK"
export CC_aarch64_unknown_linux_ohos="$NDK/llvm/bin/clang"
export AR_aarch64_unknown_linux_ohos="$NDK/llvm/bin/llvm-ar"
export CXX_aarch64_unknown_linux_ohos="$NDK/llvm/bin/clang++"
export CFLAGS_aarch64_unknown_linux_ohos="--sysroot=$NDK/sysroot -D__MUSL__"

cd "$SRC"
if [[ "$PROFILE" == "release" ]]; then
  OUT="$SRC/target/$TARGET/release"
else
  OUT="$SRC/target/$TARGET/debug"
fi

if [[ "$STRIP_ONLY" == "0" ]]; then
  echo "==> cargo build -p vectorcraft-ohos ($PROFILE, $TARGET)"
  if [[ "$PROFILE" == "release" ]]; then
    if [[ "$FAST" == "1" ]]; then
      # cargo 允许用 CARGO_PROFILE_<NAME>_<KEY> 覆盖 profile，不用改上游 Cargo.toml。
      # 注意：切换这两个变量会让整棵依赖树重新编译一次。
      export CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16
      echo "==> --fast：codegen-units=16（正式出包请去掉）"
    fi
    cargo build -p vectorcraft-ohos --release --target "$TARGET"
  else
    cargo build -p vectorcraft-ohos --target "$TARGET"
  fi
fi

SO="$OUT/libvectorcraft_native.so"

# 剥符号表：未 strip 约 92 MB，strip 后 78 MB，运行行为完全一致。
# 带符号副本留在同目录（*.unstripped.so），回溯崩溃栈时才用得到。
if [[ -x "$NDK/llvm/bin/llvm-strip" ]]; then
  cp "$SO" "$OUT/libvectorcraft_native.unstripped.so"
  "$NDK/llvm/bin/llvm-strip" --strip-unneeded "$SO"
  echo "==> 已 strip（体积 $(wc -c < "$SO") 字节，带符号副本保留在 $OUT）"
else
  echo "警告：找不到 $NDK/llvm/bin/llvm-strip，产物未剥符号（约 92 MB）" >&2
fi

echo "==> 产出 $(wc -c < "$SO") 字节"

DEST="$APP/entry/libs/arm64-v8a"
mkdir -p "$DEST"
cp "$SO" "$DEST/"
echo "==> 已投放 $DEST/libvectorcraft_native.so"

if [[ "$DO_HAP" == "1" ]]; then
  echo "==> hvigor assembleHap"
  ( cd "$APP" && DEVECO_SDK_HOME="$(dirname "$SDK")" HOS_SDK_HOME="$(dirname "$SDK")" \
      "$HVIGOR" --mode module -p product=default assembleHap --no-daemon )
fi
