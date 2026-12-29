# Building with your own Apple account

The Mac and the simulator need no account; see the [README](../README.md). An iPhone or iPad takes only an app signed
by a team, under an app ID that belongs to that team.

1. Give the app your own ID. This changes the ID in every file that names it, sets your team and turns the public push
   address off, which cannot reach an app signed by somebody else:

   ```sh
   Tools/own-app-id.sh org.example.mail ABCDE12345
   ```

   `ABCDE12345` is your Team ID (developer.apple.com → Membership).
2. Build the engine and the project:

   ```sh
   Tools/build-core.sh --ios
   xcodegen generate --spec Apple/project.yml --project Apple
   open Apple/gryonixMail.xcodeproj
   ```

3. In Xcode choose your iPhone and press Run.

The app uses iCloud, push, a shared keychain group and time-sensitive notifications. Apple gives these only to a paid
developer account. To be offered as the default mail app
the ID also needs a right that Apple grants on request (see `Apple/Resources/gryonixMail-iOS.entitlements`).

Microsoft sign-in needs a Client ID of your own: [microsoft-sign-in.md](microsoft-sign-in.md).
