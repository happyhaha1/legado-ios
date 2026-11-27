#!/usr/bin/env bash
# Local reproduction of .github/workflows/ci.yml, stage by stage.
#
#   scripts/ci-local.sh            all stages (core -> compile -> critical UI)
#   scripts/ci-local.sh core       SwiftPM core/model tests
#   scripts/ci-local.sh compile    generic iOS simulator build + test bundles
#   scripts/ci-local.sh ui         critical UI suites on a booted simulator
#
# The UI stage boots a simulator with scripts/ci-boot-simulator.sh and runs the
# same scripts/ci-ui-tests.sh the workflow uses, so fixture servers and the
# Files-independent book import are exercised exactly like on CI.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"

stage="${1:-all}"
case "$stage" in
    all | core | compile | ui) ;;
    *)
        echo "usage: scripts/ci-local.sh [all|core|compile|ui]" >&2
        exit 2
        ;;
esac

export DEVELOPER_DIR="$(scripts/ci-select-xcode.sh)"
xcodebuild -version

if [[ "$stage" == all || "$stage" == core ]]; then
    echo "== Swift package tests ==" >&2
    export XDG_CACHE_HOME="$root/.build/cache"
    export CLANG_MODULE_CACHE_PATH="$root/.build/cache/clang"
    export SWIFTPM_MODULECACHE_OVERRIDE="$root/.build/cache/clang"
    swift test --disable-sandbox
fi

if [[ "$stage" == all || "$stage" == compile ]]; then
    echo "== Simulator compile ==" >&2
    xcodebuild -resolvePackageDependencies \
        -project Legado.xcodeproj \
        -scheme LegadoReaderUITests \
        -clonedSourcePackagesDirPath DerivedData/SourcePackages
    # Mirrors the hosted workflow: the app scheme has no TestAction, so it is
    # built with `build`; only the test schemes use `build-for-testing`.
    for scheme in Legado LegadoReaderUITests LegadoReaderTests; do
        case "$scheme" in
            Legado) action=build ;;
            *) action=build-for-testing ;;
        esac
        echo "-- $scheme ($action)" >&2
        xcodebuild -project Legado.xcodeproj -scheme "$scheme" \
            -destination 'generic/platform=iOS Simulator' \
            -derivedDataPath DerivedData \
            -clonedSourcePackagesDirPath DerivedData/SourcePackages \
            -disableAutomaticPackageResolution \
            CODE_SIGNING_ALLOWED=NO \
            "$action"
    done
fi

if [[ "$stage" == all || "$stage" == ui ]]; then
    echo "== Critical UI suites ==" >&2
    udid="$(scripts/ci-boot-simulator.sh)"
    echo "using simulator $udid" >&2
    scripts/ci-ui-tests.sh "$udid"
fi
