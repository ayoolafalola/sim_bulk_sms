# Data safety form (answers)

Basis: the app has no analytics, ads or crash-reporting SDK. Without an account, contacts, campaigns, messages
and send history stay on the phone (the app's database and Android's own message store); only campaign emails
leave it. With the **optional Contacts++ account** (our own service, Comeriver Limited), the features the user
turns on send data to Contacts++. Matches the privacy policy (site/privacy) and the iOS App Privacy answers
(docs/IOS_RELEASE.md §4). Re-check these answers whenever you add an SDK, a server feature or a data type.

**Does your app collect or share any of the required user data types?** Yes.
**Is all user data encrypted in transit?** Yes (HTTPS only; the app refuses non-https email APIs).
**Do you provide a way for users to request that their data is deleted?** Yes:
in the app (Settings › Contacts++ account › Delete account) and on the web at
https://contacts.comeriver.com/delete-account (Play's "delete account URL"). Without an account, data is on the
device: delete it in the app or by clearing the app's storage.
**Independent security review:** No.

## Collected (none of it is shared with third parties; none is used for ads or tracking)

| Data type | Why it leaves the phone | Optional? | Ephemeral? | Purpose |
|---|---|---|---|---|
| Personal info › **Name** | Contacts++ account profile; campaign email recipients' names (to the user's email service) | Optional | No | App functionality, Account management |
| Personal info › **Email address** | Contacts++ account; campaign email recipients (to the user's email service) | Optional | No | App functionality, Account management |
| Personal info › **Phone number** | Contacts++ account sign-in; numbers the user texts are checked for chats; recipients of texts from a Contacts++ number | Optional | No | App functionality, Account management |
| Personal info › **User IDs** | Contacts++ account id | Optional | No | App functionality, Account management |
| Messages › **SMS or MMS** | Backup and sync (last 90 days of texts, when turned on); texts sent from a Contacts++ number and their replies | Optional | No | App functionality |
| Messages › **Other in-app messages** | Contacts++ chats; texts written at messages.comeriver.com; campaign email subject/text (to the user's email service) | Optional | No | App functionality |
| Contacts › **Contacts** | Backup and sync (when turned on) | Optional | No | App functionality |
| Device or other IDs › **Device or other IDs** | Firebase Cloud Messaging push token, so chats and web sends reach the phone | Optional | No | App functionality |

Notes for the form:
- "Shared": **No** for all. Contacts++ is our own service (same company). The email service and the phone-network
  provider that carries Contacts++ number texts act for us / the user to deliver the message the user asked to
  send, which Play counts as a service provider or user-initiated transfer, not sharing.
- **Optional** for all: the app is fully usable without an account and without email.

## Not collected

- **Financial info:** Comeriver Pro is bought through Google Play Billing; the app only asks Play whether a
  subscription is active. Contacts++ call credit is bought in the Contacts++ app, never in Messages++.
- **SMS read from the phone's store** without Backup and sync: never uploaded.
- **App activity, location, health, photos, files, audio, calendar, web history, app info and performance:** not
  collected.
