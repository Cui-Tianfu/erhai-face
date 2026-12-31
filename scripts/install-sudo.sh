#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BIN_SRC="$ROOT_DIR/build/erhai-face"
PAM_SRC="$ROOT_DIR/build/pam_erhaiface.so"
BIN_DST="/usr/local/bin/erhai-face"
PAM_DIR="/usr/local/lib/pam"
PAM_DST="$PAM_DIR/pam_erhaiface.so"
SUDO_LOCAL="/etc/pam.d/sudo_local"
PAM_LINE="auth       sufficient     /usr/local/lib/pam/pam_erhaiface.so"

if [[ ! -f "$BIN_SRC" || ! -f "$PAM_SRC" ]]; then
  echo "未找到编译产物，请先运行 make"
  exit 1
fi

echo "正在安装 erhai-face 到 $BIN_DST (root:wheel 0755)..."
sudo install -d -m 0755 -o root -g wheel /usr/local/bin "$PAM_DIR" /usr/local/share/erhai-face
sudo install -m 0755 -o root -g wheel "$BIN_SRC" "$BIN_DST"
sudo install -m 0644 -o root -g wheel "$PAM_SRC" "$PAM_DST"
if [[ -d "$ROOT_DIR/Resources" ]]; then
  echo "正在安装 Glance 动画资源到 /usr/local/share/erhai-face/..."
  sudo install -m 0644 -o root -g wheel "$ROOT_DIR/Resources/"* /usr/local/share/erhai-face/
fi
if compgen -G "$ROOT_DIR/Models/*.onnx" >/dev/null; then
  echo "正在安装 ONNX 人脸模型到 /usr/local/share/erhai-face/models/..."
  sudo install -d -m 0755 -o root -g wheel /usr/local/share/erhai-face/models
  sudo install -m 0644 -o root -g wheel "$ROOT_DIR/Models/"*.onnx /usr/local/share/erhai-face/models/
else
  echo "提示：未检测到 Models/*.onnx，跳过 ONNX 模型安装（可先运行 make download-models 获得 18ms 极速推理）。"
fi

if [[ ! -f "$SUDO_LOCAL" ]]; then
  echo "正在创建 $SUDO_LOCAL..."
  printf "# sudo_local: local config file which survives system update and is included for sudo\n%s\n" "$PAM_LINE" | sudo tee "$SUDO_LOCAL" >/dev/null
  sudo chmod 0644 "$SUDO_LOCAL"
  sudo chown root:wheel "$SUDO_LOCAL"
elif ! grep -q "pam_erhaiface.so" "$SUDO_LOCAL"; then
  echo "正在向 $SUDO_LOCAL 顶部添加 pam_erhaiface.so..."
  TMP_FILE="$(mktemp)"
  {
    printf "%s\n" "$PAM_LINE"
    cat "$SUDO_LOCAL"
  } > "$TMP_FILE"
  sudo install -m 0644 -o root -g wheel "$TMP_FILE" "$SUDO_LOCAL"
  rm -f "$TMP_FILE"
else
  echo "$SUDO_LOCAL 中已包含 pam_erhaiface.so，跳过修改。"
fi

echo "✓ sudo 人脸认证模块安装完成！"
echo "提示："
echo "  1. 先运行 erhai-face enroll 录入人脸"
echo "  2. 新开一个终端窗口测试: sudo -k && sudo echo OK"
echo "  3. 如需临时关闭: erhai-face pause；彻底卸载: make uninstall-sudo"
