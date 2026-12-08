#!/usr/bin/env bash
# Prints the developer directory of the installed Xcode whose iPhone simulator
# SDK can build this app.
#
# Hard build requirement, not a runtime preference: App/Features/Reader/ReaderSupport.swift
# uses iOS 27.1 SDK symbols unconditionally (UIView.ReservedRegion,
# window.reservedRegions, orientationUpdates.hinge, ...). Runtime @available
# checks only guard execution; they do not make an older SDK compile.
#
# The script inspects every installed Xcode, discards those whose
# iPhoneSimulator SDK is below 27.1 (override with
# LEGADO_MIN_IPHONESIMULATOR_SDK), and prints the candidate with the highest SDK
# so the 27.2 baseline is used whenever it is installed. When nothing qualifies
# it exits non-zero with an actionable message instead of selecting an Xcode that
# cannot build the project. Diagnostics go to stderr; stdout carries only the
# developer directory:
#     export DEVELOPER_DIR="$(scripts/ci-select-xcode.sh)"
#
# LEGADO_XCODE_DEVELOPER_DIR forces one Xcode; it is validated against the same
# minimum and rejected when it does not meet it.
set -euo pipefail

minimum="${LEGADO_MIN_IPHONESIMULATOR_SDK:-27.1}"

version_ge() { # version_ge A B; true when A >= B
    awk -v a="$1" -v b="$2" 'BEGIN {
        split(a, x, "."); split(b, y, ".")
        for (i = 1; i <= 4; i++) {
            if ((x[i] + 0) > (y[i] + 0)) exit 0
            if ((x[i] + 0) < (y[i] + 0)) exit 1
        }
        exit 0
    }'
}

candidates=()
if [[ -n "${LEGADO_XCODE_DEVELOPER_DIR:-}" ]]; then
    candidates+=("$LEGADO_XCODE_DEVELOPER_DIR")
else
    shopt -s nullglob
    for app in /Applications/Xcode*.app; do
        candidates+=("$app/Contents/Developer")
    done
    shopt -u nullglob
fi

best=""
best_xcode_version=""
best_sdk=""
rejected=()

for dev in ${candidates[@]+"${candidates[@]}"}; do
    if [[ ! -x "$dev/usr/bin/xcodebuild" ]]; then
        rejected+=("$dev: not an Xcode developer directory")
        continue
    fi
    xcode_status=0
    xcode_output="$(DEVELOPER_DIR="$dev" "$dev/usr/bin/xcodebuild" -version 2>&1)" || xcode_status=$?
    if (( xcode_status != 0 )); then
        printf '%s: xcodebuild -version failed (exit %s)\n%s\n' "$dev" "$xcode_status" "$xcode_output" >&2
        rejected+=("$dev: xcodebuild -version failed (exit $xcode_status)")
        continue
    fi
    xcode_version="$(awk '/^Xcode /{print $2; exit}' <<< "$xcode_output")"
    sdk_status=0
    sdk_version="$(DEVELOPER_DIR="$dev" xcrun --sdk iphonesimulator --show-sdk-version 2>&1)" || sdk_status=$?
    if (( sdk_status != 0 )); then
        printf '%s: iPhoneSimulator SDK probe failed (exit %s)\n%s\n' "$dev" "$sdk_status" "$sdk_version" >&2
        rejected+=("$dev: iPhoneSimulator SDK probe failed (exit $sdk_status)")
        continue
    fi
    if [[ -z "$xcode_version" || -z "$sdk_version" ]]; then
        rejected+=("$dev: no Xcode version or no iPhoneSimulator SDK installed")
        continue
    fi
    if ! version_ge "$sdk_version" "$minimum"; then
        rejected+=("$dev: Xcode $xcode_version ships iPhoneSimulator SDK $sdk_version")
        continue
    fi
    if [[ -z "$best" ]] || ! version_ge "$best_sdk" "$sdk_version"; then
        best="$dev"
        best_xcode_version="$xcode_version"
        best_sdk="$sdk_version"
    fi
done

if [[ -z "$best" ]]; then
    {
        echo "ci-select-xcode: no installed Xcode provides an iPhoneSimulator SDK >= $minimum, which this project requires to build."
        echo "  App/Features/Reader/ReaderSupport.swift uses iOS 27.1 SDK symbols (UIView.ReservedRegion, window.reservedRegions, orientationUpdates.hinge) unconditionally, so runtime @available checks do not let an older SDK compile it."
        echo "  Install Xcode 27.2 (iOS 27.2 simulator SDK) or newer; if a 27.1+ Xcode is present without its platform, add it with: xcodebuild -downloadPlatform iOS"
        echo "  On GitHub Actions, use the xcode-27 hosted runner image."
        if [[ ${#rejected[@]} -gt 0 ]]; then
            echo "  Inspected candidates:"
            for reason in "${rejected[@]}"; do
                echo "    $reason"
            done
        else
            echo "  No /Applications/Xcode*.app found; set LEGADO_XCODE_DEVELOPER_DIR."
        fi
    } >&2
    exit 1
fi

echo "ci-select-xcode: Xcode $best_xcode_version at $best with iPhoneSimulator SDK $best_sdk (minimum $minimum)" >&2
echo "$best"
