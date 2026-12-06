import SwiftUI
import UIKit
import ComposeApp
import FirebaseCore

class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey : Any]? = nil) -> Bool {
        UIImagePickerController.hideCameraSource()
        AlarmKitBridge.register()
        // Arm before the SDK's launch and scene-resume handlers can request a connection.
        let prefs = UserDefaults.standard
        let listenFirst = Bundle.main.object(forInfoDictionaryKey: "JotringClickBroadcastFirmware") as? String == "YES"
            && prefs.bool(forKey: "mac.ringControls")
            && UUID(uuidString: prefs.string(forKey: "ring_paired") ?? "") != nil
        IndexRadioStartup.shared.setWaiting(waiting: listenFirst, reason: "launch")
        // UIKit can report .background during a user-initiated cold launch, before
        // the foreground scene connects. Keep real background launches syncing.
        if listenFirst && application.applicationState == .background {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                if application.applicationState == .background {
                    IndexRadioStartup.shared.setWaiting(waiting: false, reason: "background launch")
                }
            }
        }
        let res = IOSDelegate.shared.didFinishLaunching(application: application,
            logAnalyticsEvent: { _, _ in }, addGlobalAnalyticsProperty: { _, _ in },
            setAnalyticsEnabled: { _ in })
        RingHold.shared.start()
        SpeechAnalyzerBridge.register()
        ReminderActions.register()
        UNUserNotificationCenter.current().delegate = self
        // Attaches a QEMU emulator watch for automated testing:
        //   xcrun simctl launch booted coredevices.coreapp -qemu 127.0.0.1:12344
        // Launch arguments can only be set by simctl/Xcode, never by another app or a web link,
        // so this is safe to keep in release builds for CI.
        if let qemuAddress = UserDefaults.standard.string(forKey: "qemu") {
            IOSDelegate.shared.addQemuWatch(address: qemuAddress)
        }
        return res
    }
    
    func applicationWillTerminate(_ application: UIApplication) {
        IOSDelegate.shared.applicationWillTerminate()
    }
    
    func applicationDidEnterBackground(_ application: UIApplication) {
        IOSDelegate.shared.applicationDidEnterBackground()
    }
    
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        IOSDelegate.shared.applicationDidRegisterForRemoteNotificationsWithDeviceToken(deviceToken: deviceToken)
    }
    
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any], fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        IOSDelegate.shared.applicationDidReceiveRemoteNotification(userInfo: userInfo, fetchCompletionHandler: { (result: KotlinULong) -> Void in
            completionHandler(UIBackgroundFetchResult(rawValue: result as! UInt) ?? .noData)
        })
    }

    func applicationDidReceiveMemoryWarning(_ application: UIApplication) {
        IOSDelegate.shared.applicationDidReceiveMemoryWarning()
    }
    
    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(
            name: nil,
            sessionRole: connectingSceneSession.role)
        if connectingSceneSession.role == .windowApplication {
            configuration.delegateClass = SceneDelegate.self
        }
        return configuration
    }
    
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.alert, .sound, .badge])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        let identifier = response.notification.request.identifier
        if identifier.hasPrefix("jotring.recall.") {
            let noteID = response.notification.request.content.userInfo["cue.noteID"] as? String
            Task { @MainActor in JotringAccount.shared.openRingNotification(identifier, noteID: noteID); completionHandler() }
            return
        }
        if identifier.hasPrefix("jotring.chat.reminder.") {
            Task { @MainActor in
                if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
                    JotringAccount.shared.openChatReminder(identifier)
                } else {
                    await JotringAccount.shared.respondToReminder(response)
                }
                completionHandler()
            }
            return
        }
        if identifier.hasPrefix(NotebookAlerts.prefix) {
            DispatchQueue.main.async { Notebook.shared.openedReminder = String(identifier.dropFirst(NotebookAlerts.prefix.count)) }
            completionHandler()
            return
        }
        IOSDelegate.shared.userNotificationCenterDidReceiveResponse(response: response, completionHandler: completionHandler)
    }
    
    func application(_ application: UIApplication, continue userActivity: NSUserActivity, restorationHandler: @escaping ([any UIUserActivityRestoring]?) -> Void) -> Bool {
        return IOSDelegate.shared.applicationWillContinue(userActivity: userActivity)
    }
}

class SceneDelegate: NSObject, UIWindowSceneDelegate, ObservableObject {
    func sceneDidBecomeActive(_ scene: UIScene) {
        IOSDelegate.shared.sceneDidBecomeActive()
    }

    func sceneWillResignActive(_ scene: UIScene) {
        IOSDelegate.shared.sceneWillResignActive()
    }

    func sceneWillEnterForeground(_ scene: UIScene) {
        IOSDelegate.shared.sceneWillEnterForeground()
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        IOSDelegate.shared.sceneDidEnterBackground()
    }
}

extension UIImagePickerController {
    // WKWebView's file upload menu only offers "Take Photo" when this reports the camera as available.
    static func hideCameraSource() {
        guard let original = class_getClassMethod(self, #selector(isSourceTypeAvailable(_:))),
              let replacement = class_getClassMethod(self, #selector(pebble_isSourceTypeAvailable(_:))) else { return }
        method_exchangeImplementations(original, replacement)
    }

    @objc private class func pebble_isSourceTypeAvailable(_ sourceType: SourceType) -> Bool {
        sourceType != .camera && pebble_isSourceTypeAvailable(sourceType)
    }
}
