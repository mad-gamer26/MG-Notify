import Foundation
import UserNotifications
#if os(macOS)
import AppKit
import Security
#else
import AudioToolbox
import AVFoundation
import UIKit
#endif

/// What the iPhone and the Mac each do their own way, for the model they share.
enum Platform {
    static let server: String = {
        #if DEBUG
        // Testing against a server of your own.
        if let server = ProcessInfo.processInfo.environment["MG_NOTIFY_SERVER"] { return server }
        #endif
        return "https://notify.mad-gamer.com/api"
    }()

    #if os(macOS)
    static let name = "macos"
    static let settingsName = "System Settings"
    static var deviceName: String { Host.current().localizedName ?? "Mac" }
    static var isActive: Bool {
        #if DEBUG
        if MacTest.on { return true }
        #endif
        return NSApp.isActive
    }

    /// Says something, after what's being said when `queued`.
    static func announce(_ text: String, queued: Bool = false) {
        #if DEBUG
        if MacTest.on { return MacTest.said.append(text) }
        #endif
        NSAccessibility.post(
            element: NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp as Any,
            notification: .announcementRequested,
            userInfo: [.announcement: text, .priority: (queued ? NSAccessibilityPriorityLevel.medium : .high).rawValue]
        )
    }

    static func openNotificationSettings() {
        let id = Bundle.main.bundleIdentifier ?? ""
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)") {
            NSWorkspace.shared.open(url)
        }
    }

    static func registerForPushes() { NSApp.registerForRemoteNotifications() }

    static func prepareToPlay() throws {
        #if DEBUG
        if MacTest.on { throw CancellationError() }
        #endif
    }

    static func playDefaultSound() {
        #if DEBUG
        if MacTest.on { return }
        #endif
        NSSound.beep()
    }

    /// Which of Apple's push servers this build was signed for.
    static func pushEnvironment() -> String {
        let value = SecTaskCreateFromSelf(nil).flatMap {
            SecTaskCopyValueForEntitlement($0, "com.apple.developer.aps-environment" as CFString, nil)
        }
        return value as? String == "development" ? "sandbox" : "production"
    }
    #else
    static let name = "ios"
    static let settingsName = "iOS Settings"
    static var deviceName: String { UIDevice.current.name }
    static var isActive: Bool { UIApplication.shared.applicationState == .active }

    /// Says something, after what's being said when `queued`.
    static func announce(_ text: String, queued: Bool = false) {
        UIAccessibility.post(
            notification: .announcement,
            argument: queued ? NSAttributedString(string: text, attributes: [.accessibilitySpeechQueueAnnouncement: true]) : text
        )
    }

    static func openNotificationSettings() {
        guard let url = URL(string: UIApplication.openNotificationSettingsURLString) else {
            return
        }
        UIApplication.shared.open(url)
    }

    static func registerForPushes() { UIApplication.shared.registerForRemoteNotifications() }

    /// The ambient category follows the silent switch, like a notification.
    static func prepareToPlay() throws {
        let audioSession = AVAudioSession.sharedInstance()
        try audioSession.setCategory(.ambient)
        try audioSession.setActive(true)
    }

    /// iOS's default alert sound: apps can't play the tone a person picked in
    /// Settings, so this is the standard one.
    static func playDefaultSound() { AudioServicesPlaySystemSound(1007) }

    /// Which of Apple's push servers this build was signed for.
    static func pushEnvironment() -> String {
        guard
            let provisioningProfileURL = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
            let provisioningProfileData = try? Data(contentsOf: provisioningProfileURL),
            let provisioningProfile = String(data: provisioningProfileData, encoding: .isoLatin1),
            let plistStart = provisioningProfile.range(of: "<?xml"),
            let plistEnd = provisioningProfile.range(of: "</plist>")
        else {
            return "production"
        }

        let plistString = String(provisioningProfile[plistStart.lowerBound..<plistEnd.upperBound])
        guard
            let plistData = plistString.data(using: .utf8),
            let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
            let entitlements = plist["Entitlements"] as? [String: Any]
        else {
            return "production"
        }

        let environment = (entitlements["aps-environment"] as? String)
            ?? (entitlements["com.apple.developer.aps-environment"] as? String)

        switch environment?.lowercased() {
        case "development", "sandbox":
            return "sandbox"
        case "production":
            return "production"
        default:
            return "production"
        }
    }
    #endif
}
