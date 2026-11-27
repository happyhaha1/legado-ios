#!/usr/bin/env bash
# Boots (or reuses) an iPhone simulator and prints its UDID.
#
# Device model and runtime are discovered from the installed Xcode and its
# simulator runtimes, so no specific iPhone or iOS version is hardcoded. Set
# LEGADO_TEST_DEVICE to force an existing simulator.
set -euo pipefail

if [[ -n "${LEGADO_TEST_DEVICE:-}" ]]; then
    udid="$LEGADO_TEST_DEVICE"
else
    udid="$(xcrun simctl list devices available --json | python3 -c '
import json, re, sys

devices = json.load(sys.stdin)["devices"]

def runtime_version(key):
    match = re.search(r"iOS-(\d+)-(\d+)", key)
    return (int(match.group(1)), int(match.group(2))) if match else (-1, -1)

runtimes = sorted((key for key, value in devices.items() if value),
                  key=runtime_version, reverse=True)
preferred = ["iPhone 17 Pro", "iPhone 16 Pro", "iPhone 17", "iPhone Air",
             "iPhone 16 Pro Max", "iPhone 16", "iPhone 15 Pro", "iPhone 15"]
for runtime in runtimes:
    available = devices[runtime]
    for name in preferred:
        for device in available:
            if device["name"] == name:
                print(device["udid"])
                sys.exit(0)
for runtime in runtimes:
    for device in devices[runtime]:
        if "iPhone" in device["name"]:
            print(device["udid"])
            sys.exit(0)
sys.exit(1)
')" || {
        echo "ci-boot-simulator: no available iPhone simulator; install a runtime with 'xcodebuild -downloadPlatform iOS'" >&2
        exit 1
    }
fi

xcrun simctl boot "$udid" >/dev/null 2>&1 || true
xcrun simctl bootstatus "$udid" -b >&2
xcrun simctl ui "$udid" appearance light >&2 || true
# The rule/search UI tests type Chinese keywords, so make sure a Pinyin keyboard
# exists on fresh simulator images. Best effort: XCUITest types the text either
# way, this only keeps the keyboard configuration close to a developer machine.
xcrun simctl spawn "$udid" defaults write com.apple.Preferences AppleKeyboards \
    -array "en_US@hw=Automatic" "zh_Hans-Pinyin@sw=Pinyin-Simplified;hw=Automatic" >&2 || true
echo "$udid"
