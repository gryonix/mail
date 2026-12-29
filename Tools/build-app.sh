#!/usr/bin/env bash
# Builds the app end to end: Rust core → bindings → xcframework → Xcode.
#
#   Tools/build-app.sh              — macOS, ad-hoc signed, runnable locally
#   Tools/build-app.sh --run        — and launch it
#   Tools/build-app.sh --ios        — iPhone simulator (needs rustup, see build-core.sh)
#   Tools/build-app.sh --ios --run  — and install and launch it there
#   Tools/build-app.sh --app-store  — the App Store edition: only what Apple documents. Without it the open edition is
#                                     built, with flags, tags, sub-tasks and people of iCloud lists (App/OpenEdition)
#
# A build for a real iPhone is the same thing with a signing team; ad-hoc
# signing gets as far as the simulator and no further.
set -euo pipefail

cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

WANT_IOS=0
WANT_RUN=0
EDITION=GM_OPEN
for arg in "$@"; do
    case "$arg" in
        --ios) WANT_IOS=1 ;;
        --run) WANT_RUN=1 ;;
        --app-store) EDITION= ;;
        *) echo "unknown flag: $arg" >&2; exit 2 ;;
    esac
done

# The simulator we develop against. Any booted iPhone would do; naming one
# keeps the build reproducible on a machine with a dozen of them.
SIMULATOR="${SIMULATOR:-iPhone 18 Pro}"

if [[ $WANT_IOS == 1 ]]; then
    Tools/build-core.sh --ios
    DESTINATION="platform=iOS Simulator,name=$SIMULATOR"
    PRODUCTS="Debug-iphonesimulator"
else
    Tools/build-core.sh
    DESTINATION="platform=macOS"
    PRODUCTS="Debug"
fi

xcodegen generate --spec Apple/project.yml --project Apple >/dev/null

xcodebuild \
    -project Apple/gryonixMail.xcodeproj \
    -scheme gryonixMail \
    -destination "$DESTINATION" \
    -derivedDataPath Apple/build \
    -quiet GM_EDITION="$EDITION" \
    -skipMacroValidation -skipPackagePluginValidation \
    build

APP="Apple/build/Build/Products/$PRODUCTS/gryonixMail.app"
echo "built: $APP"
[[ $WANT_RUN == 0 ]] && exit 0

if [[ $WANT_IOS == 1 ]]; then
    xcrun simctl boot "$SIMULATOR" 2>/dev/null || true
    open -a "$DEVELOPER_DIR/Applications/Simulator.app"
    xcrun simctl install booted "$APP"
    xcrun simctl launch booted com.skaymer.gryonixmail
else
    open "$APP"
fi
