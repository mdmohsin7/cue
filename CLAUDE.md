# Working on Jotring

Jotring pairs a Pebble Index 01 with one phone. The phone receives the ring audio, transcribes it, and can send text to a paired Mac over the local network.

## Where to make a change

| Component | Entry point and responsibilities |
| --- | --- |
| iPhone | [iOSApp.swift](iosApp/iosApp/iOSApp.swift) launches a SwiftUI app. [ContentView.swift](iosApp/iosApp/ContentView.swift) displays the notebook and connects the native ring controls to Kotlin. The host, settings, and transcription providers live in the same directory. |
| iPhone keyboard | [apple/Keyboard](apple/Keyboard) is a UIKit extension built by the iOS workspace. The host and keyboard exchange dictation state through their shared App Group. |
| Android | [MainActivity.kt](composeApp/src/androidMain/kotlin/coredevices/coreapp/MainActivity.kt) opens the Compose notebook. The [Jotring Android sources](experimental/src/androidMain/kotlin/coredevices/jotring) contain its screens, input method, and phone-to-Mac delivery. The application manifest and APK build belong to [androidApp](androidApp). |
| Shared mobile code | [libindex](libindex) and [experimental](experimental) handle ring communication and recording transfers. [composeApp](composeApp) integrates the shared services and builds the ComposeApp framework that the iPhone host imports through CocoaPods. |
| Mac | [apple/Mac](apple/Mac) contains the SwiftUI receiver, pairing, notebook, and focused-field insertion. Its [Xcode project](apple/Jotring.xcodeproj) builds independently of Gradle. [apple/Shared](apple/Shared) holds the Apple pairing and delivery protocol. |

## Building and checking changes

Follow the [build instructions](README.md#build-from-source) for prerequisites, signing, and the sample Firebase configs. Build Android with `./gradlew :androidApp:assembleDebug`. For iPhone, run `./gradlew podInstall`, then build the **iosApp** scheme in `iosApp/iosApp.xcworkspace`. For Mac, build the **Jotring** scheme in `apple/Jotring.xcodeproj`.

Use the [setup guide](SETUP.md) to check pairing, keyboard insertion, and phone-to-Mac delivery on hardware. Changes to the Kotlin ring services can affect both phones. Changes to the Apple delivery protocol can affect both the iPhone and Mac.
