#!/usr/bin/env bash
#
# download_models.sh — 把 PP-OCRv4 mobile 的四个文件下到仓库根的 Models/。
#
#   用法：Scripts/download_models.sh
#
# 产物（均不进 git，见 .gitignore）：
#   Models/ch_PP-OCRv4_det_infer.onnx            4.5 MiB  检测（DBNet）
#   Models/ch_ppocr_mobile_v2.0_cls_infer.onnx   572 KiB  方向分类
#   Models/ch_PP-OCRv4_rec_infer.onnx           10.4 MiB  识别（SVTR-LCNet，CTC）
#   Models/ppocr_keys_v1.txt                     26 KiB   中文字典，6623 行
#
# 全部是 Apache-2.0 的 PaddleOCR 开源权重，ONNX 版由 RapidOCR 项目导出。
# 每个文件都校验 SHA256（见下面的 *_SHA 常量），对不上就删掉重试下一个渠道。
#
# 渠道顺序是在本机实测过的，从快到慢：
#   1. HuggingFace            huggingface.co/SWHL/RapidOCR          ← 实测可用，最快
#   2. HuggingFace 镜像        hf-mirror.com                         ← 同一批文件
#   3. ModelScope             RapidAI/RapidOCR                       ← 同一批文件，文件名不同
#   字典另走：
#   1. jsDelivr 的 GitHub 镜像  cdn/fastly/gcore.jsdelivr.net          ← 实测可用
#   2. PyPI 的 paddleocr wheel（里面那份字典和上面逐字节一致）
#
# GitHub 直连（release 页、raw.githubusercontent）在本机网络下一律 404，所以**不试**。
#
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEST="$REPO_ROOT/Models"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

DET_NAME="ch_PP-OCRv4_det_infer.onnx"
CLS_NAME="ch_ppocr_mobile_v2.0_cls_infer.onnx"
REC_NAME="ch_PP-OCRv4_rec_infer.onnx"
DICT_NAME="ppocr_keys_v1.txt"

DET_SHA="d2a7720d45a54257208b1e13e36a8479894cb74155a5efe29462512d42f49da9"
CLS_SHA="e47acedf663230f8863ff1ab0e64dd2d82b838fceb5957146dab185a89d6215c"
REC_SHA="48fc40f24f6d2a207a2b1091d3437eb3cc3eb6b676dc3ef9c37384005483683b"
DICT_SHA="28b2362ad4ab2dc38769aa72feb535e3a9ddb3fd2a7585a05920e6393b1dc7f7"

# HuggingFace 仓库里的相对路径
HF_REPO="SWHL/RapidOCR"
DET_HF="PP-OCRv4/ch_PP-OCRv4_det_infer.onnx"
CLS_HF="PP-OCRv1/ch_ppocr_mobile_v2.0_cls_infer.onnx"
REC_HF="PP-OCRv4/ch_PP-OCRv4_rec_infer.onnx"

# ModelScope 仓库里的相对路径（同样的权重，导出时换了命名）
MS_REPO="RapidAI/RapidOCR"
DET_MS="onnx/PP-OCRv4/det/ch_PP-OCRv4_det_mobile.onnx"
CLS_MS="onnx/PP-OCRv4/cls/ch_ppocr_mobile_v2.0_cls_mobile.onnx"
REC_MS="onnx/PP-OCRv4/rec/ch_PP-OCRv4_rec_mobile.onnx"

