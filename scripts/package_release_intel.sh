#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RELEASE_DIR="$ROOT/release"
STAGE_DIR="$RELEASE_DIR/.staging-x86_64"
APP_NAME="SmartPinyin.app"
PRODUCT_NAME="SmartChinesePinyin"
ARCH="x86_64"

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT/Resources/IMKit-Info.plist")"
BUILD_NUM="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$ROOT/Resources/IMKit-Info.plist")"

APP_BUNDLE="$STAGE_DIR/app/$APP_NAME"
COMP_PKG="$STAGE_DIR/${PRODUCT_NAME}-component-${ARCH}.pkg"
FINAL_PKG="$RELEASE_DIR/${PRODUCT_NAME}-${VERSION}-${ARCH}.pkg"
FINAL_DMG="$RELEASE_DIR/${PRODUCT_NAME}-${VERSION}-${ARCH}.dmg"
CHECKSUM_FILE="$RELEASE_DIR/${PRODUCT_NAME}-${VERSION}-${ARCH}.sha256.txt"

PY_X64_BASE="$ROOT/vendor/intel_runtime/py/cpython-3.13.2-macos-x86_64-none"
SITE_X64="$ROOT/vendor/intel_runtime/site-packages-x64"
LLAMA_X64_DIR="$ROOT/vendor/intel_runtime/llama_x64/llama-b12845"
GGUF_MODEL="$ROOT/models/Qwen2.5-0.5B-GGUF/qwen2.5-0.5b-instruct-q4_k_m.gguf"
GGUF_CACHE="$ROOT/data/token_pinyin_cache_0c56514073f9.json"

echo "========================================================================"
echo "  Packaging ${PRODUCT_NAME} v${VERSION} (build ${BUILD_NUM}, Intel ${ARCH})"
echo "  100% Offline Self-Contained llama.cpp + GGUF MacBook Release"
echo "========================================================================"

# ------------------------------------------------------------------------------
# 1. Verify prerequisites, compile x86_64 C bridge & cross-compile Swift x86_64
# ------------------------------------------------------------------------------
[[ -x "$PY_X64_BASE/bin/python3.13" ]] || { echo "ERROR: x86_64 CPython missing at $PY_X64_BASE" >&2; exit 1; }
[[ -d "$SITE_X64/numpy" ]] || { echo "ERROR: x86_64 site-packages missing at $SITE_X64" >&2; exit 1; }
[[ -f "$LLAMA_X64_DIR/libllama.1.1.0.dylib" ]] || { echo "ERROR: llama.cpp x64 dylibs missing at $LLAMA_X64_DIR" >&2; exit 1; }
[[ -f "$GGUF_MODEL" ]] || { echo "ERROR: GGUF model missing at $GGUF_MODEL" >&2; exit 1; }
[[ -f "$ROOT/data/lexicon.sqlite" ]] || { echo "ERROR: data/lexicon.sqlite missing!" >&2; exit 1; }

echo "==> [1/8] Compiling x86_64 llama.cpp C bridge & Swift Release binary (SmartPinyinIM) ..."
cd "$ROOT"

clang -arch x86_64 -mmacosx-version-min=14.0 -O2 -shared -fPIC \
  -Wno-deprecated-declarations \
  -I "$ROOT/vendor/intel_runtime/include" \
  -L "$LLAMA_X64_DIR" \
  -Wl,-install_name,@rpath/libsmartpinyin_llama.dylib \
  -Wl,-rpath,@loader_path \
  "$ROOT/llm_engine/llama_bridge.c" \
  -lllama \
  -o "$LLAMA_X64_DIR/libsmartpinyin_llama.dylib"

swift build -c release --arch x86_64 --disable-sandbox
BIN_DIR="$(swift build -c release --arch x86_64 --disable-sandbox --show-bin-path)"
BUILD_BIN="$BIN_DIR/SmartPinyinIM"
[[ -x "$BUILD_BIN" ]] || { echo "ERROR: x86_64 Release binary missing at $BUILD_BIN" >&2; exit 1; }
lipo -info "$BUILD_BIN"

# ------------------------------------------------------------------------------
# 2. Assemble self-contained Intel SmartPinyin.app bundle
# ------------------------------------------------------------------------------
echo "==> [2/8] Assembling self-contained Intel (x86_64) SmartPinyin.app ..."
rm -rf "$STAGE_DIR" "$FINAL_PKG" "$FINAL_DMG" "$CHECKSUM_FILE"
mkdir -p "$RELEASE_DIR" \
         "$APP_BUNDLE/Contents/MacOS" \
         "$APP_BUNDLE/Contents/Resources/llm_engine" \
         "$APP_BUNDLE/Contents/Resources/llama" \
         "$APP_BUNDLE/Contents/Resources/data" \
         "$APP_BUNDLE/Contents/Resources/models/Qwen2.5-0.5B-GGUF" \
         "$APP_BUNDLE/Contents/Resources/python/bin" \
         "$APP_BUNDLE/Contents/Resources/python/lib"

