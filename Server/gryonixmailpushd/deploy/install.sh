#!/bin/bash
# Installs the relay on a Debian/Ubuntu host. Run as root ON the server:
#
#     ./install.sh /path/to/gryonixmailpushd            (the binary for this CPU)
#
# Then put the Apple key and the settings in place (see the end of the output)
# and start it. Safe to run again: it replaces the binary and keeps data/keys.
set -euo pipefail
BIN="${1:?usage: install.sh /path/to/gryonixmailpushd}"
HERE="$(cd "$(dirname "$0")" && pwd)"
[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }

id gryonixmailpush >/dev/null 2>&1 ||
  useradd --system --no-create-home --shell /usr/sbin/nologin gryonixmailpush
install -m 755 "$BIN" /usr/local/bin/gryonixmailpushd
install -d -m 750 -o root -g gryonixmailpush /etc/gryonixmailpushd
[ -f /etc/gryonixmailpushd/env ] || install -m 640 -o root -g gryonixmailpush "$HERE/env.example" /etc/gryonixmailpushd/env
install -m 644 "$HERE/gryonixmailpushd.service" /etc/systemd/system/gryonixmailpushd.service
systemctl daemon-reload
systemctl enable gryonixmailpushd >/dev/null

cat <<MSG
Installed. Before starting:
  1. Copy the Apple key to /etc/gryonixmailpushd/AuthKey.p8  (chmod 640, group gryonixmailpush)
  2. Edit /etc/gryonixmailpushd/env: GMP_APNS_KEY_ID (the 10 characters of the key)
  3. systemctl start gryonixmailpushd ; journalctl -u gryonixmailpushd -n 20
     (it prints its public key; the phone reads it from /v1/key)
  4. TLS in front: see Caddyfile.example — the relay listens on 127.0.0.1:8490 only.
BACK UP /var/lib/gryonixmailpushd/master.key separately: the database is useless without it.
MSG
