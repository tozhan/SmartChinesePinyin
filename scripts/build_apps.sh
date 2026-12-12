#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST="$ROOT/dist"
BUILD_BIN="$ROOT/.build/release"

echo "==> [1/5] Building Release Swift binary (SmartPinyinIM) ..."
cd "$ROOT"
swift build -c release --disable-sandbox

echo "==> [2/5] Preparing dist/SmartPinyin.app bundle ..."
rm -rf "$DIST/SmartPinyin.app"
mkdir -p "$DIST/SmartPinyin.app/Contents/MacOS" \
         "$DIST/SmartPinyin.app/Contents/Resources"

cp "$BUILD_BIN/SmartPinyinIM" "$DIST/SmartPinyin.app/Contents/MacOS/SmartPinyinIM"
cp "$ROOT/Resources/IMKit-Info.plist" "$DIST/SmartPinyin.app/Contents/Info.plist"

# Bundle offline lexicon inside the app
if [[ -f "$ROOT/data/lexicon.sqlite" ]]; then
  cp "$ROOT/data/lexicon.sqlite" "$DIST/SmartPinyin.app/Contents/Resources/lexicon.sqlite"
else
  echo "WARNING: data/lexicon.sqlite not found. Run ./scripts/setup_env.sh first."
fi

echo "==> [3/5] Writing localized InfoPlist.strings (display name: SmartChinesePinyin) ..."
for LOC in Base en zh-Hans zh_CN; do
  LPROJ="$DIST/SmartPinyin.app/Contents/Resources/${LOC}.lproj"
  mkdir -p "$LPROJ"
  cat > "$LPROJ/InfoPlist.strings" <<'STRINGS'
"CFBundleName" = "SmartChinesePinyin";
"CFBundleDisplayName" = "SmartChinesePinyin";
"com.smartpinyin.inputmethod.SmartPinyin.hans" = "SmartChinesePinyin";
STRINGS
done

echo "==> [4/5] Generating macOS HiDPI menu-bar icons (TIFF + PDF) & App icon (ICNS) ..."
swift "$ROOT/scripts/generate_icons.swift" "$DIST/SmartPinyin.app/Contents/Resources"

echo "==> [5/5] Signing macOS bundle (preferring stable Apple Development cert so Accessibility trust persists) ..."
# IMPORTANT: do NOT use --options runtime (hardened runtime) for local IMKit installs.
# Hardened + Apple Development (un-notarized) makes Gatekeeper reject the bundle (spctl),
# and sandboxed hosts (Youdao Dict / ProDrafts) then fail to bind the IMK server and snap
# the input source back to another Chinese IME (commonly Sogou).
SIGN_ID="${SMART_PINYIN_SIGN_ID:-}"
if [[ -z "$SIGN_ID" ]]; then
  SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development:/{print $2; exit}')"
fi
if [[ -n "$SIGN_ID" ]]; then
  echo "    Using signing identity (no hardened runtime): $SIGN_ID"
  codesign --force --deep --sign "$SIGN_ID" "$DIST/SmartPinyin.app"
else
  echo "    No Apple Development certificate found; falling back to ad-hoc signature."
  codesign --force --deep --sign - "$DIST/SmartPinyin.app"
fi

echo "✅ Built successfully:"
echo "   - $DIST/SmartPinyin.app (macOS IMKit system input method: SmartChinesePinyin)"
