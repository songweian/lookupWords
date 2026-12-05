#!/usr/bin/env bash
#
# fetch_onnxruntime.sh — 把官方 ONNX Runtime 的 macOS arm64 动态库放到 Vendor/onnxruntime。
#
#   用法：Scripts/fetch_onnxruntime.sh [版本号]
#   默认版本见下面的 DEFAULT_VERSION。
#
# 产物（均不进 git，见 .gitignore）：
#   Vendor/onnxruntime/lib/libonnxruntime.dylib        ← 运行时 dlopen 的目标
#   Vendor/onnxruntime/lib/libonnxruntime.<ver>.dylib
#   Vendor/onnxruntime/include/                        ← 仅官方 tgz 渠道会有
#   Vendor/onnxruntime/VERSION
#
# C API 头文件已经 vendored 在 Sources/COnnxRuntime/include/，所以**不跑这个脚本也能
# `swift build`**；只有真正要做推理时才需要这个 dylib。
#
set -euo pipefail

DEFAULT_VERSION="1.32.0"
VERSION="${1:-$DEFAULT_VERSION}"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEST="$REPO_ROOT/Vendor/onnxruntime"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*" >&2; }
die() { printf '\033[1;31m[error]\033[0m %s\n' "$*" >&2; exit 1; }

if [[ "$(uname -s)" != "Darwin" || "$(uname -m)" != "arm64" ]]; then
  die "本脚本只支持 Apple Silicon 的 macOS（当前：$(uname -s)/$(uname -m)）"
fi

if [[ -f "$DEST/VERSION" && "$(cat "$DEST/VERSION")" == "$VERSION" ]]; then
  # 注意：变量后面紧跟中文标点时必须用 ${} 包起来，否则 bash 会把多字节标点
  # 当成变量名的一部分，在 set -u 下报 unbound variable。
  log "Vendor/onnxruntime 已经是 ${VERSION}，跳过下载。要强制重下请先 rm -rf Vendor/onnxruntime"
  exit 0
fi

# --- 渠道 1：GitHub Release 的官方 tgz（含头文件 + dylib，首选） --------------
fetch_from_github() {
  local url="https://github.com/microsoft/onnxruntime/releases/download/v${VERSION}/onnxruntime-osx-arm64-${VERSION}.tgz"
  log "尝试官方 GitHub Release：$url"
  curl -fL --progress-bar --retry 3 --connect-timeout 20 -o "$WORK/ort.tgz" "$url" || return 1
  tar xzf "$WORK/ort.tgz" -C "$WORK" || return 1
  local src
  src="$(find "$WORK" -maxdepth 1 -type d -name 'onnxruntime-osx-arm64-*' | head -1)"
  [[ -n "$src" ]] || return 1
  mkdir -p "$DEST/lib" "$DEST/include"
  cp -R "$src/lib/." "$DEST/lib/"
  cp -R "$src/include/." "$DEST/include/"
  [[ -f "$src/LICENSE" ]] && cp "$src/LICENSE" "$DEST/LICENSE"
  return 0
}

# --- 渠道 2：NuGet（微软官方 feed，含头文件 + osx-arm64 dylib） --------------
# GitHub Release 在部分网络环境下不可达，NuGet 上是同一批官方产物。
fetch_from_nuget() {
  local url="https://api.nuget.org/v3-flatcontainer/microsoft.ml.onnxruntime/${VERSION}/microsoft.ml.onnxruntime.${VERSION}.nupkg"
  log "尝试 NuGet：$url"
  curl -fL --progress-bar --retry 3 --connect-timeout 20 -o "$WORK/ort.nupkg" "$url" || return 1
  rm -rf "$WORK/nu" && mkdir -p "$WORK/nu"
  unzip -q "$WORK/ort.nupkg" -d "$WORK/nu" \
    'build/native/include/*' 'runtimes/osx-arm64/native/*' 'LICENSE' || return 1

  local dylib="$WORK/nu/runtimes/osx-arm64/native/libonnxruntime.dylib"
  [[ -f "$dylib" ]] || return 1

  mkdir -p "$DEST/lib" "$DEST/include"
  cp "$dylib" "$DEST/lib/"
  cp -R "$WORK/nu/build/native/include/." "$DEST/include/"
  [[ -f "$WORK/nu/LICENSE" ]] && cp "$WORK/nu/LICENSE" "$DEST/LICENSE"
  return 0
}

