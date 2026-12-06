#!/bin/bash
# StudioLamp をビルドして .app バンドルと CLI を組み立てる。
# 使い方: ./build.sh [debug|release]   （既定は release）
set -euo pipefail
cd "$(dirname "$0")"

CONFIG="${1:-release}"
if [[ "$CONFIG" != "debug" && "$CONFIG" != "release" ]]; then
    echo "usage: ./build.sh [debug|release]" >&2
    exit 2
fi

echo "== swift build -c $CONFIG =="
swift build -c "$CONFIG"

BIN=".build/$CONFIG"
APP="StudioLamp.app"

echo "== .app を組み立てる =="
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/StudioLamp" "$APP/Contents/MacOS/StudioLamp"
cp "$BIN/lampctl" "$APP/Contents/MacOS/lampctl"
cp Resources/Info.plist "$APP/Contents/Info.plist"

# 署名の設定（環境変数）:
#   STUDIOLAMP_SIGNING_IDENTITY  Apple Development 証明書の SHA-1 か名前（`security find-identity -v -p codesigning`）
#   STUDIOLAMP_TEAM_ID           その証明書の Team ID（10 文字。ウィジェットの App Group に使う）
# どちらも無ければ ad-hoc 署名で、ウィジェットなしの構成になる（ウィジェットは Team ID 付き署名が必須）。
SIGNING_IDENTITY="${STUDIOLAMP_SIGNING_IDENTITY:-}"
TEAM_ID="${STUDIOLAMP_TEAM_ID:-}"
if [[ -n "$SIGNING_IDENTITY" ]]; then
    if ! security find-identity -v -p codesigning | grep -q "$SIGNING_IDENTITY"; then
        echo "署名証明書が見つかりません: $SIGNING_IDENTITY" >&2
        exit 1
    fi
else
    SIGNING_IDENTITY="-"
    if [[ -n "$TEAM_ID" ]]; then
        echo "STUDIOLAMP_TEAM_ID を使うには STUDIOLAMP_SIGNING_IDENTITY も指定してください。" >&2
        exit 2
    fi
    echo "注意: 署名証明書の指定がないため ad-hoc 署名でビルドします（ウィジェットなし）。"
fi

ENT_DIR=".build/entitlements"
mkdir -p "$ENT_DIR"
WITH_WIDGET=0
if [[ -n "$TEAM_ID" && "${STUDIOLAMP_SKIP_WIDGET:-0}" != "1" ]]; then
    if [[ ! "$TEAM_ID" =~ ^[A-Z0-9]{10}$ ]]; then
        echo "STUDIOLAMP_TEAM_ID は英大文字と数字 10 文字です: $TEAM_ID" >&2
        exit 2
    fi
    WITH_WIDGET=1
    APP_GROUP="$TEAM_ID.local.studiolamp"
    sed "s/__TEAM_ID__/$TEAM_ID/" Resources/StudioLamp.entitlements > "$ENT_DIR/app.entitlements"
    sed "s/__TEAM_ID__/$TEAM_ID/" Widget/StudioLampWidget/StudioLampWidget.entitlements > "$ENT_DIR/widget.entitlements"
    /usr/libexec/PlistBuddy -c "Add :StudioLampAppGroup string $APP_GROUP" "$APP/Contents/Info.plist"
fi

# ウィジェット拡張（WidgetKit）。SwiftPM では .appex を作れないため、Widget/ の
# 小さな Xcode プロジェクトを xcodebuild で作り、PlugIns に入れる。
# 拡張だけ App Sandbox（entitlements）付きで、本体より先に同じ証明書で署名する。
# STUDIOLAMP_SKIP_WIDGET=1 でウィジェットなしの構成にできる。
if [[ "$WITH_WIDGET" == "1" ]]; then
    echo "== ウィジェット拡張をビルド =="
    WIDGET_OUT="$PWD/.build/widget"
    xcodebuild -project Widget/StudioLampWidget.xcodeproj -target StudioLampWidget \
        -configuration Release SYMROOT="$WIDGET_OUT" OBJROOT="$WIDGET_OUT/obj" \
        -quiet build
    mkdir -p "$APP/Contents/PlugIns"
    APPEX="$APP/Contents/PlugIns/StudioLampWidget.appex"
    cp -R "$WIDGET_OUT/Release/StudioLampWidget.appex" "$APP/Contents/PlugIns/"
    /usr/libexec/PlistBuddy -c "Add :StudioLampAppGroup string $APP_GROUP" "$APPEX/Contents/Info.plist"
    echo "== 署名 (${SIGNING_IDENTITY}, Team ${TEAM_ID}) =="
    codesign --force --sign "$SIGNING_IDENTITY" --timestamp=none \
        --entitlements "$ENT_DIR/widget.entitlements" "$APPEX" >/dev/null
    # 本体の entitlements は App Group だけ（サンドボックスなし）。
    codesign --force --sign "$SIGNING_IDENTITY" --timestamp=none \
        --entitlements "$ENT_DIR/app.entitlements" "$APP" >/dev/null
else
    echo "== 署名 (${SIGNING_IDENTITY}、ウィジェットなし) =="
    codesign --force --sign "$SIGNING_IDENTITY" --timestamp=none "$APP" >/dev/null
fi

mkdir -p bin
cp "$BIN/lampctl" bin/lampctl
cp "$BIN/smcscan" bin/smcscan
cp "$BIN/studiolamp-helper" bin/studiolamp-helper
codesign --force --sign "$SIGNING_IDENTITY" --timestamp=none bin/studiolamp-helper >/dev/null

echo ""
echo "できあがり:"
echo "  $PWD/$APP"
echo "  $PWD/bin/lampctl"
echo "  $PWD/bin/smcscan"
echo "  $PWD/bin/studiolamp-helper"
echo ""
echo "起動:  open \"$PWD/$APP\""
