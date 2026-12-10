# Notes for the Google Play reviewer (App access › instructions)

No login is needed for the core app. Messages++ is a messaging app (default SMS handler) that also sends
personalised messages to groups. An optional Contacts++ account (our own service) adds chats, backup, the web
app and texting from a Contacts++ number (step 8).

1. Open the app and follow setup: make it the **default messaging app** (Android asks), then allow
   Notifications, Alarms & reminders, Battery and Contacts.
2. **Messages tab:** your existing conversations. Send yourself a text from another phone: a notification
   appears with Reply and Mark as read. Tap **New message** to write to anyone.
3. **Contacts tab:** tap **Use phone contacts** to see the phone's contacts. Long-press one › Add to group ›
   New group "Test".
4. **Campaigns tab › New campaign:** name, Send by "Text (SMS)", message "Hello {first_name}", choose the group
   "Test", Save and review, then **Send**. The message appears in that person's conversation.
5. **Scheduling:** on the campaign, Schedule… › Repeat weekly, choose today and a time 2–3 minutes ahead, Save.
   Close the app; at that time it sends and a notification shows the result.
6. **Email (optional):** Settings › Email needs the reviewer's own Mailgun account or Gmail, so it is not
   required to review the app.
7. **Comeriver Pro** (Settings › Comeriver Pro) is optional: the free app is fully usable. Pro removes the
   "Sent via messages.comeriver.com" line from campaign messages and lifts the free limits (5 saved campaigns,
   1 schedule, 50 emails a day) and adds automatic birthday wishes. Personal messages never carry the line.

8. **Contacts++ account (optional):** Settings › Contacts++ account › Continue with Contacts++ › country
   Nigeria (+234), number 8030000000, and the fixed code given in the login details. No SMS is sent. Signed in:
   Messages › Chats, Settings › Backup and sync, and Settings › Send settings › "Text from your Contacts++
   number". That number and its call credit are sold only in the Contacts++ app with Google Play Billing:
   "Get a number" and "Add in Contacts++" open the Contacts++ app (or its Play page). Texts from that number go
   through our server, not the SIM or the SMS permission, and always show the cost first and need a tap on Send.
   Account deletion: Settings › Contacts++ account › Delete account, or https://contacts.comeriver.com/delete-account.

Standard SMS charges apply to messages sent from the test device's SIM.