cp "$BUILD_BIN" "$APP_BUNDLE/Contents/MacOS/SmartPinyinIM"
cp "$ROOT/Resources/IMKit-Info.plist" "$APP_BUNDLE/Contents/Info.plist"
cp "$ROOT/data/lexicon.sqlite" "$APP_BUNDLE/Contents/Resources/lexicon.sqlite"

for LOC in Base en zh-Hans zh_CN; do
  LPROJ="$APP_BUNDLE/Contents/Resources/${LOC}.lproj"
  mkdir -p "$LPROJ"
  cat > "$LPROJ/InfoPlist.strings" <<'STRINGS'
"CFBundleName" = "SmartChinesePinyin";
"CFBundleDisplayName" = "SmartChinesePinyin";
"com.smartpinyin.inputmethod.SmartPinyin.hans" = "SmartChinesePinyin";
STRINGS
done

echo "==> [3/8] Generating macOS HiDPI menu-bar & App icons ..."
swift "$ROOT/scripts/generate_icons.swift" "$APP_BUNDLE/Contents/Resources"

echo "==> [4/8] Bundling llama.cpp engine, Qwen2.5-0.5B GGUF weights & relocatable x86_64 Python ..."
# 4a. LLM engine Python modules
cp "$ROOT/llm_engine/server.py" \
   "$ROOT/llm_engine/predictor.py" \
   "$ROOT/llm_engine/pinyin_index.py" \
   "$ROOT/llm_engine/llama_backend.py" \
   "$APP_BUNDLE/Contents/Resources/llm_engine/"

# 4b. Core llama.cpp x86_64 shared libraries + bridge (only the 7 required dylibs, ~7.3 MB!)
LLAMA_DEST="$APP_BUNDLE/Contents/Resources/llama"
cp -a \
  "$LLAMA_X64_DIR/libsmartpinyin_llama.dylib" \
  "$LLAMA_X64_DIR/libllama.1.1.0.dylib" \
  "$LLAMA_X64_DIR/libllama.1.dylib" \
  "$LLAMA_X64_DIR/libllama.dylib" \
  "$LLAMA_X64_DIR/libggml.1.1.1.dylib" \
  "$LLAMA_X64_DIR/libggml.1.dylib" \
  "$LLAMA_X64_DIR/libggml.dylib" \
  "$LLAMA_X64_DIR/libggml-base.1.1.1.dylib" \
  "$LLAMA_X64_DIR/libggml-base.1.dylib" \
  "$LLAMA_X64_DIR/libggml-base.dylib" \
  "$LLAMA_X64_DIR/libggml-cpu.1.1.1.dylib" \
  "$LLAMA_X64_DIR/libggml-cpu.1.dylib" \
  "$LLAMA_X64_DIR/libggml-cpu.dylib" \
  "$LLAMA_X64_DIR/libggml-blas.1.1.1.dylib" \
  "$LLAMA_X64_DIR/libggml-blas.1.dylib" \
  "$LLAMA_X64_DIR/libggml-blas.dylib" \
  "$LLAMA_X64_DIR/libggml-rpc.1.1.1.dylib" \
  "$LLAMA_X64_DIR/libggml-rpc.1.dylib" \
  "$LLAMA_X64_DIR/libggml-rpc.dylib" \
  "$LLAMA_DEST/"

# 4c. Precomputed bilingual token-to-pinyin cache for GGUF vocab
if [[ -f "$GGUF_CACHE" ]]; then
  cp "$GGUF_CACHE" "$APP_BUNDLE/Contents/Resources/data/"
fi

# 4d. Offline Qwen2.5-0.5B-Instruct Q4_K_M GGUF weights
cp "$GGUF_MODEL" "$APP_BUNDLE/Contents/Resources/models/Qwen2.5-0.5B-GGUF/"

# 4e. Relocatable standalone x86_64 CPython 3.13.2 runtime (ONLY numpy + pypinyin!)
PY_DEST="$APP_BUNDLE/Contents/Resources/python"
cp "$PY_X64_BASE/bin/python3.13" "$PY_DEST/bin/python3.13"
ln -s python3.13 "$PY_DEST/bin/python3"
ln -s python3.13 "$PY_DEST/bin/python"
cp "$PY_X64_BASE/lib/libpython3.13.dylib" "$PY_DEST/lib/libpython3.13.dylib"
chmod 755 "$PY_DEST/bin/python3.13" "$PY_DEST/lib/libpython3.13.dylib"

install_name_tool -id "@rpath/libpython3.13.dylib" "$PY_DEST/lib/libpython3.13.dylib"

