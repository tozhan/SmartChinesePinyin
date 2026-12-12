#!/usr/bin/env bash
# Shared macOS IMKit registration, cache cleanup & LaunchAgent helpers
# sourced by install_imkit.sh and install_user_standalone.sh.

SP_LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
SP_BUNDLE_ID="com.smartpinyin.inputmethod.SmartPinyin"
SP_MODE_ID="com.smartpinyin.inputmethod.SmartPinyin.hans"
SP_LEGACY_EN_MODE_ID="com.smartpinyin.inputmethod.SmartPinyin.en"

sp_unregister_workspace_bundles() {
  local root="$1"
  for stale in "$root/dist/SmartPinyin.app" "$root/release/SmartPinyin.app" "$root/release/SmartPinyin-Intel.app"; do
    [[ -d "$stale" ]] && "$SP_LSREG" -u "$stale" 2>/dev/null || true
  done
}

sp_clear_intl_data_cache() {
  local cache_dir
  cache_dir="$(getconf DARWIN_USER_CACHE_DIR 2>/dev/null || true)"
  if [[ -n "$cache_dir" && -d "$cache_dir" ]]; then
    find "$cache_dir" -maxdepth 2 -name 'com.apple.IntlDataCache.le*' -delete 2>/dev/null || true
  fi
}

sp_write_llmd_launchagent() {
  local plist="$1"
  local py_bin="$2"
  local server_py="$3"
  local model_arg="$4"
  local data_dir="$5"
  local py_home="${6:-}"

  mkdir -p "$(dirname "$plist")"
  launchctl bootout "gui/$(id -u)/com.smartpinyin.llmd" 2>/dev/null || true
  launchctl unload "$plist" 2>/dev/null || true
  pkill -f "llm_engine/server\.py" 2>/dev/null || true

  local extra_env=""
  if [[ -n "$py_home" ]]; then
    extra_env=$(cat <<ENVEOF
        <key>PYTHONDONTWRITEBYTECODE</key>
        <string>1</string>
        <key>PYTHONNOUSERSITE</key>
        <string>1</string>
        <key>PYTHONHOME</key>
        <string>${py_home}</string>
ENVEOF
)
  fi

  cat > "$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.smartpinyin.llmd</string>
    <key>ProgramArguments</key>
    <array>
        <string>${py_bin}</string>
        <string>${server_py}</string>
        <string>--model</string>
        <string>${model_arg}</string>
        <string>--cache-dir</string>
        <string>${data_dir}</string>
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
${extra_env}
    </dict>
</dict>
</plist>
EOF

  launchctl bootstrap "gui/$(id -u)" "$plist" 2>/dev/null || launchctl load "$plist" 2>/dev/null || true
}

sp_register_and_enable_imkit() {
  local dest_app="$1"

  sp_clear_intl_data_cache
  "$SP_LSREG" -f "$dest_app" 2>/dev/null || true

  killall -9 SmartPinyinIM 2>/dev/null || true
  killall KeyboardSettings 2>/dev/null || true
  killall imklaunchagent 2>/dev/null || true
  killall TextInputMenuAgent 2>/dev/null || true
  sleep 0.8

  swift - <<'SWIFT' "$dest_app" "$SP_BUNDLE_ID" "$SP_MODE_ID" "$SP_LEGACY_EN_MODE_ID"
import Carbon
import Foundation

let url = URL(fileURLWithPath: CommandLine.arguments[1]) as CFURL
let bundleID = CommandLine.arguments[2] as CFString
let zhModeID = CommandLine.arguments[3]
let legacyEnModeID = CommandLine.arguments[4]

print("TISRegisterInputSource status:", TISRegisterInputSource(url))

func isEnabled(_ src: TISInputSource) -> Bool {
    guard let raw = TISGetInputSourceProperty(src, kTISPropertyInputSourceIsEnabled) else { return false }
    return CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(raw).takeUnretainedValue())
}

func syncSources() -> Int {
    var enabledCount = 0
    let filter = [kTISPropertyBundleID!: bundleID] as CFDictionary
    guard let list = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource] else {
        return 0
    }
    // Enable parent input method first, then the unified SmartChinesePinyin mode; disable any stale legacy `.en` mode.
    let ordered = list.sorted { lhs, rhs in
        let lMode = TISGetInputSourceProperty(lhs, kTISPropertyInputModeID)
        let rMode = TISGetInputSourceProperty(rhs, kTISPropertyInputModeID)
        return (lMode == nil) && (rMode != nil)
    }
    for src in ordered {
        let srcMode = unsafeBitCast(TISGetInputSourceProperty(src, kTISPropertyInputModeID), to: CFString?.self) as String?
        let kind = unsafeBitCast(TISGetInputSourceProperty(src, kTISPropertyInputSourceType), to: CFString?.self) as String?
        if srcMode == legacyEnModeID {
            let err = TISDisableInputSource(src)
            print("TISDisableInputSource legacy mode=\(legacyEnModeID) ->", err)
            continue
        }
        if srcMode == nil || srcMode == zhModeID || kind == (kTISTypeKeyboardInputMode as String) {
            let err = TISEnableInputSource(src)
            print("TISEnableInputSource kind=\(kind ?? "?") mode=\(srcMode ?? "(method)") ->", err)
            if err == noErr { enabledCount += 1 }
        }
    }
    return enabledCount
}

var total = syncSources()
if total == 0 {
    Thread.sleep(forTimeInterval: 0.4)
    total = syncSources()
}
print("Enabled SmartPinyin input sources:", total)
let verifyFilter = [kTISPropertyBundleID!: bundleID] as CFDictionary
if let verifyList = TISCreateInputSourceList(verifyFilter, true)?.takeRetainedValue() as? [TISInputSource] {
    for src in verifyList {
        let srcMode = unsafeBitCast(TISGetInputSourceProperty(src, kTISPropertyInputModeID), to: CFString?.self) as String?
        print("  verify mode=\(srcMode ?? "(method)") enabled=\(isEnabled(src))")
    }
}
SWIFT

  open -g "$dest_app" 2>/dev/null || true
}
