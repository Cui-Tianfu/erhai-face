#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
MODELS_DIR="$ROOT_DIR/Models"
mkdir -p "$MODELS_DIR"

YUNET_URL="https://github.com/opencv/opencv_zoo/raw/main/models/face_detection_yunet/face_detection_yunet_2023mar.onnx"
YUNET_SHA="8f2383e4dd3cfbb4553ea8718107fc0423210dc964f9f4280604804ed2552fa4"

MBF_URL="https://huggingface.co/deepghs/insightface/resolve/main/buffalo_s/w600k_mbf.onnx"
MBF_URL_MIRROR="https://hf-mirror.com/deepghs/insightface/resolve/main/buffalo_s/w600k_mbf.onnx"
MBF_SHA="9cc6e4a75f0e2bf0b1aed94578f144d15175f357bdc05e815e5c4a02b319eb4f"

verify_sha() {
  local file="$1"
  local expected="$2"
  local actual
  actual="$(shasum -a 256 "$file" | awk '{print $1}')"
  if [[ "$actual" != "$expected" ]]; then
    echo "✗ SHA-256 校验失败: $file"
    echo "  期望: $expected"
    echo "  实际: $actual"
    exit 1
  fi
  echo "✓ 校验通过: $(basename "$file")"
}

download_file() {
  local dest="$1"
  local url="$2"
  local expected_sha="$3"
  local fallback="${4:-}"

  if [[ -f "$dest" ]]; then
    local existing_sha
    existing_sha="$(shasum -a 256 "$dest" | awk '{print $1}')"
    if [[ "$existing_sha" == "$expected_sha" ]]; then
      echo "✓ 已存在且校验通过: $(basename "$dest")"
      return 0
    fi
  fi

  local tmp="${dest}.tmp"
  rm -f "$tmp"
  echo "正在下载 $(basename "$dest")..."
  if curl -fL --retry 3 --connect-timeout 15 -o "$tmp" "$url"; then
    mv "$tmp" "$dest"
  elif [[ -n "$fallback" ]]; then
    echo "主地址下载失败，尝试镜像: $fallback"
    curl -fL --retry 3 --connect-timeout 15 -o "$tmp" "$fallback"
    mv "$tmp" "$dest"
  else
    rm -f "$tmp"
    exit 1
  fi
  verify_sha "$dest" "$expected_sha"
}

echo "提示：w600k_mbf.onnx 来自 InsightFace buffalo_s，请遵守上游非商用研究许可。"
download_file "$MODELS_DIR/yunet.onnx" "$YUNET_URL" "$YUNET_SHA"
download_file "$MODELS_DIR/w600k_mbf.onnx" "$MBF_URL" "$MBF_SHA" "$MBF_URL_MIRROR"

echo ""
echo "✓ 模型下载完成，保存在: $MODELS_DIR"