rsync -a \
  --exclude='test' \
  --exclude='tests' \
  --exclude='idlelib' \
  --exclude='tkinter' \
  --exclude='turtledemo' \
  --exclude='ensurepip' \
  --exclude='lib2to3' \
  --exclude='config-*' \
  --exclude='site-packages' \
  --exclude='__pycache__' \
  --exclude='*.pyc' \
  --exclude='*.pyo' \
  "$PY_X64_BASE/lib/python3.13/" \
  "$PY_DEST/lib/python3.13/"

mkdir -p "$PY_DEST/lib/python3.13/site-packages"
rsync -a \
  --exclude='__pycache__' \
  --exclude='*.pyc' \
  --exclude='*.pyo' \
  --exclude='*.pyi' \
  --exclude='*.a' \
  --exclude='tests' \
  --exclude='.DS_Store' \
  "$SITE_X64/" \
  "$PY_DEST/lib/python3.13/site-packages/"

chmod -R u+w "$APP_BUNDLE"
xattr -cr "$APP_BUNDLE" 2>/dev/null || true

APP_SIZE_RAW="$(du -sh "$APP_BUNDLE" | awk '{print $1}')"
echo "    Assembled self-contained Intel $APP_NAME size: $APP_SIZE_RAW"

# ------------------------------------------------------------------------------
# 5. Bottom-up code signing & strict verification
# ------------------------------------------------------------------------------
echo "==> [5/8] Signing all embedded x86_64 binaries, llama.cpp dylibs, Python runtime & SmartPinyin.app ..."
APP_SIGN_ID="${SMART_PINYIN_APP_SIGN_ID:-}"
SIGN_IS_DEVID=0
if [[ -z "$APP_SIGN_ID" ]]; then
  APP_SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application:/{print $2; exit}')"
  if [[ -n "$APP_SIGN_ID" ]]; then
    SIGN_IS_DEVID=1
  else
    APP_SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development:/{print $2; exit}')"
  fi
fi

SIGN_FLAGS=(--force --options runtime)
if [[ "$SIGN_IS_DEVID" == "1" ]]; then
  SIGN_FLAGS+=(--timestamp)
else
  SIGN_FLAGS+=(--timestamp=none)
fi

if [[ -n "$APP_SIGN_ID" ]]; then
  echo "    App Signing Identity: $APP_SIGN_ID"
else
  APP_SIGN_ID="-"
  SIGN_FLAGS=(--force)
  echo "    No Apple certificate found; using ad-hoc signing."
fi

# 5a. Sign every real .so and .dylib (skip symlinks) bottom-up across llama/ and python/
find "$LLAMA_DEST" "$PY_DEST" -type f \( -name '*.so' -o -name '*.dylib' \) -print0 \
  | xargs -0 -P 8 -I {} codesign "${SIGN_FLAGS[@]}" --sign "$APP_SIGN_ID" "{}"

# 5b. Sign embedded x86_64 python3.13 with Hardened Runtime entitlements
if [[ "$APP_SIGN_ID" != "-" ]]; then
  codesign "${SIGN_FLAGS[@]}" \
    --entitlements "$ROOT/Resources/python-entitlements.plist" \
    --sign "$APP_SIGN_ID" \
    "$PY_DEST/bin/python3.13"
else
  codesign --force --sign - "$PY_DEST/bin/python3.13"
fi

# 5c. Sign main x86_64 IMKit executable and outer SmartPinyin.app bundle
codesign "${SIGN_FLAGS[@]}" --sign "$APP_SIGN_ID" "$APP_BUNDLE/Contents/MacOS/SmartPinyinIM"
codesign "${SIGN_FLAGS[@]}" --sign "$APP_SIGN_ID" "$APP_BUNDLE"

echo "    Verifying strict deep signature ..."
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"