# --- 渠道 3：PyPI wheel（只有 dylib，没有头文件；前两个都不可达时的兜底） ----
fetch_from_pypi() {
  log "回退到 PyPI wheel（onnxruntime==$VERSION, macosx arm64）"
  local meta url
  meta="$(curl -fsSL --retry 3 --connect-timeout 20 "https://pypi.org/pypi/onnxruntime/${VERSION}/json")" || return 1
  url="$(printf '%s' "$meta" | python3 -c '
import json, sys
data = json.load(sys.stdin)
candidates = [u["url"] for u in data["urls"]
              if "macosx" in u["filename"] and "arm64" in u["filename"] and u["filename"].endswith(".whl")]
print(candidates[-1] if candidates else "")
')" || return 1
  [[ -n "$url" ]] || return 1

  curl -fL --progress-bar --retry 3 --connect-timeout 20 -o "$WORK/ort.whl" "$url" || return 1
  rm -rf "$WORK/whl" && mkdir -p "$WORK/whl"
  unzip -q "$WORK/ort.whl" -d "$WORK/whl" || return 1

  local dylib
  dylib="$(find "$WORK/whl" -name 'libonnxruntime*.dylib' | head -1)"
  [[ -n "$dylib" ]] || return 1

  mkdir -p "$DEST/lib"
  cp "$dylib" "$DEST/lib/"
  [[ -f "$WORK/whl/onnxruntime/LICENSE" ]] && cp "$WORK/whl/onnxruntime/LICENSE" "$DEST/LICENSE"
  warn "PyPI wheel 不含 C API 头文件；工程用的是 Sources/COnnxRuntime/include/ 里 vendored 的那一份。"
  return 0
}

mkdir -p "$DEST"
if ! fetch_from_github; then
  warn "官方 GitHub Release 不可达或该版本不存在，换 NuGet。"
  if ! fetch_from_nuget; then
    warn "NuGet 也不可达，换 PyPI。"
    fetch_from_pypi || die "三个渠道都失败了。请手动把 libonnxruntime.dylib 放到 $DEST/lib/ 后重试。"
  fi
fi

# --- 规范化：保证存在一个无版本号的 libonnxruntime.dylib ---------------------
cd "$DEST/lib"
if [[ ! -e libonnxruntime.dylib ]]; then
  versioned="$(find . -maxdepth 1 -name 'libonnxruntime.*.dylib' | head -1)"
  [[ -n "$versioned" ]] || die "$DEST/lib 下没有找到 libonnxruntime*.dylib"
  ln -sf "$(basename "$versioned")" libonnxruntime.dylib
fi

# dylib 的 install_name 必须是 @rpath 形式，package_app.sh 才能把它搬进 Frameworks。
real_dylib="$(readlink libonnxruntime.dylib || echo libonnxruntime.dylib)"
install_name_tool -id "@rpath/libonnxruntime.dylib" "$real_dylib" 2>/dev/null || \
  warn "install_name_tool 改写失败（dylib 可能已签名），package_app.sh 会再试一次。"
codesign --force --sign - "$real_dylib" 2>/dev/null || true

printf '%s' "$VERSION" > "$DEST/VERSION"

log "完成：$DEST"
ls -la "$DEST/lib"
printf '\n提示：要让 App 在开发时找到它，什么都不用做——ORTRuntime 会自动搜索 Vendor/onnxruntime/lib。\n'
printf '      也可以用 PIXPIN_ORT_DYLIB=/path/to/libonnxruntime.dylib 覆盖。\n'
