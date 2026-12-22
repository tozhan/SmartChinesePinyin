#!/usr/bin/env bash
set -euo pipefail

# Unified macOS offline release packager for both Apple Silicon (arm64 / MLX)
# and Intel Mac (x86_64 / llama.cpp + GGUF).
# Usage: ./scripts/package_release.sh [--arch arm64|x86_64] [--model auto|qwen3-1.7b|qwen2.5-0.5b|both]

ARCH="arm64"
MODEL_CHOICE="auto"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --arch)
      ARCH="${2:-}"
      shift 2
      ;;
    --model)
      MODEL_CHOICE="${2:-auto}"
      shift 2
      ;;
    arm64|x86_64)
      ARCH="$1"
      shift
      ;;
    -h|--help)
      echo "Usage: $0 [--arch arm64|x86_64] [--model auto|qwen3-1.7b|qwen2.5-0.5b|both]"
      exit 0
      ;;
    *)
      echo "ERROR: Unknown argument: $1 (expected --arch arm64|x86_64 --model auto|qwen3-1.7b|qwen2.5-0.5b|both)" >&2
      exit 1
      ;;
  esac
done

if [[ "$ARCH" != "arm64" && "$ARCH" != "x86_64" ]]; then
  echo "ERROR: Unsupported architecture '$ARCH' (expected arm64 or x86_64)" >&2
  exit 1
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RELEASE_DIR="$ROOT/release"
APP_NAME="SmartPinyin.app"
PRODUCT_NAME="SmartChinesePinyin"

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT/Resources/IMKit-Info.plist")"
BUILD_NUM="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$ROOT/Resources/IMKit-Info.plist")"

FINAL_PKG="$RELEASE_DIR/${PRODUCT_NAME}-${VERSION}-${ARCH}.pkg"
FINAL_DMG="$RELEASE_DIR/${PRODUCT_NAME}-${VERSION}-${ARCH}.dmg"
CHECKSUM_FILE="$RELEASE_DIR/${PRODUCT_NAME}-${VERSION}-${ARCH}.sha256.txt"

if [[ "$ARCH" == "arm64" ]]; then
  STAGE_DIR="$RELEASE_DIR/.staging"
  APP_BUNDLE="$RELEASE_DIR/$APP_NAME"
  COMP_PKG_NAME="${PRODUCT_NAME}-component.pkg"
  PKG_ID="com.smartpinyin.inputmethod.SmartPinyin.pkg"
  BUNDLE_MODELS=()
  case "$MODEL_CHOICE" in
    auto)
      if [[ -f "$ROOT/models/Qwen3-1.7B-Base-4bit/config.json" ]]; then
        MODEL_REL="models/Qwen3-1.7B-Base-4bit"
        PRIMARY_MODEL_LABEL="Qwen3-1.7B-Base-4bit"
        BUNDLE_MODELS=("Qwen3-1.7B-Base-4bit")
      else
        MODEL_REL="models/Qwen2.5-0.5B-4bit"
        PRIMARY_MODEL_LABEL="Qwen2.5-0.5B-4bit"
        BUNDLE_MODELS=("Qwen2.5-0.5B-4bit")
      fi
      ;;
    qwen3-1.7b|Qwen3-1.7B-Base-4bit)
      MODEL_REL="models/Qwen3-1.7B-Base-4bit"
      PRIMARY_MODEL_LABEL="Qwen3-1.7B-Base-4bit"
      BUNDLE_MODELS=("Qwen3-1.7B-Base-4bit")
      ;;
    qwen2.5-0.5b|Qwen2.5-0.5B-4bit)
      MODEL_REL="models/Qwen2.5-0.5B-4bit"
      PRIMARY_MODEL_LABEL="Qwen2.5-0.5B-4bit"
      BUNDLE_MODELS=("Qwen2.5-0.5B-4bit")
      ;;
    both)
      MODEL_REL="models/Qwen3-1.7B-Base-4bit"
      PRIMARY_MODEL_LABEL="Qwen3-1.7B-Base-4bit + Qwen2.5-0.5B-4bit（支持热切换）"
      BUNDLE_MODELS=("Qwen3-1.7B-Base-4bit" "Qwen2.5-0.5B-4bit")
      ;;
    *)
      echo "ERROR: Unsupported --model '$MODEL_CHOICE' (expected auto|qwen3-1.7b|qwen2.5-0.5b|both)" >&2
      exit 1
      ;;
  esac
  DIST_TITLE="SmartChinesePinyin ${VERSION}"
  DMG_PKG_LABEL="安装 ${PRODUCT_NAME}.pkg"
  DMG_VOLNAME="${PRODUCT_NAME} ${VERSION}"
  ENGINE_LABEL="Apple Silicon arm64 · MLX"
  BANNER_SUB="100% Offline Self-Contained macOS Input Method Release"
