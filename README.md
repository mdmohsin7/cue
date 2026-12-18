# Cue

Hold the button on your Pebble Index 01, speak, and release. Cue saves the recording and transcript in Notebook. With the Cue keyboard selected, you can dictate into a text field on your phone. Pair the Mac app and the same ring can dictate into the editor you’re using on your Mac.

This repository contains all three Cue apps. Pair the ring with **one phone** over Bluetooth. The phone handles recording transfer and transcription. The Mac receives text from the phone over your local network. Cue is an independent fork of the [Pebble mobile app](https://github.com/coredevices/mobileapp).

## Try it with your ring

1. Build Cue for your iPhone or Android phone using the instructions below. If your ring is paired to another phone, sync any recordings you want to keep before pairing again.
2. On the home screen, tap **Index 01 → Scan for ring**, wake the ring with its button, and select it.
3. In **Settings → Transcription**, under **On this iPhone**, choose **Apple Speech** on a supported iPhone and allow Speech Recognition, or choose **Cactus Whistle**. On Android, choose **Cactus Whistle** under **On this phone**. The bundled Cactus Whistle model transcribes English on the phone without an API key or model download. For server transcription, sign in and select **Cue Cloud**. The same option uses your own backend when you sign in to a self-hosted server.
4. Hold the ring button, say a sentence, and release. Open the new Notebook entry to read the text or play the audio.

On either phone, tap **Try dictation** after your first transcribed note, or open **Settings → Universal dictation** later. Choose the phone option to try the Cue keyboard in a real text field, or **On my Mac** to set up the Mac app and dictate into an editor.

For **Mac dictation**, run Cue on the Mac and click **+** beside Phones. On the phone, open **Settings → Mac connection → Scan Mac code** and scan the QR code while both devices are on the same local network. On iPhone, **Check connection** shows when the Mac answers. When signed out, **Notes** on the Mac can display entries from a paired iPhone over your local network. Open Cue on the iPhone to catch up. The Mac receives dictation as text.

To insert dictation into another app, enable **Auto-insert text** in Cue’s Mac menu bar menu, grant Accessibility access, then click into a text field and dictate. To edit a passage, sign in on the Mac, select the text, hold the ring, and say “Make this shorter” or “Translate this into French.” Cue sends the selected passage and instruction to your configured server. If the selection changes while the edit is processing, choose **Copy** to use the result. Turn off **Voice edits with my server** in the Mac menu for literal dictation only.

To **save for later**, sign in on the Mac and enable **Mac ring controls** on the paired phone. With Save for later as the only action, double-tap the ring to save the current page or window to Notes. Cue saves the selected passage when the app exposes it through Accessibility. With no selection it captures the front window as an image. Enable Screen Recording during Mac setup or later in **Ring controls → Save for later**. New screenshots sync privately with your account. Open the note on Mac, iPhone or Android to view the image. Your server sends the screenshot to its configured vision model so Search and Recall can find details in it. If you ask about a detail missing from the description, Recall can reopen the image and answer with a link to the capture. Ask “What did I just save?” to recall the capture you were looking at. The ring can use the time you started the question even when its audio arrives later. If the image is still uploading, Cue tells you. Each screenshot retries separately on the Mac. Earlier Mac-only screenshots stay local. For apps with multiple actions, double-tap to open the picker, tap once to cycle, and double-tap to run the highlighted action. To run a favorite directly, choose **Assign to triple-tap** in its action menu. To annotate the capture, start holding the ring within 12 seconds and speak.

For **webhooks**, add an HTTPS endpoint in **Settings → Webhook**. Click once, then hold the ring to send a transcript, or open a note and choose **Send to webhook**. If your receiver handles progress events, enable [Live ring status](SETUP.md#live-ring-status) for clicks and recording updates.

The ring-to-Mac flow has been tested with an iPhone XR and a Nothing Phone (2). Both phones also transcribed saved ring recordings with Whistle.

## Account sync and personal vocabulary

Use Google on iPhone, Android, or Mac, or Sign in with Apple on a configured iPhone or Mac. During setup you can choose **Continue without an account** to use the local notebook and dictation. You can sign in later from **Settings → Account** on iPhone or Android, or **Sign in** on Mac. Signing in brings existing phone notes into your notebook and keeps new notes, edits and deletions in sync automatically. Sign in with the same account on your other devices. For your own [Cue backend](server/README.md), choose **Use a self-hosted server** on each device before signing in. You can create, edit and delete notes on the Mac. Notebook sync sends text and timestamps. Selecting Cue Cloud also uploads recordings to your signed-in server for transcription.

When you correct a word or short phrase in a note, select **Remember** before saving. Future ring dictation uses your spelling across transcription providers, including dictation sent to the Mac. When signed in, saved spellings follow the same account. On either phone, open **Settings → Transcription → Personal vocabulary** to forget a replacement.

If a recording needs another transcription attempt, tap **Recording saved · Retry** in Notes on the recording phone. A note that needs an answer shows its question in the list.

## Chat, lists, and reminders

Open **Chat** on a signed-in device. The ring and the app share one conversation for your account. Ask about a saved detail, open its source, then ask a follow-up in the same chat. On the phone’s ring page, assign the **Click, then hold** gesture to the chat/Recall action. A normal dictation into a text field still types your words. To keep an answer and its sources, tap **Save as note** beneath the reply on iPhone. On Android, long-press the reply. On Mac, open the **•••** menu beside the reply and choose **Save as note**.

- Under **Settings → Transcription**, choose **Cue Cloud** to send ring audio to the signed-in server. One upload transcribes the recording, applies your vocabulary, and checks a notebook capture for reminders and list items. A sentence such as “The samples look good. Remind me to email Eric at five thirty” saves the whole note. The model uses the activity and your local time to infer AM or PM. Its confirmation includes the scheduled time. Dictation into an active editor stays literal.
- Choosing an on-device provider keeps speech recognition on the phone. **Check notes on my server** optionally analyzes the synced transcript. When it is off, notebook captures use local transcription only.
- Open the original note on iPhone, Android, or Mac to see the items it created. Select a reminder’s time to reschedule it, or check off a list item. If processing fails, **Retry** runs it again using the saved transcript.
- To schedule an event, speak in Notebook or Chat on your phone. For example, say “Add lunch with Ana to my calendar tomorrow from noon to one” or “明日の午後3時から4時まで歯医者の予定をカレンダーに入れて.” Tap **Connect Calendar** during phone setup, or enable **Calendar** in Cue Settings later. Cue adds the event to the phone’s calendar and confirms it in the note or conversation. In Chat, you can answer a follow-up such as “What time?” with the ring or keyboard. Calendar requests use hosted capture analysis and work in the languages supported by your transcriber and model. A timed event without a duration defaults to one hour. To move the event you just saved, say “Actually, make that two” in Chat on the same phone. On iPhone, moving an existing event needs full Calendar access.
- In **Lists**, choose **+** to create a list. You can leave it empty or enter one item per line. Use **+** inside a list to add an item. Open an item by its title to rename, move, or delete it. Use its checkbox to mark it complete. Open the list’s actions to rename or archive it. Under **Archived lists**, choose **Restore** to bring back the items and their checkmarks.
- In a synced note’s actions menu, choose **Remind me** or **Add to list**. Select a passage first to use that text. The saved item links back to the original note.
- **Reminders** groups open items by due date. Select a reminder’s title to change its wording or time. From the notification, choose **Done** or **In 15 minutes**. Allow notifications on the device where you want the alert.
- For a checklist, say “Make a checklist for the demo: ring, charger, tripod.” Cue adds three checkable items under **Demo** and confirms the count. Say “Undo that checklist” in Chat to remove the items Cue just added. A checklist with no topic uses **Checklist**. Simply mentioning several things in a note leaves the note as spoken.
- You can also say “Add coffee and rice to my shopping list” or “Remind me tomorrow at 9 AM to send the invoice.” Chat uses the requesting device’s time zone and links its confirmation to the saved item.
- Search the library for a word such as “tripod” to see matching notes, list items, and reminders. Choose a result to open it. Screenshot matches include a thumbnail and the matching phrase.
- Open a synced note and choose **Summarize**. Its summary follows the note across devices. After editing the note, choose **Update summary** to regenerate it.
- For ring replies, open **Settings → Replies & notifications** on your phone. On iPhone, confirm your Bluetooth earbuds there. When a paired Mac editor has focus, its preview lets you copy or insert a reply. Click the ring once within 30 seconds to insert into the same field.

Reminders are scheduled by each device after it receives the list. A reminder already scheduled locally can fire offline. A device that has been offline must reconnect and sync to receive new reminders or cancellations from another device.

Hosted Chat sends the question, relevant notebook excerpts, recent conversation context, and relevant list information to the configured model. Summarizing sends the selected note text. Ring audio is handled by the transcription provider you choose. Self-hosted deployments can choose their own [chat and embedding models](server/README.md).

### Ring media controls

In **Your ring → Gestures**, enable **Media controls** on Android or **Apple Music controls** on iPhone. On iPhone, allow Media & Apple Music access and start a track in Music. Tap once to pause or resume. With phone media available, double-click skips a track when the Mac is asleep, disconnected, or has had no keyboard, mouse, or scroll input for one minute. While you’re using the Mac, double-click runs its usual ring action. In an open Mac picker, tap to cycle and double-click to run.

Enable **Prefer Mac for double-click** to keep double-click assigned to an awake, connected Mac while reading or watching without touching the keyboard. Update Cue on both devices for activity-based switching.

## Ring firmware

**Firmware updates are optional.** You can record notes and dictate with the Pebble firmware that came with your Index 01. The experimental Cue click patch lets the ring broadcast its final click count, so compatible app builds can respond sooner in the Mac action picker.

On iPhone or Android, open **Your ring → Check for firmware update** to see whether your server offers a newer version for your ring. Checking only shows what’s available. If you choose **Install firmware update**, keep the ring near your phone until it finishes. The updater only installs newer versions, so it can’t take a ring from Cue 3.87 back to Pebble 3.86. Self-hosters can [configure the firmware catalog](server/README.md#ring-firmware-catalog).

## Build from source

Run the commands from the repository root. The mobile builds use JDK 17 and the Android SDK. Set `JAVA_HOME` to JDK 17 and configure the SDK through `ANDROID_HOME` or a root `local.properties` containing `sdk.dir=/absolute/path/to/your/Android/sdk`. The shared Pebble mobile services initialize Firebase at startup. Both mobile builds run with the supplied placeholder configs. You can pair, record, and dictate without creating a Firebase project.

### Android

In Android SDK Manager, install SDK Platform 37, NDK (Side by side) 28.2.13676358, and CMake 3.22.1. An untagged checkout builds a debug APK with version `1.0.0`. For a release build, fetch the repository’s numeric version tags with `git fetch --tags`.

```sh
cp -n androidApp/src/google-services-dummy.json androidApp/src/google-services.json
./gradlew :androidApp:assembleDebug
```

The default Android application ID is `app.jotring.mobile`. To update an existing development install, set `jotringApplicationId` in your ignored `local.properties` and use a local Google services JSON with that package name.

The debug APK is written to `androidApp/build/outputs/apk/debug/androidApp-debug.apk`. To install it on a USB-connected Android phone with debugging enabled, run `./gradlew :androidApp:installDebug`. The bundled Whistle recognizer targets ARM64 phones.

### iOS

On a Mac, install Xcode with the iOS platform and CocoaPods in addition to the mobile prerequisites above.

```sh
cp -n iosApp/iosApp/GoogleService-Info-dummy.plist iosApp/iosApp/GoogleService-Info.plist
./gradlew podInstall
open iosApp/iosApp.xcworkspace
```

For device signing, create `iosApp/Configuration/Signing.local.xcconfig` (Git ignores it) and use a bundle ID available to your team:

```xcconfig
JOTRING_TEAM_ID = YOUR_TEAM_ID
JOTRING_APP_ID = com.example.jotring
```

Both targets inherit the signing team. The keyboard appends `.keyboard` to the phone ID. Enable the same App Group, `group.<your-bundle-id>.dictation`, on both targets so the keyboard can receive transcripts. The host also declares HealthKit. Select the **iosApp** scheme and run it on a physical iPhone to pair the ring.

### macOS

Open `apple/Jotring.xcodeproj` in Xcode, select the **Jotring** scheme and **My Mac**, then run. The Mac target requires macOS 13 or later. To build it from Terminal:

```sh
xcodebuild -project apple/Jotring.xcodeproj -scheme Jotring -configuration Debug -destination 'platform=macOS' build
```

The default Mac bundle ID is `app.jotring.mac`. An existing development install can keep its identity by setting `JOTRING_MAC_APP_ID` in the same local xcconfig. Pair the Mac with the phone that holds the ring connection.

## Where the code lives

| Component | Source |
| --- | --- |
| iPhone app | [SwiftUI notebook, settings, and phone-to-Mac delivery](iosApp/iosApp), [Kotlin ring-service bridge](composeApp/src/iosMain/kotlin/coredevices/coreapp/MainViewController.kt) |
| Android app | [App and manifest](androidApp), [Notebook, keyboard, and Mac connection](experimental/src/androidMain/kotlin/coredevices/jotring) |
| Mac app | [Notebook, Chat, lists, pairing, and text insertion](apple/Mac) |
| Backend | [Convex functions, Better Auth, self-host setup and Recall models](server/README.md) |
| Apple keyboard and pairing protocol | [Keyboard extension](apple/Keyboard), [shared code](apple/Shared) |
| Ring and webhooks | [Index device support](libindex), [webhook delivery](experimental/src/commonMain/kotlin/coredevices/jotring) |
| Offline transcription | [Whistle runtime, model, licenses, and checksums](cactus-native/whistle/README.md) |

## Feedback

Open an issue in the Cue repository. Include your device and OS, the transcription provider you selected, and where you expected the text to appear. For changes intended for Pebble upstream, see its [contribution guidelines](https://developer.repebble.com/mobile-app/contributing/).

## Attribution and licensing

Cue builds on Core Devices’ Pebble mobile app. Pebble and Index 01 identify the hardware this project supports. Core Devices asks forks to use “Pebble” in product names only when referring to its hardware. The original Core Devices licensing notice follows. [GPLv3](LICENSE) · [Core Devices commercial license](LICENSE-COMMERCIAL) · [Core Devices licensing statement](https://ericmigi.notion.site/Core-Devices-Software-Licensing-1c0fbb55ea8480f88d27ccf20fcb84a8)

Copyright 2026 Core Devices LLC

This software is dual-licensed by Core Devices LLC. It can be used either:
  
(1) for free under the terms of the GNU GPLv3; OR
  
(2) under the terms of a paid-for Core Devices Commercial License agreement between you and Core Devices (the terms of which may vary depending on what you and Core Devices have agreed to).

Unless required by applicable law or agreed to in writing, software distributed under the Licenses is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied. See the Licenses for the specific language governing permissions and limitations under the Licenses.

Additional Permissions For Submission to Apple App Store: Provided that you are otherwise in compliance with the GPLv3 for each covered work you convey (including without limitation making the Corresponding Source available in compliance with Section 6 of the GPLv3), Core Devices also grants you the additional permission to convey through the Apple App Store non-source executable versions of the Program as incorporated into each applicable covered work as Executable Versions only under the Mozilla Public License version 2.0 (https://www.mozilla.org/en-US/MPL/2.0/).
