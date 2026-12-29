#!/usr/bin/env python3
"""Leaves in an extension only the texts it uses. The widgets and the notifications share one file of texts with the app,
which put all of them, in every language, into the app three times. A build phase of both extensions (Apple/project.yml):
the compiler has written down which texts each source file names (*.stringsdata), the intents have theirs in Metadata.appintents."""
import glob, json, os, plistlib, subprocess, sys

env = os.environ
temp, product = env["TARGET_TEMP_DIR"], os.path.join(env["TARGET_BUILD_DIR"], env["UNLOCALIZED_RESOURCES_FOLDER_PATH"])
used, seen = set(), 0
for path in glob.glob(os.path.join(temp, "Objects-normal", "*", "*.stringsdata")):
    seen += 1
    with open(path) as f:
        for table in json.load(f).get("tables", {}).values():
            used |= {one["key"] for one in table}
if not seen or not used:
    sys.exit("error: the compiler named no texts (SWIFT_EMIT_LOC_STRINGS); nothing was taken out")


def words(x):
    if isinstance(x, str): used.add(x)
    elif isinstance(x, dict): [words(v) for v in x.values()]
    elif isinstance(x, list): [words(v) for v in x]


for path in glob.glob(os.path.join(product, "Metadata.appintents", "*.actionsdata")):
    with open(path) as f: words(json.load(f))

kept = 0
for kind in ("strings", "stringsdict"):
    # From the compiled file, not from the product: that one may have been shortened by the build before.
    for path in glob.glob(os.path.join(temp, "*.lproj", "Localizable." + kind)):
        to = os.path.join(product, os.path.basename(os.path.dirname(path)), "Localizable." + kind)
        if not os.path.exists(to): continue
        all_ = plistlib.loads(subprocess.run(["plutil", "-convert", "binary1", "-o", "-", path], check=True, capture_output=True).stdout)
        mine = {k: v for k, v in all_.items() if k in used}
        kept = max(kept, len(mine))
        with open(to, "wb") as f: plistlib.dump(mine, f, fmt=plistlib.FMT_BINARY)
print(f"{env['TARGET_NAME']}: {kept} texts kept of those the app has")
