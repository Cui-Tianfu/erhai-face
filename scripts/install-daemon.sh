#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BIN_PATH="/usr/local/bin/erhai-face"
if [[ ! -x "$BIN_PATH" ]]; then
  BIN_PATH="$ROOT_DIR/build/erhai-face"
fi

PLIST_DIR="$HOME/Library/LaunchAgents"
PLIST_PATH="$PLIST_DIR/com.erhai.face-unlock.plist"
CONFIG_DIR="$HOME/.config/erhai-face"
mkdir -p "$PLIST_DIR" "$CONFIG_DIR"
chmod 700 "$CONFIG_DIR"

cat > "$PLIST_PATH" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.erhai.face-unlock</string>
    <key>ProgramArguments</key>
    <array>
        <string>${BIN_PATH}</string>
        <string>unlock-daemon</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>ProcessType</key>
    <string>Interactive</string>
    <key>StandardOutPath</key>
    <string>${HOME}/.config/erhai-face/launchd.out.log</string>
    <key>StandardErrorPath</key>
    <string>${HOME}/.config/erhai-face/launchd.err.log</string>
</dict>
</plist>
EOF

launchctl bootout "gui/$(id -u)" "$PLIST_PATH" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST_PATH"
launchctl enable "gui/$(id -u)/com.erhai.face-unlock" || true

echo "✓ 已安装并启动锁屏人脸解锁守护进程: $PLIST_PATH"
echo "提示："
echo "  1. 请确保已运行 erhai-face set-password"
echo "  2. 请运行 erhai-face check-accessibility --prompt 并在系统设置里允许「辅助功能」"
echo "  3. 查看日志: tail -f ~/.config/erhai-face/daemon.log"
echo "  4. 卸载: make uninstall-daemon"
