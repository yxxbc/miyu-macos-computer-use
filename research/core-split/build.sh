#!/bin/zsh
# core-split 验证构建：多文件 swiftc，输出只落本目录 build/，不安装/不覆盖
# 现有交付物；不做 codesign、不组装 .app（那仍归 native/build.sh 的后续步骤）。
#
# 用法：
#   ./build.sh                 # 编译 src/*.swift -> build/MiyuComputerUse
#   ./build.sh --clean         # 构建前删除 build/
#   OUT=/path/to/bin ./build.sh  # 自定义输出路径（仍建议留在本目录内）
#
# 未来原生布局对齐：正式拆分时把 src/ 换成 native/src/，glob 方式不变：
#   swiftc -O -o "$APP/Contents/MacOS/MiyuComputerUse" \
#     $(find native/src -name '*.swift' | sort) \
#     -framework AppKit -framework ApplicationServices \
#     -framework ScreenCaptureKit -framework LocalAuthentication
set -euo pipefail
cd "$(dirname "$0")"

SRC_DIR="${SRC_DIR:-src}"
OUT="${OUT:-build/MiyuComputerUse}"

if [[ "${1:-}" == "--clean" ]]; then
  rm -rf build
fi

# 与原 native/build.sh 相同的框架集合与 -O；仅把单个 native/main.swift
# 换成 find 出的多文件列表（按文件名排序保证命令可复现；
# 同模块多文件时 swiftc 的文件顺序不影响语义，排序只为日志稳定）。
sources=(${(f)"$(find "$SRC_DIR" -name '*.swift' -type f | sort)"})
if (( ${#sources} == 0 )); then
  echo "error: no .swift files under $SRC_DIR/" >&2
  exit 1
fi

echo "sources (${#sources}):"
printf '  %s\n' "${sources[@]}"
mkdir -p "$(dirname "$OUT")"

echo "+ swiftc -O -o $OUT ${sources[*]} -framework AppKit -framework ApplicationServices -framework ScreenCaptureKit -framework LocalAuthentication"
swiftc -O -o "$OUT" "${sources[@]}" \
  -framework AppKit -framework ApplicationServices \
  -framework ScreenCaptureKit -framework LocalAuthentication

echo "built: $OUT"
ls -l "$OUT"
file "$OUT"
