#!/bin/bash
# モックLED相手に lampctl の event → status → clear が一通り通ることを確認する。
# 実機のLEDには触らない（headless 起動 + mock バックエンド）。
set -euo pipefail
cd "$(dirname "$0")/.."

SWIFT_CONFIG="${1:-debug}"
BIN=".build/$SWIFT_CONFIG"

echo "== build ($SWIFT_CONFIG) =="
swift build -c "$SWIFT_CONFIG" >/dev/null

export STUDIOLAMP_SOCKET="${TMPDIR:-/tmp}/studiolamp-smoke-$$.sock"
export STUDIOLAMP_LED_BACKEND=mock
rm -f "$STUDIOLAMP_SOCKET"

echo "== headless 起動 =="
"$BIN/StudioLamp" --headless &
APP_PID=$!
cleanup() {
    kill "$APP_PID" 2>/dev/null || true
    wait "$APP_PID" 2>/dev/null || true
    rm -f "$STUDIOLAMP_SOCKET"
}
trap cleanup EXIT

for _ in $(seq 1 50); do
    [ -S "$STUDIOLAMP_SOCKET" ] && break
    sleep 0.1
done
if [ ! -S "$STUDIOLAMP_SOCKET" ]; then
    echo "FAIL: ソケットができません: $STUDIOLAMP_SOCKET" >&2
    exit 1
fi

fail() {
    echo "FAIL: $1" >&2
    echo "--- 直近の status ---" >&2
    "$BIN/lampctl" status >&2 || true
    exit 1
}

echo "== 1. 初期状態 =="
"$BIN/lampctl" status
"$BIN/lampctl" status --json | grep -q '"display":"base"' || fail "初期状態が base ではない"

echo "== 2. waiting_permission を送る =="
"$BIN/lampctl" event waiting_permission --source smoke --session smoke-a --ttl 60
"$BIN/lampctl" status | grep -q "許可待ち" || fail "許可待ちにならない"
"$BIN/lampctl" status --json | grep -q '"display":"waiting_permission"' || fail "JSON の display が違う"

echo "== 3. 同一状態の複数セッション（件数だけ増える） =="
"$BIN/lampctl" event waiting_permission --source smoke --session smoke-b --ttl 60
"$BIN/lampctl" status | grep -q "セッション2件" || fail "件数が 2 にならない"

echo "== 4. 下位の waiting_input を足しても表示は許可待ちのまま =="
"$BIN/lampctl" event waiting_input --source smoke --session smoke-c --ttl 60
"$BIN/lampctl" status --json | grep -q '"display":"waiting_permission"' || fail "優先度解決が壊れている"

echo "== 5. clear で下位へ落ちる =="
"$BIN/lampctl" clear --session smoke-a
"$BIN/lampctl" clear --session smoke-b
"$BIN/lampctl" status --json | grep -q '"display":"waiting_input"' || fail "waiting_input に落ちない"

echo "== 6. 残りも clear すると基本状態へ戻る =="
"$BIN/lampctl" clear --session smoke-c
"$BIN/lampctl" status --json | grep -q '"display":"base"' || fail "基本状態に戻らない"

echo "== 7. finished は一時表示（30秒で基本へ） =="
"$BIN/lampctl" event finished --source smoke --session smoke-d
"$BIN/lampctl" status --json | grep -q '"display":"finished"' || fail "finished にならない"

echo "== 8. 存在しないセッションの clear は無害 =="
"$BIN/lampctl" clear --session does-not-exist

echo ""
echo "PASS: lampctl の event → status → clear が一通り通りました"