else
  STAGE_DIR="$RELEASE_DIR/.staging-x86_64"
  APP_BUNDLE="$STAGE_DIR/app/$APP_NAME"
  COMP_PKG_NAME="${PRODUCT_NAME}-component-${ARCH}.pkg"
  PKG_ID="com.smartpinyin.inputmethod.SmartPinyin.x86_64.pkg"
  MODEL_REL="models/Qwen2.5-0.5B-GGUF/qwen2.5-0.5b-instruct-q4_k_m.gguf"
  DIST_TITLE="SmartChinesePinyin ${VERSION} (Intel)"
  DMG_PKG_LABEL="安装 ${PRODUCT_NAME} (Intel).pkg"
  DMG_VOLNAME="${PRODUCT_NAME} ${VERSION} Intel"
  ENGINE_LABEL="Intel x86_64 · llama.cpp + GGUF"
  BANNER_SUB="100% Offline Self-Contained llama.cpp + GGUF MacBook Release"
  PY_X64_BASE="$ROOT/vendor/intel_runtime/py/cpython-3.13.2-macos-x86_64-none"
  SITE_X64="$ROOT/vendor/intel_runtime/site-packages-x64"
  LLAMA_X64_DIR="$ROOT/vendor/intel_runtime/llama_x64/llama-b12845"
  GGUF_MODEL="$ROOT/models/Qwen2.5-0.5B-GGUF/qwen2.5-0.5b-instruct-q4_k_m.gguf"
  GGUF_CACHE="$ROOT/data/token_pinyin_cache_0c56514073f9.json"
fi
COMP_PKG="$STAGE_DIR/$COMP_PKG_NAME"

echo "========================================================================"
echo "  Packaging ${PRODUCT_NAME} v${VERSION} (build ${BUILD_NUM}, ${ENGINE_LABEL})"
echo "  ${BANNER_SUB}"
echo "========================================================================"

# ------------------------------------------------------------------------------
# 1. Verify prerequisites & build Release Swift binary (plus C bridge on x86_64)
# ------------------------------------------------------------------------------
[[ -f "$ROOT/data/lexicon.sqlite" ]] || { echo "ERROR: data/lexicon.sqlite missing!" >&2; exit 1; }
cd "$ROOT"

if [[ "$ARCH" == "arm64" ]]; then
  echo "==> [1/8] Building Release Swift binary (SmartPinyinIM, arm64) ..."
  for MNAME in "${BUNDLE_MODELS[@]}"; do
    [[ -f "$ROOT/models/${MNAME}/config.json" ]] || { echo "ERROR: models/${MNAME} missing!" >&2; exit 1; }
  done
  [[ -x "$ROOT/llm_engine/.venv/bin/python" ]] || { echo "ERROR: llm_engine/.venv missing!" >&2; exit 1; }

  BASE_PYTHON_PREFIX="$("$ROOT/llm_engine/.venv/bin/python" -c 'import sys; print(sys.base_prefix)')"
  echo "    Standalone CPython base: $BASE_PYTHON_PREFIX"
  [[ -x "$BASE_PYTHON_PREFIX/bin/python3.13" ]] || { echo "ERROR: CPython 3.13 missing in $BASE_PYTHON_PREFIX" >&2; exit 1; }

  swift build -c release --disable-sandbox
  BUILD_BIN="$ROOT/.build/release/SmartPinyinIM"
else
  echo "==> [1/8] Compiling x86_64 llama.cpp C bridge & Swift Release binary (SmartPinyinIM) ..."
  [[ -x "$PY_X64_BASE/bin/python3.13" ]] || { echo "ERROR: x86_64 CPython missing at $PY_X64_BASE" >&2; exit 1; }
  [[ -d "$SITE_X64/numpy" ]] || { echo "ERROR: x86_64 site-packages missing at $SITE_X64" >&2; exit 1; }
  [[ -f "$LLAMA_X64_DIR/libllama.1.1.0.dylib" ]] || { echo "ERROR: llama.cpp x64 dylibs missing at $LLAMA_X64_DIR" >&2; exit 1; }
  [[ -f "$GGUF_MODEL" ]] || { echo "ERROR: GGUF model missing at $GGUF_MODEL" >&2; exit 1; }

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
  BASE_PYTHON_PREFIX="$PY_X64_BASE"