# ------------------------------------------------------------------------------
# 6. Isolated self-contained Intel (x86_64 via Rosetta 2) smoke test from /tmp!
# ------------------------------------------------------------------------------
echo "==> [6/8] Running isolated self-contained x86_64 llama.cpp smoke test from /tmp (via Rosetta 2) ..."
(
  cd /tmp
  arch -x86_64 env -i \
    HOME="$HOME" \
    PATH="/usr/bin:/bin" \
    HF_HUB_OFFLINE=1 \
    TRANSFORMERS_OFFLINE=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONNOUSERSITE=1 \
    PYTHONHOME="$PY_DEST" \
    "$PY_DEST/bin/python3" - "$APP_BUNDLE/Contents/Resources" <<'PY'
import platform, sys
from pathlib import Path

assert platform.machine() == "x86_64", f"Expected x86_64, got {platform.machine()}"
res_dir = Path(sys.argv[1])
sys.path.insert(0, str(res_dir / "llm_engine"))
from predictor import MLXPinyinPredictor

pred = MLXPinyinPredictor(
    str(res_dir / "models" / "Qwen2.5-0.5B-GGUF" / "qwen2.5-0.5b-instruct-q4_k_m.gguf"),
    res_dir / "data",
)
assert pred.backend_name == "llama.cpp"
r_next = pred.predict_next("smoke_x64", "今天下午我们一起开一个产品评审", max_results=5)
assert r_next["ok"] and len(r_next["predictions"]) >= 3, f"Bad predict_next: {r_next}"
print("    [x86_64 smoke] predict_next OK:", [p["text"] for p in r_next["predictions"][:4]], f"({r_next['latency_ms']}ms)")

r_py = pred.predict_pinyin(
    task_id="smoke_x64",
    context="今天下午我们一起开一个产品评审",
    scheme="xiaohe",
    raw_input="h",
    segmentations=[["h"]],
    is_complete_flags=[[False]],
    base_candidates=[
        {"text": "和", "pinyin": "he", "score": 11.70, "consumed_syllables": 1},
        {"text": "会", "pinyin": "hui", "score": 11.50, "consumed_syllables": 1},
    ],
    max_results=5,
)
assert r_py["ok"] and r_py["candidates"][0]["text"] == "会", f"Bad predict_pinyin: {r_py}"
print("    [x86_64 smoke] predict_pinyin OK:", [c["text"] for c in r_py["candidates"][:4]], f"({r_py['latency_ms']}ms)")
PY
)
codesign --verify --deep --strict "$APP_BUNDLE"
echo "    ✅ Isolated x86_64 smoke test + post-run codesign integrity PASSED!"

# ------------------------------------------------------------------------------
# 7. Build formal macOS Intel Installer (.pkg) -> /Library/Input Methods/
# ------------------------------------------------------------------------------
echo "==> [7/8] Building formal macOS Intel Installer (.pkg) -> /Library/Input Methods/ ..."
PKG_ROOT="$STAGE_DIR/pkgroot"
PKG_SCRIPTS="$STAGE_DIR/scripts"
PKG_RES="$STAGE_DIR/resources"
mkdir -p "$PKG_ROOT" "$PKG_SCRIPTS" "$PKG_RES"

ditto "$APP_BUNDLE" "$PKG_ROOT/$APP_NAME"

cat > "$STAGE_DIR/component.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<array>
    <dict>
        <key>BundleHasStrictIdentifier</key>
        <true/>
        <key>BundleIsRelocatable</key>
        <false/>
        <key>BundleIsVersionChecked</key>
        <true/>
        <key>BundleOverwriteAction</key>
        <string>upgrade</string>
        <key>RootRelativeBundlePath</key>
        <string>SmartPinyin.app</string>
    </dict>
</array>
</plist>
PLIST

cat > "$PKG_SCRIPTS/preinstall" <<'PREINSTALL'
#!/bin/bash
set -u

CONSOLE_USER="$(stat -f "%Su" /dev/console 2>/dev/null || true)"
if [[ -n "$CONSOLE_USER" && "$CONSOLE_USER" != "root" && "$CONSOLE_USER" != "loginwindow" ]]; then
  CONSOLE_UID="$(id -u "$CONSOLE_USER" 2>/dev/null || true)"
  CONSOLE_HOME="$(dscl . -read "/Users/$CONSOLE_USER" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"
  if [[ -n "$CONSOLE_UID" ]]; then
    launchctl bootout "gui/${CONSOLE_UID}/com.smartpinyin.llmd" 2>/dev/null || true
  fi
  if [[ -n "$CONSOLE_HOME" && -d "$CONSOLE_HOME/Library/Input Methods/SmartPinyin.app" ]]; then
    rm -rf "$CONSOLE_HOME/Library/Input Methods/SmartPinyin.app"
  fi
fi

killall -9 SmartPinyinIM 2>/dev/null || true
rm -rf "/Library/Input Methods/SmartPinyin.app"
exit 0
PREINSTALL

cat > "$PKG_SCRIPTS/postinstall" <<'POSTINSTALL'
#!/bin/bash
set -u

DEST_APP="/Library/Input Methods/SmartPinyin.app"
PY_BIN="$DEST_APP/Contents/Resources/python/bin/python3"
PY_HOME="$DEST_APP/Contents/Resources/python"
SERVER_PY="$DEST_APP/Contents/Resources/llm_engine/server.py"
MODEL_FILE="$DEST_APP/Contents/Resources/models/Qwen2.5-0.5B-GGUF/qwen2.5-0.5b-instruct-q4_k_m.gguf"
DATA_DIR="$DEST_APP/Contents/Resources/data"

chown -R root:wheel "$DEST_APP" 2>/dev/null || true
chmod -R a+rX "$DEST_APP" 2>/dev/null || true

CONSOLE_USER="$(stat -f "%Su" /dev/console 2>/dev/null || true)"
if [[ -z "$CONSOLE_USER" || "$CONSOLE_USER" == "root" || "$CONSOLE_USER" == "loginwindow" ]]; then
  exit 0
