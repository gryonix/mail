#!/bin/bash
# Taps the app through in the simulator with made-up mail (Apple/UITests); nothing leaves this computer.
#   Tools/test-app.sh              every test
#   Tools/test-app.sh testADeletedLetterGoesToTheBin   one of them
# GM_EDITION=GM_OPEN before the command: the open edition (Google's translator is only in it).
set -uo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
SIM="${GM_SIMULATOR:-iPhone 18 Pro}"
xcodegen generate --spec Apple/project.yml --project Apple >/dev/null || exit 1
ONLY=()
for t in "$@"; do ONLY+=("-only-testing:gryonixMailUITests/MailUITests/$t"); done
LOG="$(mktemp -t gryonixmail-test)"
xcodebuild -project Apple/gryonixMail.xcodeproj -scheme gryonixMail -configuration Debug \
    -destination "platform=iOS Simulator,name=$SIM" -derivedDataPath Apple/build-sim \
    -collect-test-diagnostics never \
    -skipMacroValidation -skipPackagePluginValidation ${GM_EDITION+"GM_EDITION=$GM_EDITION"} ${ONLY[@]+"${ONLY[@]}"} test >"$LOG" 2>&1
CODE=$?
grep -E "error:|Test Case.*(passed|failed)|Executed|TEST (SUCCEEDED|FAILED)|BUILD FAILED" "$LOG" | sort -u | tail -40
echo "whole log: $LOG"
exit $CODE
