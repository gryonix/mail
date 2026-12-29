#!/bin/bash
# Proves that a built app is the App Store edition: nothing in it names what only the open edition may use
# (Apple/App/OpenEdition). Usage: Tools/check-app-store.sh <gryonixMail.app>
set -uo pipefail
app="${1:?usage: Tools/check-app-store.sh <gryonixMail.app>}"
bad=0
names='GMAppleExtras|ReminderKit|REMStore|REMSaveRequest|REMObjectID|REMCDList|REMCDReminder|x-apple-reminderkit|calshow|sharedOwnerName'
while IFS= read -r -d '' file; do
  file "$file" | grep -q Mach-O || continue
  found="$( { strings -a "$file"; nm -a "$file" 2>/dev/null; } | grep -Eo "$names" | sort | uniq -c)"
  [ -n "$found" ] && { echo "$file:"; echo "$found"; bad=1; }
done < <(find "$app" -type f -print0)
# App Store Connect refuses a build whose action for Shortcuts names Apple (error 90626), and says so only after the upload.
python3 - "$app" <<'P' || bad=1
import glob, json, sys
def texts(x):
    if isinstance(x, dict): x = list(x.values())
    if isinstance(x, list): return [t for v in x for t in texts(v)]
    return [x] if isinstance(x, str) else []
app, bad = sys.argv[1], set()
for f in glob.glob(app + "/**/extract.actionsdata", recursive=True):
    keys = {t for t in texts(json.load(open(f))) if "com.apple" not in t}
    bad |= {k for k in keys if "apple" in k.lower()}
for k in sorted(bad): print("names Apple in Shortcuts:", k)
sys.exit(bool(bad))
P
[ "$bad" = 0 ] && echo "App Store edition: nothing undocumented found" || echo "NOT the App Store edition"
exit "$bad"