fi

CONSOLE_UID="$(id -u "$CONSOLE_USER" 2>/dev/null || true)"
CONSOLE_HOME="$(dscl . -read "/Users/$CONSOLE_USER" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"
[[ -n "$CONSOLE_UID" && -n "$CONSOLE_HOME" ]] || exit 0

APP_SUPPORT="$CONSOLE_HOME/Library/Application Support/SmartPinyin"
LAUNCH_AGENTS="$CONSOLE_HOME/Library/LaunchAgents"
PLIST="$LAUNCH_AGENTS/com.smartpinyin.llmd.plist"

mkdir -p "$APP_SUPPORT" "$LAUNCH_AGENTS"
if [[ -f "$DEST_APP/Contents/Resources/lexicon.sqlite" ]]; then
  cp "$DEST_APP/Contents/Resources/lexicon.sqlite" "$APP_SUPPORT/lexicon.sqlite"
fi

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.smartpinyin.llmd</string>
    <key>ProgramArguments</key>
    <array>
        <string>${PY_BIN}</string>
        <string>${SERVER_PY}</string>
        <string>--model</string>
        <string>${MODEL_FILE}</string>
        <string>--cache-dir</string>
        <string>${DATA_DIR}</string>
        <string>--socket</string>
        <string>/tmp/smart_pinyin_llm.sock</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardOutPath</key>
    <string>/tmp/smart_pinyin_llm.log</string>
    <key>StandardErrorPath</key>
    <string>/tmp/smart_pinyin_llm.log</string>
    <key>EnvironmentVariables</key>
    <dict>
        <key>HF_HUB_OFFLINE</key>
        <string>1</string>
        <key>TRANSFORMERS_OFFLINE</key>
        <string>1</string>
        <key>PYTHONDONTWRITEBYTECODE</key>
        <string>1</string>
        <key>PYTHONNOUSERSITE</key>
        <string>1</string>
        <key>PYTHONHOME</key>
        <string>${PY_HOME}</string>
    </dict>
</dict>
</plist>
EOF

chown -R "$CONSOLE_USER:staff" "$APP_SUPPORT" "$PLIST" 2>/dev/null || true
chmod 644 "$PLIST" 2>/dev/null || true

# Refresh LaunchServices, flush stale per-container IntlDataCache.le files (which otherwise keep pointing
# to deleted ~/Library/Input Methods/SmartPinyin.app and render a blank row in System Settings!),
# and restart macOS input-method agents cleanly.
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DEST_APP" 2>/dev/null || true

USER_CACHE_DIR="$(launchctl asuser "$CONSOLE_UID" sudo -u "$CONSOLE_USER" getconf DARWIN_USER_CACHE_DIR 2>/dev/null || true)"
if [[ -n "$USER_CACHE_DIR" && -d "$USER_CACHE_DIR" ]]; then
  find "$USER_CACHE_DIR" -maxdepth 2 -name 'com.apple.IntlDataCache.le*' -delete 2>/dev/null || true
fi

killall -9 SmartPinyinIM 2>/dev/null || true
killall KeyboardSettings 2>/dev/null || true
killall TextInputSwitcher 2>/dev/null || true
killall imklaunchagent 2>/dev/null || true
killall TextInputMenuAgent 2>/dev/null || true
sleep 1

# Register input source with macOS TIS using bundled x86_64 Python + ctypes (ZERO Xcode CLT dependency!)
launchctl asuser "$CONSOLE_UID" sudo -u "$CONSOLE_USER" \
  env PYTHONDONTWRITEBYTECODE=1 PYTHONNOUSERSITE=1 PYTHONHOME="$PY_HOME" \
  "$PY_BIN" -c '
import ctypes
cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
carbon = ctypes.CDLL("/System/Library/Frameworks/Carbon.framework/Carbon")
cf.CFURLCreateFromFileSystemRepresentation.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_long, ctypes.c_bool]
cf.CFURLCreateFromFileSystemRepresentation.restype = ctypes.c_void_p
cf.CFRelease.argtypes = [ctypes.c_void_p]
carbon.TISRegisterInputSource.argtypes = [ctypes.c_void_p]
carbon.TISRegisterInputSource.restype = ctypes.c_int32
p = b"/Library/Input Methods/SmartPinyin.app"
u = cf.CFURLCreateFromFileSystemRepresentation(None, p, len(p), True)
carbon.TISRegisterInputSource(u)
cf.CFRelease(u)
' 2>/dev/null || true

launchctl bootout "gui/${CONSOLE_UID}/com.smartpinyin.llmd" 2>/dev/null || true
pkill -f "SmartPinyin.app/Contents/Resources/llm_engine/server.py" 2>/dev/null || true
launchctl bootstrap "gui/${CONSOLE_UID}" "$PLIST" 2>/dev/null || true

