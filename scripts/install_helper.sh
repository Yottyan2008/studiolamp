#!/bin/bash
# StudioLamp 特権ヘルパーのインストールスクリプト
#
# 【注意】管理者権限が必要です。sudo で実行してください。
# 使い方: sudo ./scripts/install_helper.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

HELPER_BIN_NAME="local.yottyan.studiolamp.helper"
PLIST_NAME="local.yottyan.studiolamp.helper.plist"
TARGET_DIR="/Library/PrivilegedHelperTools"
TARGET_BIN="$TARGET_DIR/$HELPER_BIN_NAME"
TARGET_PLIST="/Library/LaunchDaemons/$PLIST_NAME"
SOCKET_PATH="/var/run/studiolamp-helper.sock"

# 1. 権限確認
if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    echo "エラー: このスクリプトは root 権限が必要です。" >&2
    echo "実行方法: sudo $0" >&2
    exit 1
fi

echo "== StudioLamp 特権ヘルパーのインストール開始 =="

# 2. ビルド済みバイナリの探索
SOURCE_BIN=""
if [[ -f "$ROOT_DIR/bin/studiolamp-helper" ]]; then
    SOURCE_BIN="$ROOT_DIR/bin/studiolamp-helper"
elif [[ -f "$ROOT_DIR/.build/release/studiolamp-helper" ]]; then
    SOURCE_BIN="$ROOT_DIR/.build/release/studiolamp-helper"
elif [[ -f "$ROOT_DIR/.build/debug/studiolamp-helper" ]]; then
    SOURCE_BIN="$ROOT_DIR/.build/debug/studiolamp-helper"
fi

if [[ -z "$SOURCE_BIN" ]]; then
    echo "エラー: ヘルパーバイナリが見つかりません。先に ./build.sh を実行してください。" >&2
    exit 1
fi
echo "使用バイナリ: $SOURCE_BIN"

# 3. 既存の launchd サービス停止（冪等性）
echo "既存サービスの停止確認..."
launchctl bootout system/local.yottyan.studiolamp.helper 2>/dev/null || true
launchctl unload "$TARGET_PLIST" 2>/dev/null || true

# 4. ディレクトリ作成・バイナリ配置
mkdir -p "$TARGET_DIR"
cp "$SOURCE_BIN" "$TARGET_BIN"
chown root:wheel "$TARGET_BIN"
chmod 0755 "$TARGET_BIN"
echo "バイナリ配置完了: $TARGET_BIN"

# 5. グループ名の特定（sudo 実行者のプライマリグループ、取得できなければ staff）
CALLER_GROUP="staff"
if [[ -n "${SUDO_USER:-}" ]]; then
    DETECTED_GROUP=$(id -gn "$SUDO_USER" 2>/dev/null || true)
    if [[ -n "$DETECTED_GROUP" ]]; then
        CALLER_GROUP="$DETECTED_GROUP"
    fi
fi
echo "ソケットアクセス許可グループ: $CALLER_GROUP"

# 6. plist 配置
SOURCE_PLIST="$ROOT_DIR/Resources/$PLIST_NAME"
if [[ ! -f "$SOURCE_PLIST" ]]; then
    echo "エラー: $SOURCE_PLIST が見つかりません。" >&2
    exit 1
fi

# グループ名を動的に置換して配置
sed "s|<string>staff</string>|<string>$CALLER_GROUP</string>|g" "$SOURCE_PLIST" > "$TARGET_PLIST"
chown root:wheel "$TARGET_PLIST"
chmod 0644 "$TARGET_PLIST"
echo "plist 配置完了: $TARGET_PLIST"

# 7. 古いソケットの削除
rm -f "$SOCKET_PATH"

# 8. launchd への登録と起動
echo "launchd へ登録・起動..."
if launchctl bootstrap system "$TARGET_PLIST" 2>/dev/null; then
    echo "launchctl bootstrap 成功"
else
    echo "launchctl bootstrap 失敗のため launchctl load を試行..."
    launchctl load -w "$TARGET_PLIST"
fi

# 9. 起動・ソケット確認（最大5秒待機）
echo "ソケット生成を待機中..."
SUCCESS=false
for _ in $(seq 1 50); do
    if [[ -S "$SOCKET_PATH" ]]; then
        SUCCESS=true
        break
    fi
    sleep 0.1
done

if [[ "$SUCCESS" == "true" ]]; then
    echo "== インストール完了 =="
    echo "ヘルパーソケットが正常に稼働しています: $SOCKET_PATH"
    ls -l "$SOCKET_PATH"
else
    echo "警告: ソケットがまだ見つかりません。ログを確認してください:"
    echo "  tail -n 20 /var/log/studiolamp-helper.log"
    exit 1
fi
