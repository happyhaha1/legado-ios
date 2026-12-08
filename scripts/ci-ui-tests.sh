#!/usr/bin/env bash
# Runs the CI-critical UI suites on one booted simulator.
#
# Fixture servers are started here and always stopped again (trap), every suite
# keeps its xcodebuild log plus a result bundle under .ci/ for failure uploads,
# and no remote book source is contacted.
#
# Usage: scripts/ci-ui-tests.sh <booted-simulator-udid>
#        LEGADO_TEST_DEVICE can supply the UDID instead.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"

udid="${1:-${LEGADO_TEST_DEVICE:-}}"
if [[ -z "$udid" ]]; then
    echo "usage: scripts/ci-ui-tests.sh <booted-simulator-udid>" >&2
    exit 2
fi

results="$root/.ci/results"
logs="$root/.ci/logs"
mkdir -p "$results" "$logs"

export CI_ROOT="$root"
"$root/scripts/ci-fixture-servers.sh" start
trap '"$CI_ROOT/scripts/ci-fixture-servers.sh" stop' EXIT

echo "::group::resolve packages" >&2
xcodebuild -resolvePackageDependencies \
    -project Legado.xcodeproj \
    -scheme LegadoReaderUITests \
    -clonedSourcePackagesDirPath "$root/DerivedData/SourcePackages"
echo "::endgroup::" >&2

failed=()
run_suite() {
    name="$1"
    shift
    attempt=1
    while :; do
        result="$results/$name.xcresult"
        rm -rf "$result"
        echo "::group::$name (attempt $attempt)" >&2
        set +e
        xcodebuild test "$@" \
            -destination "platform=iOS Simulator,id=$udid" \
            -derivedDataPath "$root/DerivedData" \
            -clonedSourcePackagesDirPath "$root/DerivedData/SourcePackages" \
            -disableAutomaticPackageResolution \
            -resultBundlePath "$result" \
            CODE_SIGNING_ALLOWED=NO 2>&1 | tee "$logs/$name.log"
        code=${PIPESTATUS[0]}
        set -e
        echo "::endgroup::" >&2
        if [[ "$code" -eq 0 ]]; then
            return
        fi
        # The runner sometimes never learns the launched app's PID: every query
        # fails with "does not have a process ID" even though the app is running.
        # That is an automation handshake loss, so the suite gets one clean run.
        if [[ "$attempt" -eq 1 ]] && grep -q 'does not have a process ID' "$logs/$name.log"; then
            echo "ci-ui-tests: $name lost the automation handshake; retrying once" >&2
            attempt=2
            continue
        fi
        failed+=("$name")
        echo "ci-ui-tests: $name failed with exit code $code (log: .ci/logs/$name.log)" >&2
        return
    done
}

# Search, source login, reader body and chapter comments over the search fixture.
run_suite search-flow \
    -project Legado.xcodeproj -scheme LegadoSearchFlowUITests \
    -only-testing:LegadoReaderUITests/RuleEditorUITests/testOnlineSourceImportAndSearchPaginationReachReader \
    -only-testing:LegadoReaderUITests/RuleEditorUITests/testContinuousReaderOpensCommentsForTappedChapter \
    -only-testing:LegadoReaderUITests/RuleEditorUITests/testSourceLoginFormAuthenticatesSearchRequests

# Subscription confirmation, web import routes and cancellation.
run_suite rss-flow \
    -project Legado.xcodeproj -scheme LegadoRSSFlowUITests \
    -only-testing:LegadoReaderUITests/RuleEditorUITests/testSubscriptionWebsiteRoutesTypedOneClickImports

# Chapter back position plus directory/body search, and the TXT chapter-boundary
# pages that are imported through the app instead of the system Files app.
run_suite reader-navigation \
    -project Legado.xcodeproj -scheme LegadoReaderUITests \
    -only-testing:LegadoReaderUITests/ReaderScrollGestureTests/testPagedReadingChapterNavigationDirectorySearchAndSettings \
    -only-testing:LegadoReaderUITests/ReaderScrollGestureTests/testCoverTapAcrossChapterBoundaryShowsHeadingOnFirstPage

# Rendered conversion and note persistence through real process relaunches.
run_suite reader-product-features \
    -project Legado.xcodeproj -scheme LegadoReaderUITests \
    -only-testing:LegadoReaderUITests/ReaderProductFeaturesUITests

"$root/scripts/ci-fixture-servers.sh" stop
trap - EXIT

if [[ ${#failed[@]} -gt 0 ]]; then
    printf 'ci-ui-tests: failed suites: %s\n' "${failed[*]}" >&2
    exit 1
fi
echo "ci-ui-tests: all critical UI suites passed" >&2