fi

[[ -x "$BUILD_BIN" ]] || { echo "ERROR: Release binary missing at $BUILD_BIN" >&2; exit 1; }
lipo -info "$BUILD_BIN"

# ------------------------------------------------------------------------------
# 2. Assemble self-contained SmartPinyin.app bundle
# ------------------------------------------------------------------------------
echo "==> [2/8] Assembling self-contained $APP_BUNDLE ..."
rm -rf "$STAGE_DIR" "$FINAL_PKG" "$FINAL_DMG" "$CHECKSUM_FILE"
[[ "$ARCH" == "arm64" ]] && rm -rf "$APP_BUNDLE"
mkdir -p "$RELEASE_DIR" \
         "$APP_BUNDLE/Contents/MacOS" \
         "$APP_BUNDLE/Contents/Resources/llm_engine" \
         "$APP_BUNDLE/Contents/Resources/data" \
         "$APP_BUNDLE/Contents/Resources/models" \
         "$APP_BUNDLE/Contents/Resources/python/bin" \
         "$APP_BUNDLE/Contents/Resources/python/lib" \
         "$STAGE_DIR"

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

# ------------------------------------------------------------------------------
# 3. Generate macOS HiDPI menu-bar & App icons
# ------------------------------------------------------------------------------
echo "==> [3/8] Generating macOS HiDPI menu-bar & App icons ..."
swift "$ROOT/scripts/generate_icons.swift" "$APP_BUNDLE/Contents/Resources"

# ------------------------------------------------------------------------------
# 4. Bundle offline LLM engine, weights & relocatable CPython runtime
# ------------------------------------------------------------------------------
echo "==> [4/8] Bundling offline LLM engine, weights & relocatable CPython (${ARCH}) ..."
cp "$ROOT/llm_engine/server.py" \
   "$ROOT/llm_engine/predictor.py" \
   "$ROOT/llm_engine/pinyin_index.py" \
   "$APP_BUNDLE/Contents/Resources/llm_engine/"

PY_DEST="$APP_BUNDLE/Contents/Resources/python"
SIGN_DIRS=("$PY_DEST")

if [[ "$ARCH" == "arm64" ]]; then
  # Copy prebuilt token-pinyin caches for all bundled models so cold startup is instant (<150ms)
  cp "$ROOT/data/"token_pinyin_cache_*.json "$APP_BUNDLE/Contents/Resources/data/" 2>/dev/null || true

  for MNAME in "${BUNDLE_MODELS[@]}"; do
    mkdir -p "$APP_BUNDLE/Contents/Resources/models/${MNAME}"
    rsync -a --exclude='.DS_Store' --exclude='.cache' --exclude='*.lock' \
      "$ROOT/models/${MNAME}/" \
      "$APP_BUNDLE/Contents/Resources/models/${MNAME}/"
  done
else
  cp "$ROOT/llm_engine/llama_backend.py" "$APP_BUNDLE/Contents/Resources/llm_engine/"
  LLAMA_DEST="$APP_BUNDLE/Contents/Resources/llama"
  mkdir -p "$LLAMA_DEST" "$APP_BUNDLE/Contents/Resources/models/Qwen2.5-0.5B-GGUF"
  cp -a \
    "$LLAMA_X64_DIR/libsmartpinyin_llama.dylib" \
    "$LLAMA_X64_DIR/libllama.1.1.0.dylib" "$LLAMA_X64_DIR/libllama.1.dylib" "$LLAMA_X64_DIR/libllama.dylib" \
    "$LLAMA_X64_DIR/libggml.1.1.1.dylib" "$LLAMA_X64_DIR/libggml.1.dylib" "$LLAMA_X64_DIR/libggml.dylib" \
    "$LLAMA_X64_DIR/libggml-base.1.1.1.dylib" "$LLAMA_X64_DIR/libggml-base.1.dylib" "$LLAMA_X64_DIR/libggml-base.dylib" \
    "$LLAMA_X64_DIR/libggml-cpu.1.1.1.dylib" "$LLAMA_X64_DIR/libggml-cpu.1.dylib" "$LLAMA_X64_DIR/libggml-cpu.dylib" \
    "$LLAMA_X64_DIR/libggml-blas.1.1.1.dylib" "$LLAMA_X64_DIR/libggml-blas.1.dylib" "$LLAMA_X64_DIR/libggml-blas.dylib" \
    "$LLAMA_X64_DIR/libggml-rpc.1.1.1.dylib" "$LLAMA_X64_DIR/libggml-rpc.1.dylib" "$LLAMA_X64_DIR/libggml-rpc.dylib" \
    "$LLAMA_DEST/"
  SIGN_DIRS=("$LLAMA_DEST" "$PY_DEST")

  [[ -f "$GGUF_CACHE" ]] && cp "$GGUF_CACHE" "$APP_BUNDLE/Contents/Resources/data/"
  cp "$GGUF_MODEL" "$APP_BUNDLE/Contents/Resources/models/Qwen2.5-0.5B-GGUF/"
