# Jotring

An iPhone and Android companion for the Pebble Index 01, with a Mac dictation receiver. This is a local fork of the open-source Pebble app at f324f3fd08fcc217d5a9d89c81a8fb59cbfbb7cc. The iPhone app pairs directly with the ring, collects audio over Bluetooth using Pebble’s Haversine integration, and transcribes ring recordings in English on the phone with Apple Speech or Whistle or through your signed-in Jotring server. Webhooks are optional.

## Try it

1. Build the iPhone host using the repository’s [iOS prerequisites](README.md#ios). Keep the checked-in app-group entitlements so the host and keyboard can share transcripts. The device deployment target is iOS 15.6 or later. Set your team and bundle ID in the local signing file described in the README. Provision the matching App Group on the host and keyboard and HealthKit on the host. Use a physical device for BLE.
2. On the home screen, tap **Index 01**. Wake the ring with its button, tap **Scan for ring**, then select it. When switching phones, sync any recordings you want to keep before pairing again. **Your ring** shows hardware details as they become available. Tap **Bluetooth signal** while the ring is awake to check reception. If new recordings stop appearing, tap **Restart recording sync**. To unpair, tap **Forget this ring**. If iOS still lists the ring under **Settings → Bluetooth**, choose **Forget This Device** there too.
3. In **Settings → Transcription → On this iPhone**, choose **Apple Speech** and allow Speech Recognition, or select **Cactus Whistle** for its bundled English model. For server transcription, sign in and choose **Jotring Cloud**. Each recording appears in your notebook once the audio is saved. Open the entry to play it, read the transcript when it arrives, or edit the text.
4. In iPhone Settings → General → Keyboard → Keyboards, add Jotring and allow Full Access to share text with its host. Select it in a text field with the globe key. New transcripts can insert while the field remains active. Type directly on the English QWERTY layout. The strip shows when the ring is recording or transcribing. If you move to another field, tap **Insert** to place a recent pending dictation at the new cursor. The clock opens the full list of pending dictations. Secure fields use Apple's keyboard.
5. Open Jotring on the Mac and choose **Pair phone…**. On iPhone, open **Settings → Mac connection → Scan Mac code**. Scan the two-minute, single-use code on the same local network and allow camera and Local Network access when prompted. The apps keep the pairing credential in Keychain. Bonjour resolves the paired Mac’s current address on each connection. An existing manual pairing migrates automatically and retires the old IP address once Bonjour authentication succeeds. While Jotring is running and the paired iPhone is reachable, the Jotring window and Mac menu bar show **Recording on ring** during a hold and **Transcribing…** while the phone processes the audio. The menu bar indicator clears when dictation finishes or the connection times out. Enable automatic insertion and grant macOS Accessibility access so the Mac can offer its focused editable field. If a field rejects insertion, use Copy. Automatic Mac insertion invokes the editor’s Paste command. Jotring temporarily stages the phrase on the clipboard and restores the previous items if the clipboard is still unchanged.
6. Hold the ring in an editable iPhone field, speak, and release. Click into a Mac editor and use the same hold for the next recording. Verify each arrives once at its chosen destination. Repeat with the phone locked, and with the Mac offline followed by retry. These tests require real hardware.

On iPhone, **Settings → Mac connection → Forget Mac** removes the saved pairing, including when the Mac is offline. To switch directly, choose **Pair a different Mac** and scan the new Mac’s code. The Mac’s Phones menu shows devices currently in contact. Forgetting an online Mac removes this iPhone from that list. If the link drops, the phone ages out after about 40 seconds. Previously synced entries stay on the old Mac.

## Android

Build with JDK 17 and the Android SDK using `./gradlew :androidApp:assembleDebug`. For a clean checkout, copy `androidApp/src/google-services-dummy.json` to `androidApp/src/google-services.json` first. The package ID is `app.jotring.mobile`. On a fresh install, Jotring guides you through pairing, transcription, and your first note. **Skip for now** opens the journal. You can reopen the guide in **Settings → Ring setup**. Jotring can be installed alongside the Pebble app.

1. Open **Index 01 → Scan for ring**, allow Nearby devices, then choose your ring. Pairing can clear recordings still on the ring. Sync them on the currently paired phone first. If Android already remembers the ring, Jotring can reuse the bond. Open **Index 01 → Previously paired ring? → Use existing pairing** if needed. To start over, choose **Forget this ring**, confirm in Jotring or Android Bluetooth settings, then return and scan.
2. Open **Settings → Transcription** and select **Cactus Whistle** under **On this phone** for offline transcription, or sign in and choose **Jotring Cloud** to use your server. Notes and queued recordings are kept in app-private storage.
3. In **Settings → Keyboard**, enable Jotring in Android’s input methods and choose it in an editor. Use the letter keys, saved phrases, or ring dictation. The IME checks the active field before automatically inserting a transcript. Open **Settings → Universal dictation** to practice on the phone or a paired Mac.
4. To use a Mac, choose **Pair phone** in Jotring on the Mac, then **Settings → Mac connection → Scan Mac code** on Android. Photograph the code or choose its image. Both devices use the same local network.

Index 01 recording and Mac dictation have been tested with an iPhone XR and a Nothing Phone (2). Both phones also transcribed saved ring audio with Whistle. Android emulator checks cover note creation and search, typing and saved phrases, QR pairing, and encrypted delivery to a test Mac.

## Speak to your personal agent

Open **Settings → Agent accounts** on the phone paired to the ring. Choose Grok Bot, Claude, ChatGPT or Muse, review the plugin’s permissions, and sign in through its settings. For Grok Bot, select your default bot. Return to Agent accounts and check **Address by name**. Use the same screen to manage sign-in or turn voice addressing off.

While capturing a note, hold the ring and say “Grok Bot, check the build” or “Ask Claude to draft a reply.” Jotring sends the request to the named account and stores the plugin’s response on the note. Ring recordings destined for a text field still type into that field. Ordinary notes mentioning an agent stay in the notebook.

Grok Bot exposes its latest reply. Jotring checks for a new reply after sending and labels it as the latest from that bot. For longer tasks, say “Grok Bot, read your latest reply.” Claude and Muse return delivery confirmations. ChatGPT can return a preview. Full answers for these destinations are available in the selected agent conversation. Headphone playback follows Jotring’s spoken-reply settings. Provider sign-ins can expire.

## Send transcripts to a webhook

On iOS or Android, open **Settings → Webhook**, paste your HTTPS URL, add a bearer token if the receiver requires one, and tap **Save webhook**. The phone posts JSON such as `{"text":"Add tea to my shopping list"}` directly to your endpoint. It includes an `Idempotency-Key` header so your receiver can recognize duplicate deliveries. An HTTP 2xx response confirms receipt.

Click once, then immediately hold the ring while speaking. The transcript is saved in Notebook and sent to your endpoint when **Your ring → Click, then hold → Send to webhook** is on. Switch it off for manual delivery only. To review a transcript before sending, open the note and tap **Send to webhook**. If delivery is unconfirmed, check your receiver before retrying.

If Grok Bot is installed and signed in on your phone, open a note and choose **Draft in Grok Bot**. It opens your primary bot with up to 1,000 characters ready for you to review and send. Grok Bot requires an empty composer and a primary bot. [Grok Bot deep links](https://docs.x.ai/grok-bot/deep-links)

### Optional webhook recipes

- **Grok Bot**. On desktop, ask your bot to create a webhook-triggered routine that acts on the request in the JSON field `text`. Open the routine, copy **POST to** into the Jotring webhook URL and **key** into the bearer token field. Once a request is accepted, the bot runs it and posts the result in its own chat. [Grok Bot webhook instructions](https://docs.x.ai/grok-bot/skills-routines-and-automations#webhooks)
- **Claude Code**. Add an API trigger to a cloud routine and paste its generated trigger URL and bearer token into Jotring. Tell the routine how to handle the incoming text, for example “Review the issue described in the incoming payload.” Each accepted trigger starts a new Claude Code session. Tap **Open Claude Code session** in the originating Jotring note to read the response or follow up. [Claude Code API triggers](https://code.claude.com/docs/en/routines#add-an-api-trigger)


## Compare transcription on your ring

Both phones offer **Jotring Cloud** for hosted or self-hosted transcription. Choose **Use a self-hosted server** during sign-in to use your own backend. The [server configuration](server/README.md#conversation-checklists-and-reminders) covers speech providers and the reasoning model. To transcribe a saved clip again, open its note and tap **Transcribe again**.

## Delivery behavior

The app saves pending transcripts locally. Mac transfers use ChaCha20-Poly1305 with a 256-bit shared pairing key and an encrypted acknowledgement tied to the recording ID. Retries keep that ID, and the receiver remembers recent deliveries. Mac receipts expire after two days; the sender accepts delivery for one day. Stale or failed Mac dictations can be reviewed, copied, or discarded on the phone. Protect the pairing key like a password. Pairing credentials are stored in Keychain. Settings and pending text are stored in the local app containers.

The keyboard and Mac keep a two-minute history of focus and activity. The phone asks the Mac for its candidate at the recording timestamp, then compares it with the Jotring keyboard. The most recent activity wins, with the iPhone winning close ties. Update both apps together and use automatic date and time on both devices. The focus query contains no transcript. The chosen Mac is bound to the saved window, field and caret token. Old, ambiguous or unclaimed dictation is offered for manual insertion in the iPhone keyboard. Visibility is sampled, so rapid focus changes between samples or clocks that disagree can affect routing. Secure fields and apps that reject custom keyboards or Accessibility insertion cannot accept automatic dictation.

## Build the Mac receiver

Open `apple/Jotring.xcodeproj` or build its Jotring scheme. Run the local authenticated-transfer and saved-page checks from the repository root. Each uses a temporary preferences domain and a loopback receiver.

```sh
for check in Transfer SavedPageFlow; do
  swiftc -D JOTRING_MAC_CHECK apple/Shared/*.swift apple/Mac/*.swift "apple/Tests/$check.swift" -o "/tmp/jotring-$check" && "/tmp/jotring-$check" || exit 1
done
```


Upstream pairing and transfers are in `libindex` and `experimental`. The custom iOS route enters at `RecordingProcessingQueue.handleRecording` for ring-originated recordings. The phone microphone workflow is unaffected.

## Verify account sync and Recall

With a configured hosted build, sign in with the same account on both devices and open Notes. For self-hosting, follow [the server setup](server/README.md), then choose **Use a self-hosted server** and enter the same HTTP actions address on each device. For a physical phone, use a reachable HTTPS origin. A loopback address on the phone points to the phone itself.

On macOS, the following check exercises the account mirror without touching your notebook or Keychain. For sync, deletion, Recall, account isolation and sign-out, prepare a disposable local deployment as described in the [server tests](server/README.md#test), then pipe its synthetic sessions into the test.

```sh
swiftc -D JOTRING_MAC_CHECK apple/Shared/*.swift apple/Mac/*.swift apple/Tests/AccountSync.swift -o /tmp/jotring-account-check
/tmp/jotring-account-check
(cd server && export JOTRING_TEST_URL=http://127.0.0.1:3211 && node tests/mac-sessions.mjs | /tmp/jotring-account-check)
```

For the iPhone notebook, run the isolated archive and merge checks on macOS:

```sh
swiftc apple/Shared/Envelope.swift iosApp/iosApp/AccountAPI.swift iosApp/iosApp/CloudNotebook.swift iosApp/iosApp/Notebook.swift iosApp/Tests/CloudNotebookSync.swift -o /tmp/jotring-ios-sync
/tmp/jotring-ios-sync
```

On iPhone and Android, **Settings → Recent dictations** keeps recordings directed to a phone keyboard or a Mac text field. These recordings stay in the phone’s history. Ordinary captures with no active text field go to Notes and can sync to your notebook.

The Mac keeps the 50 most recent Mac dictations under **Recent dictations** in the Jotring menu bar menu. If the cursor moves before insertion, open that history to copy the words. During Mac practice, the phone confirms insertion when the editor lets Jotring verify the text. Otherwise, the phone reports delivery or shows where to recover the words.


### App shortcuts and Claude Code approvals on Mac

Pair your phone, then enable **Mac ring controls** on the phone’s ring page. Open **Ring controls** on the Mac, choose an application, and select a built-in action or record the keys you normally press in that app. For example, choose Safari → New tab. Keyboard actions require macOS Accessibility permission. You can also choose an existing Apple Shortcut.

Save for later is available in every Mac app. With a single action, double-tap runs it immediately. With multiple actions, double-tap opens the picker at the first action. Each single tap advances the highlight and wraps back to the first action. Double-tap runs the highlighted action. The phone maps the confirmed Index button sequence to one command. On an XR build with final-click broadcasts enabled for compatible firmware, the picker opens, cycles, and runs built-in navigation actions as soon as the phone relays the result. Jotring matches later transfers by their collection number. Screen capture, Build project, scripts, custom keyboard shortcuts, Apple Shortcuts, and agent approvals use the bonded transfer to verify the gesture. Sequences longer than three clicks have no assigned action. The picker closes after ten seconds of inactivity or when you switch apps. Under **Ring controls**, use an action’s menu to choose **Make first action** or **Assign to triple-tap**. A triple-tap runs that action directly. You can also click the floating tab to choose an action with the mouse. Toggle **Show edge control** in Ring controls to hide the tab.

For a custom action, choose **Custom script**, name it and write AppleScript or describe the action and choose **Draft with Claude**. Drafting uses the signed-in Claude Code CLI on this Mac and sends the selected bundle ID and your description to Claude. Review the editable script, then save. Jotring stores it locally and runs it when you invoke that action. macOS may request Automation permission for the target app. The scripts you save run with your macOS user permissions.

The phone reserves double and triple clicks while this setting is on. Hold still dictates. A single tap advances an open action picker. Outside the picker, a single tap can confirm a Recall insertion.

For permission requests, enable **Show Claude Code permission requests** on the Mac and choose **Copy hook settings**. Merge the copied `hooks.PermissionRequest` entry into `~/.claude/settings.json` or your project’s `.claude/settings.local.json`. Start a new Claude Code session and review the hook in `/hooks`. Keep Jotring in its installed location, or copy the settings again after moving it. The adapter uses Python 3 on your Mac.

When Claude Code requests permission, Jotring shows the tool, working directory and arguments. Triple-click to allow this call once or double-click to deny. Choose **Use Claude prompt** to decide in the terminal. If Jotring is unavailable, another request is already open, or 40 seconds elapse, the hook leaves the decision to Claude Code. The hook only handles interactive sessions that emit the PermissionRequest event.
