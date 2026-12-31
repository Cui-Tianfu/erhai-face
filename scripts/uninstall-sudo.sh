#!/usr/bin/env bash
set -euo pipefail

SUDO_LOCAL="/etc/pam.d/sudo_local"
PAM_DST="/usr/local/lib/pam/pam_erhaiface.so"

if [[ -f "$SUDO_LOCAL" ]] && grep -q "pam_erhaiface.so" "$SUDO_LOCAL"; then
  echo "正在从 $SUDO_LOCAL 移除 pam_erhaiface.so..."
  TMP_FILE="$(mktemp)"
  grep -v "pam_erhaiface.so" "$SUDO_LOCAL" > "$TMP_FILE" || true
  sudo install -m 0644 -o root -g wheel "$TMP_FILE" "$SUDO_LOCAL"
  rm -f "$TMP_FILE"
fi

if [[ -f "$PAM_DST" ]]; then
  echo "正在删除 $PAM_DST..."
  sudo rm -f "$PAM_DST"
fi

echo "✓ 已卸载 sudo 人脸认证模块（立即恢复纯密码 sudo）。"
