#!/bin/bash
# Puts the Apple push key in place and starts the relay. Run as root on the relay host:
#
#     set-key.sh /path/to/AuthKey_ABCDE12345.p8 [KEY_ID]
#
# The Key ID is the ten characters in the file name unless given. Safe to run again.
set -euo pipefail
FILE="${1:?usage: set-key.sh /path/to/AuthKey_XXXXXXXXXX.p8 [KEY_ID]}"
KEY_ID="${2:-$(basename "$FILE" .p8 | sed -n 's/^AuthKey_\([A-Z0-9]\{10\}\)$/\1/p')}"
[ -f "$FILE" ] || { echo "no such file: $FILE" >&2; exit 1; }
[ -n "$KEY_ID" ] || { echo "give the Key ID: set-key.sh $FILE ABCDE12345" >&2; exit 1; }
grep -q "BEGIN PRIVATE KEY" "$FILE" || { echo "that is not an Apple .p8 key" >&2; exit 1; }
install -m 640 -o root -g gryonixmailpush "$FILE" /etc/gryonixmailpushd/AuthKey.p8
sed -i "s/^GMP_APNS_KEY_ID=.*/GMP_APNS_KEY_ID=${KEY_ID}/" /etc/gryonixmailpushd/env
systemctl enable gryonixmailpushd >/dev/null 2>&1
systemctl restart gryonixmailpushd
sleep 2
systemctl is-active --quiet gryonixmailpushd && echo "relay running with key ${KEY_ID}" || { journalctl -u gryonixmailpushd -n 10 --no-pager; exit 1; }
