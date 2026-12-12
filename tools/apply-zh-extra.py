#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把 engine/zh-extra.tsv 里中文词条补进上游的 zh-hans.tsv。

上游 0.25 的简体中文目录相对其它语言缺了一大截（577 条在界面上真的会用到的字面量），
缺的词条不会报错，只是那句话继续显示英文 —— 上架前必须补齐。

本脚本幂等：只补「目标文件里还没有的」条目，重复运行不会产生重复行。
用法：python tools/apply-zh-extra.py <上游源码树根>
"""
import io
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
EXTRA = os.path.join(os.path.dirname(HERE), "engine", "zh-extra.tsv")
TARGET = os.path.join("crates", "ui-egui", "src", "i18n", "zh-hans.tsv")


def read_keys(path):
    """返回 {(context, source)} 集合。"""
    keys = set()
    with io.open(path, encoding="utf-8") as f:
        for line in f:
            if line.startswith("#") or not line.strip():
                continue
            parts = line.rstrip("\n").split("\t")
            if len(parts) >= 3:
                keys.add((parts[0], parts[1]))
    return keys


def main():
    src = sys.argv[1] if len(sys.argv) > 1 else "."
    target = os.path.join(src, TARGET)
    if not os.path.isfile(target):
        print("找不到 %s，跳过" % target)
        return 0
    if not os.path.isfile(EXTRA):
        print("找不到 %s，跳过" % EXTRA)
        return 0

    have = read_keys(target)
    added = 0
    with io.open(EXTRA, encoding="utf-8-sig") as f, io.open(target, "a", encoding="utf-8", newline="\n") as out:
        for line in f:
            line = line.rstrip("\n")
            if not line or line.startswith("#"):
                continue
            parts = line.split("\t")
            if len(parts) != 2:
                print("跳过格式不对的行：%r" % line[:60])
                continue
            source, translation = parts
            if ("", source) in have:
                continue
            out.write("\t%s\t%s\n" % (source, translation))
            have.add(("", source))
            added += 1
    print("中文词条：新增 %d 条（目标文件 %s）" % (added, target))
    return 0


if __name__ == "__main__":
    sys.exit(main())
