# Sign in with Microsoft

Outlook and Microsoft 365 need a Client ID, registered free of charge by whoever builds the app.

1. portal.azure.com → Microsoft Entra ID → App registrations → New registration. Account types: any Entra ID tenant and
   personal Microsoft accounts.
2. Redirect URI, platform "Mobile and desktop applications": `msauth.<your app ID>://auth`.
3. Authentication → Allow public client flows: Yes.
4. API permissions, all delegated, with `offline_access`, `openid`, `email` and `profile`:
   - IMAP and SMTP: Office 365 Exchange Online → `IMAP.AccessAsUser.All`, `SMTP.Send`
   - Microsoft 365 through Graph: `Mail.ReadWrite`, `Mail.Send`
   - calendar, To Do and contacts: `Calendars.ReadWrite`, `Tasks.ReadWrite`, `Contacts.ReadWrite`
5. Type the Client ID into the app when it asks for it, or put it into `GMMicrosoftClientID` in `Apple/project.yml`.

A company may have to allow the app for its mailboxes first. Gmail does not use this: it is signed in to with an app password.