PADDLEOCR_VERSION="2.7.3"
PADDLEOCR_TAG="v2.7.0"

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[error]\033[0m %s\n' "$*" >&2; exit 1; }

sha256_of() { shasum -a 256 "$1" | awk '{print $1}'; }

# 已经下好且校验通过就跳过。
already_good() {
  local path="$1" want="$2"
  [[ -f "$path" ]] || return 1
  [[ "$(sha256_of "$path")" == "$want" ]]
}

# 下载 + 校验。断点续传开着，慢到 2KB/s 持续 15 秒就放弃这个渠道。
# 用法：try_download <url> <目标路径> <期望sha256>
try_download() {
  local url="$1" out="$2" want="$3"
  local tmp="$out.part"
  if curl -fL -C - --retry 2 --retry-delay 2 \
          --connect-timeout 20 --speed-time 15 --speed-limit 2000 --max-time 900 \
          --progress-bar -o "$tmp" "$url"; then
    local got
    got="$(sha256_of "$tmp")"
    if [[ "$got" == "$want" ]]; then
      mv "$tmp" "$out"
      return 0
    fi
    warn "SHA256 不符：期望 $want，实际 ${got}"
  fi
  rm -f "$tmp"
  return 1
}

# 三个 ONNX 走同一套渠道。
# 用法：fetch_model <文件名> <sha256> <hf路径> <modelscope路径>
fetch_model() {
  local name="$1" want="$2" hf_path="$3" ms_path="$4"
  local out="$DEST/$name"

  if already_good "$out" "$want"; then
    log "$name 已存在且校验通过，跳过。"
    return 0
  fi

  log "下载 $name"
  for host in "https://huggingface.co" "https://hf-mirror.com"; do
    if try_download "$host/$HF_REPO/resolve/main/$hf_path" "$out" "$want"; then
      log "  ← $host"
      return 0
    fi
    warn "  $host 失败，换下一个渠道"
  done

  local ms_url="https://www.modelscope.cn/api/v1/models/$MS_REPO/repo?Revision=master&FilePath=$ms_path"
  if try_download "$ms_url" "$out" "$want"; then
    log "  ← ModelScope"
    return 0
  fi

  die "$name 所有渠道都失败了。手动放一份到 $out 再重跑即可（SHA256 $want）。"
}

# 字典：jsDelivr 的三个边缘域名，再不行从 PyPI 的 paddleocr wheel 里抠。
fetch_dictionary() {
  local out="$DEST/$DICT_NAME"
  if already_good "$out" "$DICT_SHA"; then
    log "$DICT_NAME 已存在且校验通过，跳过。"
    return 0
  fi

  log "下载 $DICT_NAME"
  local path="gh/PaddlePaddle/PaddleOCR@$PADDLEOCR_TAG/ppocr/utils/$DICT_NAME"
  for host in "https://cdn.jsdelivr.net" "https://fastly.jsdelivr.net" "https://gcore.jsdelivr.net"; do
    if try_download "$host/$path" "$out" "$DICT_SHA"; then
      log "  ← $host"
      return 0
    fi
    warn "  $host 失败，换下一个渠道"
  done

  log "  回退到 PyPI 的 paddleocr==$PADDLEOCR_VERSION wheel"
  local meta url
  if meta="$(curl -fsSL --connect-timeout 20 --max-time 120 \
             "https://pypi.org/pypi/paddleocr/$PADDLEOCR_VERSION/json")"; then
    url="$(printf '%s' "$meta" | python3 -c '
import json, sys
data = json.load(sys.stdin)
wheels = [u["url"] for u in data["urls"] if u["filename"].endswith(".whl")]
print(wheels[0] if wheels else "")
')"
    if [[ -n "$url" ]] \
       && curl -fL --progress-bar --connect-timeout 20 --max-time 300 -o "$WORK/paddleocr.whl" "$url" \
       && unzip -p "$WORK/paddleocr.whl" "paddleocr/ppocr/utils/$DICT_NAME" > "$WORK/$DICT_NAME" \
       && [[ "$(sha256_of "$WORK/$DICT_NAME")" == "$DICT_SHA" ]]; then
      mv "$WORK/$DICT_NAME" "$out"
      log "  ← PyPI"
      return 0
    fi
  fi

  die "$DICT_NAME 所有渠道都失败了。手动放一份到 $out 再重跑即可（SHA256 $DICT_SHA）。"
}

command -v curl    >/dev/null || die "需要 curl"
command -v shasum  >/dev/null || die "需要 shasum"
command -v unzip   >/dev/null || die "需要 unzip"
command -v python3 >/dev/null || die "需要 python3"

mkdir -p "$DEST"

fetch_model "$DET_NAME" "$DET_SHA" "$DET_HF" "$DET_MS"
fetch_model "$CLS_NAME" "$CLS_SHA" "$CLS_HF" "$CLS_MS"
fetch_model "$REC_NAME" "$REC_SHA" "$REC_HF" "$REC_MS"
fetch_dictionary

log "完成：$DEST"
ls -la "$DEST"
cat <<'EOF'

提示：
  - 开发时什么都不用配，ModelBundle 会自动搜索仓库根的 Models/。
  - 也可以用 PIXPIN_MODELS_DIR=/path/to/models 指定别处。
  - 权重是 Apache-2.0 的 PaddleOCR PP-OCRv4 mobile，ONNX 由 RapidOCR 导出。
EOF
