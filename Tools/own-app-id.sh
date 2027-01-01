#!/bin/bash
# Puts your own app ID and team into the project, so that you can sign the app for your own devices.
#   Tools/own-app-id.sh org.example.mail ABCDE12345
# The public push address is turned off: Apple lets it reach only the app its key belongs to.
set -euo pipefail
usage="usage: Tools/own-app-id.sh <app id> <team id>"
new="${1:?$usage}" team="${2:?$usage}" old=com.skaymer.gryonixmail
[[ "$new" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]] || { echo "not an app ID: $new" >&2; exit 2; }
[[ "$team" =~ ^[A-Z0-9]{10}$ ]] || { echo "not a Team ID: $team" >&2; exit 2; }
cd "$(dirname "$0")/.."
grep -rlIF "$old" Apple/App Apple/Shared Apple/Resources Apple/NotifyExtension Apple/WidgetsExtension Apple/ShareExtension Apple/UITests Apple/project.yml Tools/build-app.sh |
  while IFS= read -r file; do sed -i '' "s/com\.skaymer\.gryonixmail/$new/g" "$file"; done
sed -i '' -e "s/DEVELOPMENT_TEAM: \"\"/DEVELOPMENT_TEAM: $team/" -e 's/CODE_SIGN_STYLE: Manual/CODE_SIGN_STYLE: Automatic/' \
  -e 's/CODE_SIGN_IDENTITY: "-"/CODE_SIGN_IDENTITY: "Apple Development"/' -e 's#GMBellURL: https://.*#GMBellURL: ""#' Apple/project.yml
echo "the app is $new now, signed by $team"
