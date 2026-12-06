#!/bin/bash
# StudioLamp 特権ヘルパーのアンインストールスクリプト
#
# 【注意】管理者権限が必要です。sudo で実行してください。
# 使い方: sudo ./scripts/uninstall_helper.sh
set -euo pipefail

HELPER_BIN_NAME="local.yottyan.studiolamp.helper"
PLIST_NAME="local.yottyan.studiolamp.helper.plist"
TARGET_BIN="/Library/PrivilegedHelperTools/$HELPER_BIN_NAME"
TARGET_PLIST="/Library/LaunchDaemons/$PLIST_NAME"
SOCKET_PATH="/var/run/studiolamp-helper.sock"
LOG_PATH="/var/log/studiolamp-helper.log"

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    echo "エラー: このスクリプトは root 権限が必要です。" >&2
    echo "実行方法: sudo $0" >&2
    exit 1
fi

echo "== StudioLamp 特権ヘルパーのアンインストール開始 =="

# 1. launchd サービス停止と登録解除
echo "launchd サービス停止..."
launchctl bootout system/local.yottyan.studiolamp.helper 2>/dev/null || true
launchctl unload "$TARGET_PLIST" 2>/dev/null || true

# 2. プロセスが残っていれば終了
if pgrep -f "$TARGET_BIN" >/dev/null 2>&1; then
    echo "残留プロセスを終了中..."
    pkill -TERM -f "$TARGET_BIN" 2>/dev/null || true
    sleep 0.5
fi

# 3. ファイルの削除（plist, バイナリ, ソケット）
echo "ファイルの削除..."
rm -f "$TARGET_PLIST"
rm -f "$TARGET_BIN"
rm -f "$SOCKET_PATH"
rm -f "$LOG_PATH"

echo "== アンインストール完了 =="
echo "以下が削除されました:"
echo "  - $TARGET_PLIST"
echo "  - $TARGET_BIN"
echo "  - $SOCKET_PATH"
echo "  - $LOG_PATH"
