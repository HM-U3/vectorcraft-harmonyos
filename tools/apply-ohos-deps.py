#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""0.27 的 OHOS 依赖修补：把修补过的 nix 0.26.4 注入上游源码树。

为什么需要：
  0.27 新增 vectorcraft-cut（刻字机），它的 `device` feature 拉进 serialport 4.10.1，
  后者无条件依赖 nix ^0.26。nix 0.26.4 写于 OHOS 目标之前：它的 cfg 只认
  target_env 的 gnu / musl / uclibc，target_env = "ohos" 落不进任何分支，而鸿蒙的
  libc 又没有 __fsword_t / O_FSYNC / ST_RELATIME —— 7 个编译错误。
  （0.25.3 只有 nix 0.31.3，那个版本已经能编 OHOS。）

修补：engine/patches/nix-0.26.4-ohos 是一份 nix 0.26.4 的副本，把 src 里所有
  target_env = "musl" 的判定扩成 any(target_env = "musl", target_env = "ohos")
  （鸿蒙用 musl libc，语义一致）。其余代码一行未动。

注入：
  1. 把 engine/patches/nix-0.26.4-ohos 同步到 <SRC>/patches/nix-0.26.4-ohos
  2. 在 <SRC>/Cargo.toml 的 [patch.crates-io] 下追加一行
     nix = { path = "patches/nix-0.26.4-ohos" }（幂等，重复运行不会重复写）

用法：python tools/apply-ohos-deps.py <VectorCraft 源码目录>
"""
import io
import os
import shutil
import sys

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC_CRATE = os.path.join(REPO, "engine", "patches", "nix-0.26.4-ohos")
REL = "patches/nix-0.26.4-ohos"
LINE = 'nix = { path = "patches/nix-0.26.4-ohos" }'


def sync_tree(src, dst):
    changed = 0
    for root, _dirs, files in os.walk(src):
        rel_dir = os.path.relpath(root, src)
        out_dir = dst if rel_dir == "." else os.path.join(dst, rel_dir)
        os.makedirs(out_dir, exist_ok=True)
        for name in files:
            a = os.path.join(root, name)
            b = os.path.join(out_dir, name)
            if not os.path.exists(b) or io.open(a, "rb").read() != io.open(b, "rb").read():
                shutil.copyfile(a, b)
                changed += 1
    return changed


def patch_manifest(src):
    manifest = os.path.join(src, "Cargo.toml")
    with io.open(manifest, encoding="utf-8") as f:
        text = f.read()
    if LINE in text:
        return False
    marker = "[patch.crates-io]\n"
    if marker not in text:
        sys.exit("error: Cargo.toml 里找不到 [patch.crates-io]（上游结构变了，请检查）")
    text = text.replace(marker, marker + LINE + "\n", 1)
    with io.open(manifest, "w", encoding="utf-8", newline="\n") as f:
        f.write(text)
    return True


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    src = os.path.abspath(sys.argv[1])
    if not os.path.isdir(src):
        sys.exit("error: 找不到源码目录 " + src)
    dst = os.path.join(src, *REL.split("/"))
    n = sync_tree(SRC_CRATE, dst)
    added = patch_manifest(src)
    print("==> OHOS 依赖补丁：nix 同步 %d 个文件，Cargo.toml 注入=%s" % (n, "是" if added else "已存在"))


if __name__ == "__main__":
    main()
