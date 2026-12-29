# Notifications of new mail

## The public address

`https://push.mail.gryonix.com` is a small relay of ours, open to everybody who uses the app from the App Store.
There is nothing to sign up for and nothing to type in.

How it works: the app asks the relay for an address of its own (a "bell") and hands it to whoever sees the mail first.
Whoever has the address can ring it; the phone then looks into the mailbox itself.

The relay keeps: the push address of the device, a random number for the mailbox, hashes of the bell's address and of the
key that removes it, and when it ends (30 days, renewed by the app). It never gets a password, a mail address, a sender,
a subject or a letter. What your own push server sends through it is encrypted for your phone.

It serves released builds, from the App Store and TestFlight. A development build started from Xcode is not reached.

`https://push.mail.gryonix.com/health` answers `ok` while it runs.

## A push server of your own

For a mailbox whose provider cannot tell of new mail (most IMAP servers). It signs in to the mailbox, so it is given the
password: run it only on a machine you trust.

1. Build it on Debian or Ubuntu with Rust installed:

   ```sh
   cd Server/gryonixmailpushd && cargo build --release
   sudo deploy/install.sh target/release/gryonixmailpushd
   ```

2. Edit `/etc/gryonixmailpushd/env`.
   - **App from the App Store:** remove the four `GMP_APNS_` lines. No Apple key is needed; the server rings the phone
     through the public address.
   - **An app you signed yourself:** put in your own Apple push key, its Key ID, your Team ID and your app's ID.
3. Put TLS in front of it (`deploy/Caddyfile.example`), then `sudo systemctl start gryonixmailpushd`.
4. In the app: Settings → Delivery → Your Own Push Server, type the address, press Check, then turn on push for the mailbox.

Keep a copy of `/var/lib/gryonixmailpushd/master.key`: without it the database cannot be read.

## Your Mac

With the app on your Mac, turn on Settings → Delivery → Tell iPhone About New Mail. The Mac then watches the mailboxes and
tells the iPhone through your own iCloud, encrypted. While the Mac sleeps, the iPhone checks on a schedule.