fi

# Relocatable standalone CPython 3.13 runtime
cp "$BASE_PYTHON_PREFIX/bin/python3.13" "$PY_DEST/bin/python3.13"
ln -s python3.13 "$PY_DEST/bin/python3"
ln -s python3.13 "$PY_DEST/bin/python"
cp "$BASE_PYTHON_PREFIX/lib/libpython3.13.dylib" "$PY_DEST/lib/libpython3.13.dylib"
chmod 755 "$PY_DEST/bin/python3.13" "$PY_DEST/lib/libpython3.13.dylib"
install_name_tool -id "@rpath/libpython3.13.dylib" "$PY_DEST/lib/libpython3.13.dylib"

rsync -a \
  --exclude='test' --exclude='tests' --exclude='idlelib' --exclude='tkinter' \
  --exclude='turtledemo' --exclude='ensurepip' --exclude='lib2to3' \
  --exclude='config-*' --exclude='site-packages' \
  --exclude='__pycache__' --exclude='*.pyc' --exclude='*.pyo' \
  "$BASE_PYTHON_PREFIX/lib/python3.13/" \
  "$PY_DEST/lib/python3.13/"

mkdir -p "$PY_DEST/lib/python3.13/site-packages"
if [[ "$ARCH" == "arm64" ]]; then
  rsync -a \
    --exclude='jieba' --exclude='jieba-*.dist-info' \
    --exclude='_pytest' --exclude='pytest' --exclude='pytest-*.dist-info' \
    --exclude='pluggy' --exclude='pluggy-*.dist-info' \
    --exclude='iniconfig' --exclude='iniconfig-*.dist-info' \
    --exclude='mlx/include' --exclude='mlx/share' --exclude='mlx/lib/cmake' \
    --exclude='__pycache__' --exclude='*.pyc' --exclude='*.pyo' --exclude='*.pyi' --exclude='*.a' --exclude='.DS_Store' \
    "$ROOT/llm_engine/.venv/lib/python3.13/site-packages/" \
    "$PY_DEST/lib/python3.13/site-packages/"
else
  rsync -a \
    --exclude='__pycache__' --exclude='*.pyc' --exclude='*.pyo' --exclude='*.pyi' --exclude='*.a' \
    --exclude='tests' --exclude='.DS_Store' \
    "$SITE_X64/" \
    "$PY_DEST/lib/python3.13/site-packages/"
fi

chmod -R u+w "$APP_BUNDLE"
xattr -cr "$APP_BUNDLE" 2>/dev/null || true
echo "    Assembled self-contained $APP_NAME (${ARCH}) size: $(du -sh "$APP_BUNDLE" | awk '{print $1}')"

# ------------------------------------------------------------------------------
# 5. Bottom-up code signing & strict verification
# ------------------------------------------------------------------------------
echo "==> [5/8] Signing all embedded binaries, dylibs, Python runtime, and SmartPinyin.app ..."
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

find "${SIGN_DIRS[@]}" -type f \( -name '*.so' -o -name '*.dylib' \) -print0 \
  | xargs -0 -P 8 -I {} codesign "${SIGN_FLAGS[@]}" --sign "$APP_SIGN_ID" "{}"

if [[ "$APP_SIGN_ID" != "-" ]]; then
  codesign "${SIGN_FLAGS[@]}" \
    --entitlements "$ROOT/Resources/python-entitlements.plist" \
    --sign "$APP_SIGN_ID" \
    "$PY_DEST/bin/python3.13"
