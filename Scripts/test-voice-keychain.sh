#!/bin/bash
# Synthetic data in a disposable, isolated simulator app. No production item or network.
set -euo pipefail
cd "$(dirname "$0")/.."
id=${1:?"Pass a booted iOS 27 simulator UDID"}
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
app="$dir/VoiceStorageQA.app"
testID="cn.anyask.voiceqa.test$(uuidgen)"
mkdir "$app"
cat > "$app/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleDisplayName</key><string>VoiceStorageQA</string>
<key>CFBundleName</key><string>VoiceStorageQA</string>
<key>CFBundleIdentifier</key><string>$testID</string>
<key>CFBundleExecutable</key><string>VoiceStorageQA</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>MinimumOSVersion</key><string>27.0</string>
<key>UILaunchScreen</key><dict/>
<key>UIApplicationSceneManifest</key><dict><key>UIApplicationSupportsMultipleScenes</key><false/></dict>
</dict></plist>
PLIST
cat > "$dir/Test.swift" <<'SWIFT'
import SwiftUI
@main struct KeyTest: App {
    var body: some Scene { WindowGroup { Text("VoiceStorageQA") } }
    init() {
        var result = "FAIL"
        do {
            let fake = String(repeating:"x", count:32)
            let first = try AzureSpeech(key: fake, region:"eastus")
            let second = try AzureSpeech(key: fake, region:"westeurope")
            if ProcessInfo.processInfo.arguments.contains("restore") {
                guard try VoiceKeychain.read()?.region == "eastus" else { throw VoiceIssue.keychain }
                try VoiceKeychain.save(second)
                guard try VoiceKeychain.read()?.region == "westeurope" else { throw VoiceIssue.keychain }
                try VoiceKeychain.remove()
                guard try VoiceKeychain.read() == nil else { throw VoiceIssue.keychain }
                result = "RESTORED_UPDATED_DELETED"
            } else {
                guard try VoiceKeychain.read() == nil else { throw VoiceIssue.keychain }
                try VoiceKeychain.save(first)
                guard try VoiceKeychain.read()?.region == "eastus" else { throw VoiceIssue.keychain }
                result = "SAVED"
            }
        } catch { result = "FAIL" }
        try? result.write(to: URL.documentsDirectory.appendingPathComponent("status"), atomically: true, encoding: .utf8)
    }
}
SWIFT
cat > "$dir/QA.entitlements" <<ENT
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>application-identifier</key><string>SIMTEST111.$testID</string>
<key>keychain-access-groups</key><array><string>SIMTEST111.$testID</string></array>
</dict></plist>
ENT
xcrun --sdk iphonesimulator swiftc -swift-version 6 -parse-as-library -target arm64-apple-ios27.0-simulator -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" Examples/CellUseDemo/MandarinVoice.swift "$dir/Test.swift" -o "$app/VoiceStorageQA" -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __entitlements -Xlinker "$dir/QA.entitlements"
codesign --force --sign - "$app"
xcrun simctl install "$id" "$app"
trap 'xcrun simctl uninstall "$id" "$testID" || true; rm -rf "$dir"' EXIT
container=$(xcrun simctl get_app_container "$id" "$testID" data)
for mode in write restore; do
  xcrun simctl launch --terminate-running-process "$id" "$testID" "$mode" || { sleep 2; xcrun simctl launch --terminate-running-process "$id" "$testID" "$mode"; }
  if [[ "$mode" = "write" ]]; then goal=SAVED; else goal=RESTORED_UPDATED_DELETED; fi
  for ((i=0;i<30;i++)); do
    if [[ -f "$container/Documents/status" && $(cat "$container/Documents/status") == "$goal" ]]; then break; fi
    if grep -q FAIL "$container/Documents/status" 2>/dev/null; then echo "failed trial"; break; fi
    sleep 1
  done
  cat "$container/Documents/status";echo
  [[ $(cat "$container/Documents/status") == "$goal" ]] || exit 1
done