# Pre-launch SmartPinyinIM in background so its XPC endpoint registers immediately with fresh imklaunchagent
launchctl asuser "$CONSOLE_UID" sudo -u "$CONSOLE_USER" open -g "$DEST_APP" 2>/dev/null || true

exit 0
POSTINSTALL

chmod 755 "$PKG_SCRIPTS/preinstall" "$PKG_SCRIPTS/postinstall"

pkgbuild \
  --root "$PKG_ROOT" \
  --component-plist "$STAGE_DIR/component.plist" \
  --identifier "com.smartpinyin.inputmethod.SmartPinyin.x86_64.pkg" \
  --version "$VERSION" \
  --install-location "/Library/Input Methods" \
  --scripts "$PKG_SCRIPTS" \
  "$COMP_PKG"

cat > "$PKG_RES/welcome.html" <<HTML
<!DOCTYPE html>
<html lang="zh-CN">
<head><meta charset="utf-8"><style>
body { font-family: -apple-system, BlinkMacSystemFont, "PingFang SC", sans-serif; color: #1d1d1f; line-height: 1.65; font-size: 13px; padding: 8px; }
h1 { font-size: 20px; margin: 0 0 10px 0; color: #0a66ff; }
ul { padding-left: 18px; }
li { margin: 5px 0; }
.badge { display: inline-block; background: #eef4ff; color: #0a66ff; padding: 2px 8px; border-radius: 10px; font-size: 11px; font-weight: 600; }
</style></head>
<body>
  <h1>欢迎安装 SmartChinesePinyin ${VERSION}（Intel 版）</h1>
  <p><span class="badge">Intel x86_64 原生</span> <span class="badge">100% 本地离线 llama.cpp AI</span> <span class="badge">全拼 + 小鹤双拼</span></p>
  <p>本安装程序将把完整离线版 <b>SmartChinesePinyin（Intel 版）</b> 安装到 <code>/Library/Input Methods/SmartPinyin.app</code>，内置：</p>
  <ul>
    <li><b>本地离线 llama.cpp AI 预测引擎</b>（内置 Qwen2.5-0.5B-Instruct Q4_K_M GGUF 模型与独立 x86_64 运行时，Apple Accelerate BLAS + AVX2 加速，零网络请求、无需安装任何依赖）</li>
    <li><b>全拼 + 官方小鹤双拼</b>、13.6 万中文词库 + 2 万现代英文词库、中英文智能混输与自动空格</li>
    <li><b>上下文感知与聊天区上下文理解</b>、上屏后零拼音智能续写</li>
    <li><b>原生 macOS 悬浮候选栏</b>（多主题、毛玻璃透明度、光标离开自动隐藏、小鹤双拼键位图）</li>
  </ul>
  <p><b>系统要求：</b>Intel 处理器 MacBook（x86_64），macOS 14.0 及以上。</p>
</body>
</html>
HTML

cat > "$PKG_RES/license.html" <<HTML
<!DOCTYPE html>
<html lang="zh-CN">
<head><meta charset="utf-8"><style>
body { font-family: -apple-system, BlinkMacSystemFont, "PingFang SC", sans-serif; color: #1d1d1f; line-height: 1.65; font-size: 12.5px; padding: 8px; }
h2 { font-size: 16px; margin-top: 0; }
</style></head>
<body>
  <h2>隐私与完全离线声明</h2>
  <p>1. <b>零云端上传</b>：SmartChinesePinyin（Intel 版）的本地语言模型（Qwen2.5-0.5B Q4_K_M GGUF via llama.cpp）与词库（SQLite）完全运行在本机 CPU 上，不建立任何 TCP 网络连接，不上传任何用户输入内容。</p>
  <p>2. <b>密码与敏感信息多层隔离</b>：系统处于安全输入态（<code>IsSecureEventInputEnabled</code>）、密码框（<code>AXSecureTextField</code>）或常见密码管理器中时，自动暂停上下文记忆与 AI 预测；窗口上下文自动脱敏过滤 API Key、Token、银行卡号等敏感模式。</p>
  <p>3. <b>本地数据可控</b>：个人词频仅保存在本机 <code>~/Library/Application Support/SmartPinyin/user_history.sqlite</code>，可随时在偏好设置中压缩或通过卸载器彻底清除。</p>
</body>
</html>
HTML

cat > "$PKG_RES/conclusion.html" <<HTML
<!DOCTYPE html>
<html lang="zh-CN">
<head><meta charset="utf-8"><style>
body { font-family: -apple-system, BlinkMacSystemFont, "PingFang SC", sans-serif; color: #1d1d1f; line-height: 1.7; font-size: 13px; padding: 8px; }
h1 { font-size: 19px; color: #15803d; margin-top: 0; }
ol { padding-left: 20px; }
li { margin: 6px 0; }
code { background: #f3f4f6; padding: 1px 5px; border-radius: 4px; font-size: 12px; }
</style></head>
<body>
  <h1>SmartChinesePinyin ${VERSION}（Intel 版）安装完成！</h1>
  <p>请按以下 3 步启用输入法：</p>
  <ol>
    <li>打开「<b>系统设置</b>」→「<b>键盘</b>」→「<b>文字输入 / 输入法</b>」→ 点击「<b>编辑...</b>」。</li>
    <li>点击左下角「<b>+</b>」，在「<b>简体中文</b>」下选择「<b>SmartChinesePinyin</b>」并点击添加。（若列表未立即刷新，请注销重新登录 macOS 一次。）</li>
    <li>（可选推荐）如需启用窗口/聊天区上下文阅读与光标焦点追踪，请在「<b>系统设置 → 隐私与安全性 → 辅助功能</b>」中勾选 <code>SmartPinyin</code>。</li>
  </ol>
  <p>切换到 SmartChinesePinyin 后，点击顶部菜单栏输入法图标即可打开「<b>偏好设置与小鹤双拼键位图</b>」。</p>
</body>
</html>
HTML

cat > "$STAGE_DIR/distribution.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>SmartChinesePinyin ${VERSION} (Intel)</title>
    <organization>com.smartpinyin.inputmethod</organization>
    <domains enable_localSystem="true" enable_currentUserHome="false" enable_anywhere="false"/>
    <options customize="never" require-scripts="true" hostArchitectures="x86_64"/>
    <volume-check>
        <allowed-os-versions>
            <os-version min="14.0"/>
        </allowed-os-versions>
    </volume-check>
    <welcome file="welcome.html" mime-type="text/html"/>
    <license file="license.html" mime-type="text/html"/>
    <conclusion file="conclusion.html" mime-type="text/html"/>
    <choices-outline>
        <line choice="default">
            <line choice="com.smartpinyin.inputmethod.SmartPinyin.x86_64.pkg"/>
        </line>
    </choices-outline>
    <choice id="default"/>
    <choice id="com.smartpinyin.inputmethod.SmartPinyin.x86_64.pkg" visible="false">
        <pkg-ref id="com.smartpinyin.inputmethod.SmartPinyin.x86_64.pkg"/>
    </choice>
    <pkg-ref id="com.smartpinyin.inputmethod.SmartPinyin.x86_64.pkg" version="${VERSION}" onConclusion="none">${PRODUCT_NAME}-component-${ARCH}.pkg</pkg-ref>
</installer-gui-script>
XML

PKG_SIGN_ID="${SMART_PINYIN_PKG_SIGN_ID:-}"
if [[ -z "$PKG_SIGN_ID" ]]; then
  PKG_SIGN_ID="$(security find-identity -v 2>/dev/null | awk -F'"' '/Developer ID Installer:/{print $2; exit}')"
fi

if [[ -n "$PKG_SIGN_ID" ]]; then
  echo "    Signing Installer .pkg with: $PKG_SIGN_ID"
  productbuild \
    --distribution "$STAGE_DIR/distribution.xml" \
    --resources "$PKG_RES" \
    --package-path "$STAGE_DIR" \
    --sign "$PKG_SIGN_ID" \
    "$FINAL_PKG"
else
  echo "    Building Installer .pkg (app bundle inside is signed with: $APP_SIGN_ID)"
  productbuild \
    --distribution "$STAGE_DIR/distribution.xml" \
    --resources "$PKG_RES" \
    --package-path "$STAGE_DIR" \
    "$FINAL_PKG"
fi

if [[ -n "${SMART_PINYIN_NOTARY_PROFILE:-}" && -n "$PKG_SIGN_ID" ]]; then
  echo "    Submitting Intel .pkg to Apple Notary Service (profile: $SMART_PINYIN_NOTARY_PROFILE) ..."
  xcrun notarytool submit "$FINAL_PKG" --keychain-profile "$SMART_PINYIN_NOTARY_PROFILE" --wait
  xcrun stapler staple "$FINAL_PKG"
fi

# ------------------------------------------------------------------------------
# 8. Build compressed macOS Disk Image (.dmg) + SHA-256 checksums
# ------------------------------------------------------------------------------
echo "==> [8/8] Creating Intel macOS Disk Image (.dmg) & SHA-256 checksums ..."
DMG_STAGE="$STAGE_DIR/dmg_root"
mkdir -p "$DMG_STAGE"

cp "$FINAL_PKG" "$DMG_STAGE/安装 ${PRODUCT_NAME} (Intel).pkg"

cat > "$DMG_STAGE/卸载 ${PRODUCT_NAME}.command" <<'UNINSTALL'
#!/usr/bin/env bash
set -euo pipefail

echo "=================================================="
echo "  卸载 SmartChinesePinyin 离线智能拼音输入法"
echo "=================================================="
echo ""
read -r -p "确定要卸载 SmartChinesePinyin 吗？[y/N] " CONFIRM
if [[ ! "$CONFIRM" =~ ^[Yy]$ ]]; then
  echo "已取消卸载。"
  exit 0
fi

UID_NUM="$(id -u)"
echo "==> 停止本地 AI 预测守护进程与输入法进程 ..."
launchctl bootout "gui/${UID_NUM}/com.smartpinyin.llmd" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/com.smartpinyin.llmd.plist"
killall -9 SmartPinyinIM 2>/dev/null || true

echo "==> 移除输入法应用包（需要输入一次管理员密码）..."
if [[ -d "/Library/Input Methods/SmartPinyin.app" ]]; then
  sudo rm -rf "/Library/Input Methods/SmartPinyin.app"
fi
rm -rf "$HOME/Library/Input Methods/SmartPinyin.app"
rm -f /tmp/smart_pinyin_llm.sock /tmp/smart_pinyin_llm.log

killall TextInputMenuAgent 2>/dev/null || true

echo ""
read -r -p "是否同时删除个人词库与偏好设置？[y/N] " DEL_DATA
if [[ "$DEL_DATA" =~ ^[Yy]$ ]]; then
  rm -rf "$HOME/Library/Application Support/SmartPinyin"
  defaults delete com.smartpinyin.inputmethod 2>/dev/null || true
  echo "已清除个人词库与偏好设置。"
else
  echo "已保留个人词库于 ~/Library/Application Support/SmartPinyin。"
fi

echo ""
echo "✅ SmartChinesePinyin 已卸载完成！"
read -r -p "按回车键关闭窗口..." _
UNINSTALL
chmod 755 "$DMG_STAGE/卸载 ${PRODUCT_NAME}.command"

cat > "$DMG_STAGE/使用与安装说明.txt" <<TXT
SmartChinesePinyin v${VERSION} (Intel x86_64 · 100% 本地离线 llama.cpp AI 版)
===========================================================================

【一、适用机型】
- 搭载 Intel 处理器的 MacBook / iMac / Mac mini（macOS 14.0 及以上）。
- Apple Silicon（M1/M2/M3/M4）MacBook 请使用对应的 arm64 MLX 版本以获得更快 Metal GPU 推理速度。

【二、安装步骤】
1. 双击本镜像中的「安装 SmartChinesePinyin (Intel).pkg」，按向导提示完成安装。
   （若首次打开提示“无法验证开发者”，请右键点击安装包选择「打开」，
   或在「系统设置 → 隐私与安全性」底部点击「仍要打开」。）
2. 安装完成后，打开：
   系统设置 → 键盘 → 文字输入（输入法）→ 编辑... → 点击左下角「+」
   在「简体中文」下添加「SmartChinesePinyin」。
   （若新添加的输入法尚未出现在菜单栏中，注销并重新登录一次 macOS 即可。）
3. 可选授权（推荐）：
   前往「系统设置 → 隐私与安全性 → 辅助功能」，勾选 SmartPinyin，
   以启用聊天区/窗口上下文理解、光标离开自动隐藏与 Tab/Enter 防穿透。

【三、性能提示】
- 本版本内置 llama.cpp（AVX2 + Apple Accelerate BLAS 加速）与 Qwen2.5-0.5B-Instruct Q4_K_M 离线模型。
- 词库候选始终保持 <1ms 瞬时响应，AI 上下文续写与重排在后台异步完成，不会阻塞打字；
  若希望极低功耗续航，可在菜单栏或偏好设置中随时一键关闭/开启「启用本地离线 LLM 预测」。

【四、卸载方法】
双击本镜像中的「卸载 SmartChinesePinyin.command」即可一键干净卸载。
TXT

hdiutil create \
  -volname "${PRODUCT_NAME} ${VERSION} Intel" \
  -srcfolder "$DMG_STAGE" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=6 \
  "$FINAL_DMG"

# Keep the standalone signed Intel .app copy cleanly renamed alongside arm64, clean temp staging
rm -rf "$RELEASE_DIR/SmartPinyin-Intel.app"
mv "$APP_BUNDLE" "$RELEASE_DIR/SmartPinyin-Intel.app"
rm -rf "$STAGE_DIR"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$RELEASE_DIR/SmartPinyin-Intel.app" 2>/dev/null || true

(
  cd "$RELEASE_DIR"
  shasum -a 256 "$(basename "$FINAL_PKG")" "$(basename "$FINAL_DMG")" > "$CHECKSUM_FILE"
)

echo ""
echo "========================================================================"
echo "✅ Formal Intel (x86_64) MacBook Release Built Successfully!"
echo "========================================================================"
ls -lh "$FINAL_PKG" "$FINAL_DMG" "$CHECKSUM_FILE"
echo ""
cat "$CHECKSUM_FILE"
