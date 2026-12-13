#!/bin/bash
# Developer ID で署名・公証した配布用 Ourin.app の zip を作る。
#
# 使い方:
#   scripts/release.sh
#
# バージョンは Ourin/Resources/Info.plist の CFBundleShortVersionString /
# CFBundleVersion が正（MARKETING_VERSION は使われていない）。
#
# 環境変数:
#   OURIN_ROOT       ビルド対象のチェックアウト（既定: このスクリプトのリポジトリ）
#   OUT_DIR          出力先（既定: $OURIN_ROOT/build/release）
#   RELEASE_DERIVED_DATA_PATH  archive用キャッシュ（既定: $OUT_DIR/DerivedData）
#   SIGN_IDENTITY    署名 ID（既定: Developer ID Application: EITO HANAWA (ST983BCMDG)）
#   TEAM_ID          チーム ID（既定: ST983BCMDG）
#   NOTARY_PROFILE   notarytool の keychain profile（既定: ourin-notary）
#   SKIP_NOTARIZE=1  公証と staple を省略する（署名確認だけしたいとき）
#   SKIP_INSTALLER=1 Ourin Installer.app（scripts/build-installer.sh）を作らない
#
# プロジェクトの DEVELOPMENT_TEAM は開発用のまま変えず、配布時だけここで署名し直す。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
OURIN_ROOT="${OURIN_ROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}"
OUT_DIR="${OUT_DIR:-$OURIN_ROOT/build/release}"
SIGN_IDENTITY="${SIGN_IDENTITY:-Developer ID Application: EITO HANAWA (ST983BCMDG)}"
TEAM_ID="${TEAM_ID:-ST983BCMDG}"
NOTARY_PROFILE="${NOTARY_PROFILE:-ourin-notary}"

log() { printf '\n==> %s\n' "$*"; }

if ! security find-identity -v -p codesigning | grep -qF "\"$SIGN_IDENTITY\""; then
    echo "署名 ID が見つかりません: $SIGN_IDENTITY" >&2
    exit 1
fi

if [ -n "$(git -C "$OURIN_ROOT" status --porcelain --untracked-files=no)" ]; then
    echo "警告: $OURIN_ROOT に未コミットの変更があります" >&2
fi

ARCHIVE="$OUT_DIR/Ourin.xcarchive"
APP="$OUT_DIR/Ourin.app"
rm -rf "$ARCHIVE" "$APP"
mkdir -p "$OUT_DIR"

log "archive (Release, universal)"
xcodebuild -project "$OURIN_ROOT/Ourin.xcodeproj" -scheme Ourin -configuration Release \
    -destination 'generic/platform=macOS' -archivePath "$ARCHIVE" \
    -derivedDataPath "${RELEASE_DERIVED_DATA_PATH:-$OUT_DIR/DerivedData}" \
    OURIN_BUILD_DLL_EMULATOR=YES CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=NO \
    archive > "$OUT_DIR/archive.log" 2>&1 || { tail -40 "$OUT_DIR/archive.log"; exit 1; }
ditto "$ARCHIVE/Products/Applications/Ourin.app" "$APP"

sign() {
    codesign --force --timestamp --options runtime --sign "$SIGN_IDENTITY" "$@"
}

log "Developer ID で内側から署名"
# 同梱ヘルパー・dylib（メイン実行ファイルと XPC 以外の Mach-O）
while IFS= read -r -d '' f; do
    case "$f" in
        "$APP/Contents/MacOS/Ourin"|"$APP"/Contents/XPCServices/*) continue ;;
    esac
    if file -b "$f" | grep -q 'Mach-O'; then
        echo "  ${f#"$APP/"}"
        if [[ "$f" == "$APP/Contents/Helpers/ourin-dll-emulator" ]]; then
            sign --entitlements "$OURIN_ROOT/engines/windows-dll/portable/emulator.entitlements" "$f"
        else
            sign "$f"
        fi
    fi
done < <(find "$APP/Contents" -type f -print0)

for xpc in "$APP"/Contents/XPCServices/*.xpc; do
    [ -e "$xpc" ] || continue
    echo "  ${xpc#"$APP/"}"
    sign --entitlements "$OURIN_ROOT/OurinShioriXPCService/OurinShioriXPCService.entitlements" "$xpc"
done

sign --entitlements "$OURIN_ROOT/Ourin/Ourin.entitlements" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

SHORT_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
ZIP="$OUT_DIR/Ourin-$SHORT_VERSION.zip"
rm -f "$ZIP"

if [ "${SKIP_NOTARIZE:-0}" = "1" ]; then
    ditto -c -k --keepParent "$APP" "$ZIP"
    log "公証を省略しました: $ZIP"
    exit 0
fi

# shellcheck source=notarize.sh
. "$SCRIPT_DIR/notarize.sh"
notarize_and_staple "$APP" "$OUT_DIR" "$NOTARY_PROFILE" "$TEAM_ID"

ditto -c -k --keepParent "$APP" "$ZIP"
(cd "$OUT_DIR" && shasum -a 256 "$(basename "$ZIP")" | tee "$(basename "$ZIP").sha256")
log "完了: $ZIP"

if [ "${SKIP_INSTALLER:-0}" != "1" ]; then
    SIGN_IDENTITY="$SIGN_IDENTITY" NOTARY_PROFILE="$NOTARY_PROFILE" TEAM_ID="$TEAM_ID" \
        "$SCRIPT_DIR/build-installer.sh" "$APP" "$OUT_DIR"
fi