else
  codesign --force --sign - "$PY_DEST/bin/python3.13"
fi

codesign "${SIGN_FLAGS[@]}" --sign "$APP_SIGN_ID" "$APP_BUNDLE/Contents/MacOS/SmartPinyinIM"
codesign "${SIGN_FLAGS[@]}" --sign "$APP_SIGN_ID" "$APP_BUNDLE"

echo "    Verifying strict deep signature ..."
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"

# ------------------------------------------------------------------------------
# 6. Isolated self-contained smoke test (zero workspace deps, read-only seal check!)
# ------------------------------------------------------------------------------
echo "==> [6/8] Running isolated self-contained runtime smoke test (${ARCH}) from /tmp ..."
SMOKE_PREFIX=()
[[ "$ARCH" == "x86_64" ]] && SMOKE_PREFIX=(arch -x86_64)
(
  cd /tmp
  "${SMOKE_PREFIX[@]}" env -i \
    HOME="$HOME" \
    PATH="/usr/bin:/bin" \
    HF_HUB_OFFLINE=1 \
    TRANSFORMERS_OFFLINE=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONNOUSERSITE=1 \
    PYTHONHOME="$PY_DEST" \
    "$PY_DEST/bin/python3" - "$APP_BUNDLE/Contents/Resources" "$ARCH" "$MODEL_REL" <<'PY'
import platform, sys
from pathlib import Path

res_dir = Path(sys.argv[1])
expected_arch = sys.argv[2]
model_rel = sys.argv[3]
if expected_arch == "x86_64":
    assert platform.machine() == "x86_64", f"Expected x86_64, got {platform.machine()}"

sys.path.insert(0, str(res_dir / "llm_engine"))
from predictor import MLXPinyinPredictor

pred = MLXPinyinPredictor(str(res_dir / model_rel), res_dir / "data")
if expected_arch == "x86_64":
    assert pred.backend_name == "llama.cpp"

r_next = pred.predict_next(f"smoke_{expected_arch}", "今天下午我们一起开一个产品评审", max_results=5)
assert r_next["ok"] and len(r_next["predictions"]) >= 3, f"Bad predict_next: {r_next}"
print(f"    [{expected_arch} smoke] predict_next OK:", [p["text"] for p in r_next["predictions"][:4]], f"({r_next['latency_ms']}ms)")

r_py = pred.predict_pinyin(
    task_id=f"smoke_{expected_arch}",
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
assert r_py["ok"] and r_py["candidates"][0]["text"] in ("会", "会议"), f"Bad predict_pinyin: {r_py}"
print(f"    [{expected_arch} smoke] predict_pinyin OK:", [c["text"] for c in r_py["candidates"][:4]], f"({r_py['latency_ms']}ms)")
PY
)
codesign --verify --deep --strict "$APP_BUNDLE"
echo "    ✅ Isolated ${ARCH} smoke test + post-run codesign integrity PASSED!"

# ------------------------------------------------------------------------------
# 7. Build formal macOS Installer (.pkg) installing to /Library/Input Methods/
# ------------------------------------------------------------------------------
echo "==> [7/8] Building formal macOS Installer (.pkg, ${ARCH}) -> /Library/Input Methods/ ..."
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

cat > "$PKG_SCRIPTS/postinstall" <<POSTINSTALL
#!/bin/bash
set -u

DEST_APP="/Library/Input Methods/SmartPinyin.app"
PY_BIN="\$DEST_APP/Contents/Resources/python/bin/python3"
PY_HOME="\$DEST_APP/Contents/Resources/python"
SERVER_PY="\$DEST_APP/Contents/Resources/llm_engine/server.py"
MODEL_ARG="\$DEST_APP/Contents/Resources/${MODEL_REL}"
DATA_DIR="\$DEST_APP/Contents/Resources/data"

chown -R root:wheel "\$DEST_APP" 2>/dev/null || true
chmod -R a+rX "\$DEST_APP" 2>/dev/null || true

CONSOLE_USER="\$(stat -f "%Su" /dev/console 2>/dev/null || true)"
if [[ -z "\$CONSOLE_USER" || "\$CONSOLE_USER" == "root" || "\$CONSOLE_USER" == "loginwindow" ]]; then
  exit 0
fi

CONSOLE_UID="\$(id -u "\$CONSOLE_USER" 2>/dev/null || true)"
CONSOLE_HOME="\$(dscl . -read "/Users/\$CONSOLE_USER" NFSHomeDirectory 2>/dev/null | awk '{print \$2}')"
[[ -n "\$CONSOLE_UID" && -n "\$CONSOLE_HOME" ]] || exit 0

APP_SUPPORT="\$CONSOLE_HOME/Library/Application Support/SmartPinyin"
LAUNCH_AGENTS="\$CONSOLE_HOME/Library/LaunchAgents"
PLIST="\$LAUNCH_AGENTS/com.smartpinyin.llmd.plist"

mkdir -p "\$APP_SUPPORT" "\$LAUNCH_AGENTS"
if [[ -f "\$DEST_APP/Contents/Resources/lexicon.sqlite" ]]; then
  cp "\$DEST_APP/Contents/Resources/lexicon.sqlite" "\$APP_SUPPORT/lexicon.sqlite"
fi

cat > "\$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.smartpinyin.llmd</string>
    <key>ProgramArguments</key>
    <array>
        <string>\${PY_BIN}</string>
        <string>\${SERVER_PY}</string>
        <string>--model</string>
        <string>\${MODEL_ARG}</string>
        <string>--cache-dir</string>
        <string>\${DATA_DIR}</string>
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
        <string>\${PY_HOME}</string>
    </dict>
</dict>
</plist>
EOF

chown -R "\$CONSOLE_USER:staff" "\$APP_SUPPORT" "\$PLIST" 2>/dev/null || true
chmod 644 "\$PLIST" 2>/dev/null || true

/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "\$DEST_APP" 2>/dev/null || true

USER_CACHE_DIR="\$(launchctl asuser "\$CONSOLE_UID" sudo -u "\$CONSOLE_USER" getconf DARWIN_USER_CACHE_DIR 2>/dev/null || true)"
if [[ -n "\$USER_CACHE_DIR" && -d "\$USER_CACHE_DIR" ]]; then
  find "\$USER_CACHE_DIR" -maxdepth 2 -name 'com.apple.IntlDataCache.le*' -delete 2>/dev/null || true
fi

killall -9 SmartPinyinIM 2>/dev/null || true
killall KeyboardSettings 2>/dev/null || true
killall TextInputSwitcher 2>/dev/null || true
killall imklaunchagent 2>/dev/null || true
killall TextInputMenuAgent 2>/dev/null || true
sleep 1

launchctl asuser "\$CONSOLE_UID" sudo -u "\$CONSOLE_USER" \\
  env PYTHONDONTWRITEBYTECODE=1 PYTHONNOUSERSITE=1 PYTHONHOME="\$PY_HOME" \\
  "\$PY_BIN" -c '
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

launchctl bootout "gui/\${CONSOLE_UID}/com.smartpinyin.llmd" 2>/dev/null || true
pkill -f "SmartPinyin.app/Contents/Resources/llm_engine/server.py" 2>/dev/null || true
launchctl bootstrap "gui/\${CONSOLE_UID}" "\$PLIST" 2>/dev/null || true
launchctl asuser "\$CONSOLE_UID" sudo -u "\$CONSOLE_USER" open -g "\$DEST_APP" 2>/dev/null || true

exit 0
POSTINSTALL

chmod 755 "$PKG_SCRIPTS/preinstall" "$PKG_SCRIPTS/postinstall"

pkgbuild \
  --root "$PKG_ROOT" \
  --component-plist "$STAGE_DIR/component.plist" \
  --identifier "$PKG_ID" \
  --version "$VERSION" \
  --install-location "/Library/Input Methods" \
  --scripts "$PKG_SCRIPTS" \
  "$COMP_PKG"

# Styled macOS Installer wizard pages
if [[ "$ARCH" == "arm64" ]]; then
  WELCOME_TITLE="欢迎安装 SmartChinesePinyin ${VERSION}"
  WELCOME_BADGES='<span class="badge">100% 本地离线 AI</span> <span class="badge">Apple Silicon 原生</span> <span class="badge">全拼 + 小鹤双拼</span>'
  WELCOME_ENGINE="<b>本地离线 MLX AI 预测引擎</b>（内置 ${PRIMARY_MODEL_LABEL} 模型与独立 Python/MLX 运行时，零网络请求、无需安装任何依赖）"
  WELCOME_SYSREQ='Apple Silicon MacBook（M1 / M2 / M3 / M4 系列），macOS 14.0 及以上。'
  LICENSE_MODEL="${PRIMARY_MODEL_LABEL}"
  LICENSE_HW='本机 Apple Silicon 芯片上'
  CONCLUSION_TITLE="SmartChinesePinyin ${VERSION} 安装完成！"
else
  WELCOME_TITLE="欢迎安装 SmartChinesePinyin ${VERSION}（Intel 版）"
  WELCOME_BADGES='<span class="badge">Intel x86_64 原生</span> <span class="badge">100% 本地离线 llama.cpp AI</span> <span class="badge">全拼 + 小鹤双拼</span>'
  WELCOME_ENGINE='<b>本地离线 llama.cpp AI 预测引擎</b>（内置 Qwen2.5-0.5B-Instruct Q4_K_M GGUF 模型与独立 x86_64 运行时，Apple Accelerate BLAS + AVX2 加速，零网络请求、无需安装任何依赖）'
  WELCOME_SYSREQ='Intel 处理器 MacBook（x86_64），macOS 14.0 及以上。'
  LICENSE_MODEL='Qwen2.5-0.5B Q4_K_M GGUF via llama.cpp'
  LICENSE_HW='本机 CPU 上'
  CONCLUSION_TITLE="SmartChinesePinyin ${VERSION}（Intel 版）安装完成！"
fi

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
  <h1>${WELCOME_TITLE}</h1>
  <p>${WELCOME_BADGES}</p>
  <p>本安装程序将把完整离线版 <b>SmartChinesePinyin</b> 系统输入法安装到 <code>/Library/Input Methods/SmartPinyin.app</code>，内置：</p>
  <ul>
    <li>${WELCOME_ENGINE}</li>
    <li><b>103 万中文 + 10 万英文离线词库</b>，支持全拼、官方小鹤双拼、中英混输与英文模式独立预测</li>
    <li><b>高概率 AI 候选前置 + 实时「前文 N 字」透视</b>，支持上屏后零拼音 AI 续写</li>
    <li><b>3×3 现代九宫格候选窗</b>，双击 <code>⌘ ⌘</code> 切换中英文，菜单栏实时显示 <code>中 / En</code></li>
  </ul>
  <p><b>系统要求：</b>${WELCOME_SYSREQ}</p>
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
  <p>1. <b>零云端上传</b>：SmartChinesePinyin 的本地语言模型（${LICENSE_MODEL}）与词库（SQLite）完全运行在${LICENSE_HW}，不建立任何 TCP 网络连接，不上传任何用户输入内容。</p>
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
  <h1>${CONCLUSION_TITLE}</h1>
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
    <title>${DIST_TITLE}</title>
    <organization>com.smartpinyin.inputmethod</organization>
    <domains enable_localSystem="true" enable_currentUserHome="false" enable_anywhere="false"/>
    <options customize="never" require-scripts="true" hostArchitectures="${ARCH}"/>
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
            <line choice="${PKG_ID}"/>
        </line>
    </choices-outline>
    <choice id="default"/>
    <choice id="${PKG_ID}" visible="false">
        <pkg-ref id="${PKG_ID}"/>
    </choice>
    <pkg-ref id="${PKG_ID}" version="${VERSION}" onConclusion="none">${COMP_PKG_NAME}</pkg-ref>
</installer-gui-script>
XML

PKG_SIGN_ID="${SMART_PINYIN_PKG_SIGN_ID:-}"
if [[ -z "$PKG_SIGN_ID" ]]; then
  PKG_SIGN_ID="$(security find-identity -v 2>/dev/null | awk -F'"' '/Developer ID Installer:/{print $2; exit}')"
fi

PRODUCTBUILD_ARGS=(
  --distribution "$STAGE_DIR/distribution.xml"
  --resources "$PKG_RES"
  --package-path "$STAGE_DIR"
)
if [[ -n "$PKG_SIGN_ID" ]]; then
  echo "    Signing Installer .pkg with: $PKG_SIGN_ID"
  PRODUCTBUILD_ARGS+=(--sign "$PKG_SIGN_ID")
else
  echo "    Building Installer .pkg (unsigned installer wrapper; app bundle inside is signed with: $APP_SIGN_ID)"
fi
productbuild "${PRODUCTBUILD_ARGS[@]}" "$FINAL_PKG"

if [[ -n "${SMART_PINYIN_NOTARY_PROFILE:-}" && -n "$PKG_SIGN_ID" ]]; then
  echo "    Submitting .pkg to Apple Notary Service (profile: $SMART_PINYIN_NOTARY_PROFILE) ..."
  xcrun notarytool submit "$FINAL_PKG" --keychain-profile "$SMART_PINYIN_NOTARY_PROFILE" --wait
  xcrun stapler staple "$FINAL_PKG"
fi

# ------------------------------------------------------------------------------
# 8. Build compressed macOS Disk Image (.dmg) + SHA-256 checksums
# ------------------------------------------------------------------------------
echo "==> [8/8] Creating macOS Disk Image (.dmg, ${ARCH}) & SHA-256 checksums ..."
DMG_STAGE="$STAGE_DIR/dmg_root"
mkdir -p "$DMG_STAGE"

cp "$FINAL_PKG" "$DMG_STAGE/${DMG_PKG_LABEL}"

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
SmartChinesePinyin v${VERSION} (${ENGINE_LABEL} · 100% 本地离线版)
================================================================

【一、安装步骤】
1. 双击本镜像中的「${DMG_PKG_LABEL}」，按向导提示完成安装。
   （若在其他 MacBook 上首次打开提示“无法验证开发者”，请右键点击安装包选择「打开」，
   或在「系统设置 → 隐私与安全性」底部点击「仍要打开」。）
2. 安装完成后，打开：
   系统设置 → 键盘 → 文字输入（输入法）→ 编辑... → 点击左下角「+」
   在「简体中文」下添加「SmartChinesePinyin」。
   （若新添加的输入法尚未出现在菜单栏中，注销并重新登录一次 macOS 即可。）
3. 可选授权（推荐）：
   前往「系统设置 → 隐私与安全性 → 辅助功能」，勾选 SmartPinyin，
   以启用聊天区/窗口上下文理解、光标离开自动隐藏与 Tab/Enter 防穿透。

【二、核心特性】
- 100% 本地离线：内置 ${LICENSE_MODEL} 离线模型与独立运行时，零网络请求。
- 113 万本地词库：约 103 万中文词组/成语 + 10 万英文常用词与技术词，极速响应。
- 中英双模式：双击 Command（⌘ ⌘）或点击菜单栏「中 / En」图标切换；不同主题色直观区分。
- 3×3 九宫格候选窗：支持 ↑↓←→ 二维选词、空格/Tab 快捷上屏、焦点切换自动提交不丢字。
- 上屏后 AI 续写：默认左⌘（可在偏好设置自定义）一键采纳，绝不误触空格。
- 隐私零上传：密码框与密码管理器中自动停用记忆与推荐，窗口上下文自动脱敏。

更完整的使用教程请打开同目录的「使用教程与功能手册.md」。

【三、卸载方法】
双击本镜像中的「卸载 SmartChinesePinyin.command」即可一键干净卸载。
TXT

hdiutil create \
  -volname "$DMG_VOLNAME" \
  -srcfolder "$DMG_STAGE" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=6 \
  "$FINAL_DMG"

# Keep standalone signed bundle cleanly named & unregistered from LaunchServices
if [[ "$ARCH" == "x86_64" ]]; then
  rm -rf "$RELEASE_DIR/SmartPinyin-Intel.app"
  mv "$APP_BUNDLE" "$RELEASE_DIR/SmartPinyin-Intel.app"
  FINAL_APP_COPY="$RELEASE_DIR/SmartPinyin-Intel.app"
else
  FINAL_APP_COPY="$APP_BUNDLE"
fi
rm -rf "$STAGE_DIR"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$FINAL_APP_COPY" 2>/dev/null || true

(
  cd "$RELEASE_DIR"
  shasum -a 256 "$(basename "$FINAL_PKG")" "$(basename "$FINAL_DMG")" > "$CHECKSUM_FILE"
)

echo ""
echo "========================================================================"
echo "✅ Formal MacBook Release (${ARCH}) Built Successfully!"
echo "========================================================================"
ls -lh "$FINAL_PKG" "$FINAL_DMG" "$CHECKSUM_FILE"
echo ""
cat "$CHECKSUM_FILE"
if [[ -f "$ROOT/docs/USER_GUIDE.md" ]]; then
  cp "$ROOT/docs/USER_GUIDE.md" "$DMG_STAGE/使用教程与功能手册.md"
fi
