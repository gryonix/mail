# gryonixMail

Mail, calendar, reminders, notes and contacts in one app for iPhone, iPad and Mac.
No account with us, no ads, no tracking: your letters go straight from your mailbox to your device.

Free software under the [GNU GPL 3](LICENSE). The interface is native SwiftUI, the engine is written in Rust.
Website: [gryonix.com/mail](https://gryonix.com/mail/)

<p>
  <img src="Docs/pictures/day.webp" width="24%" alt="My Day on iPhone">
  <img src="Docs/pictures/list.webp" width="24%" alt="The list of letters on iPhone">
  <img src="Docs/pictures/calendar.webp" width="24%" alt="The calendar on iPhone">
  <img src="Docs/pictures/reminders.webp" width="24%" alt="Reminders on iPhone">
</p>
<p><img src="Docs/pictures/ipad.webp" width="98%" alt="gryonixMail on iPad"></p>

## What it does

- **Mail**: IMAP, JMAP, Microsoft 365 and Exchange in one inbox. Conversations, send later, several signatures,
  S/MIME, search, and translation on the device. Remote images and tracking pixels stay blocked until you ask for them.
- **My Day**: today's events, reminders, parcels, bookings and important letters on one page.
- **Calendar and reminders**: day, month and year; lists with sections, tags and repeats; CalDAV, Exchange and Microsoft To Do.
- **Notes and contacts**: checklists, tables, drawings, scans and recordings; a note can be locked with Face ID or a password.
- **Your devices kept alike**: through your own iCloud, encrypted before it leaves the device, or directly between devices nearby.
- **In and out**: calendars, lists, notes and contacts can be brought in from files and taken out again.

It needs iOS 18, iPadOS 18 or macOS 26 or later and speaks 28 languages.

## Get it

- **iPhone and iPad**: [App Store](https://apps.apple.com/app/id6853296474)
- **Mac**, with an Apple chip: the disk image under [Releases](https://github.com/gryonix/mail/releases/latest), signed and
  checked by Apple. Open it and drag Mail into Applications. It does not update itself; new versions appear on the same page.

## Notifications

The app from the App Store can use our public push address, free and without an account:

    https://push.mail.gryonix.com

It is already set in the app. It passes on a signal that something came; it never gets a password, a mail address or a
readable letter. Which way a mailbox uses:

| Mailbox | Who tells of new mail |
|---|---|
| Outlook, Microsoft 365 | Microsoft, through the push address, once [Microsoft sign-in](Docs/microsoft-sign-in.md) is set up |
| JMAP servers that can push | your mail server, through the push address |
| Any mailbox, with a push server of your own | [your server](Server/gryonixmailpushd), through the push address. It needs no Apple key |
| Any other | your Mac, through your own iCloud, or a check on a schedule |

**If you build and sign the app yourself**, the public address cannot reach it: Apple delivers a push only when it is
signed by the developer account that signed the app. Run the push server with your own Apple key, or use your Mac.
[Docs/push.md](Docs/push.md) has the steps and exactly what is stored.

## Build it

You need a Mac with Xcode 26 or later, [Homebrew](https://brew.sh), and:

```sh
brew install xcodegen rustup
export PATH="$(brew --prefix rustup)/bin:$PATH"
rustup toolchain install stable --profile minimal
rustup target add aarch64-apple-darwin aarch64-apple-ios aarch64-apple-ios-sim
```

Then:

```sh
Tools/build-app.sh --run          # the Mac app
Tools/build-app.sh --ios --run    # in the iPhone simulator; SIMULATOR="iPhone Air" picks another one
```

Neither needs an Apple developer account. For your own iPhone, or to sign with your own team, see [Docs/build.md](Docs/build.md).

### Two editions from one source

`Tools/build-app.sh` builds the **open edition**. In shared iCloud lists it also knows flags, tags, sub-tasks and the
people of a list. For that it calls system functions Apple has not documented (`Apple/App/OpenEdition`); if an update of
iOS takes them away, the lists go on working without these extras. With `--app-store` the **App Store edition** is built,
without that code; `Tools/check-app-store.sh` proves it.

## What is where

| Folder | |
|---|---|
| `Core/` | the engine in Rust: IMAP, SMTP, JMAP, Exchange, Microsoft Graph, CalDAV, CardDAV, the local database |
| `Apple/App/` | the app in SwiftUI |
| `Apple/WidgetsExtension/`, `Apple/NotifyExtension/`, `Apple/ShareExtension/` | widgets and islands; the extension that opens sealed notifications; "Share" from other apps into a letter or a note |
| `Server/gryonixmailpushd/` | the push server you can run yourself |
| `Tools/` | building and testing |

## Tests

```sh
(cd Core && cargo test)
(cd Server/gryonixmailpushd && cargo test)
Tools/test-app.sh                 # taps the app through in the simulator, with made-up mail
```

## Take part

Bug reports, ideas and pull requests are welcome: [CONTRIBUTING.md](CONTRIBUTING.md).
Report a security problem privately, as [SECURITY.md](SECURITY.md) says.

## License

Copyright © 2026 Danyil Grypak. You may use, change and pass on this code under the [GNU General Public License](LICENSE),
version 3 or, at your option, any later version. What you pass on has to stay under the same license, with its source.
There is no warranty. The libraries it is built with are listed in [THIRD-PARTY.md](THIRD-PARTY.md).

The license covers the code, not the names "gryonix" and "gryonixMail" or the icon: give a version you publish its own
name and icon.
