import UserNotifications
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

#if canImport(UIKit)
/// Kept for the app lifetime; Apple holds its notification delegate weakly.
@MainActor
final class NotificationDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    static var tokenReceived: ((String) -> Void)?
    static var opened: ((String) -> Void)?
    static var failed: ((String) -> Void)?
    static var pendingThread: String?

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Self.tokenReceived?(deviceToken.map { String(format: "%02x", $0) }.joined())
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        Self.failed?("Notifications could not connect. Try again in Settings.")
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        // The live inbox already displays replies; no duplicate banner or sound.
        completionHandler([])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        let thread = response.notification.request.content.userInfo["thread"] as? String
        Task { @MainActor in
            if let thread {
                if let opened = Self.opened { opened(thread) }
                else { Self.pendingThread = thread }
            }
            completionHandler()
        }
    }
}

#else
import SwiftUI

/// Tracks the SwiftUI main conversation NSWindow so notification clicks and
/// active-window suppression always reference the conversation window rather
/// than Settings or another auxiliary panel.
struct MacMainWindowTracker: NSViewRepresentable {
    final class TrackingView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window {
                MacNotificationDelegate.mainWindow = window
            }
        }
    }

    func makeNSView(context: Context) -> NSView { TrackingView(frame: .zero) }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let window = nsView.window {
            MacNotificationDelegate.mainWindow = window
        }
    }
}

/// Kept for the macOS app lifetime; Apple holds the notification delegate weakly.
@MainActor
final class MacNotificationDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    static var opened: ((String) -> Void)?
    static var openMainWindow: (() -> Void)?
    static weak var mainWindow: NSWindow?
    static var pendingTarget: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if Bundle.main.bundleIdentifier != nil {
            UNUserNotificationCenter.current().delegate = self
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // Active foreground thread replies are suppressed before posting, so
        // anything delivered here (background app, other thread, failed job,
        // or test alert) should show a banner and play sound.
        completionHandler([.banner, .sound, .list])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        let job = info["job"] as? String
        let thread = info["thread"] as? String
        let target: String? = if let job, !job.isEmpty {
            "job:\(job)"
        } else {
            thread
        }
        Task { @MainActor in
            NSApp?.activate(ignoringOtherApps: true)
            if let window = Self.mainWindow, window.isVisible || window.isMiniaturized {
                if window.isMiniaturized { window.deminiaturize(nil) }
                window.makeKeyAndOrderFront(nil)
            } else {
                Self.openMainWindow?()
                if let window = Self.mainWindow {
                    if window.isMiniaturized { window.deminiaturize(nil) }
                    window.makeKeyAndOrderFront(nil)
                }
            }
            if let target, !target.isEmpty {
                if let opened = Self.opened { opened(target) }
                else { Self.pendingTarget = target }
            }
            completionHandler()
        }
    }
}

@MainActor
private final class MacBadgeCoordinator {
    private let coalescer = BadgeUpdateCoalescer()

    func apply(count: Int) async {
        await coalescer.submit(count) { next in
            guard Bundle.main.bundleIdentifier != nil else {
                NSApp?.dockTile.badgeLabel = next > 0 ? String(next) : nil
                NSApp?.dockTile.display()
                return
            }
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            if settings.authorizationStatus == .denied || settings.badgeSetting == .disabled {
                NSApp?.dockTile.badgeLabel = nil
                NSApp?.dockTile.display()
                return
            }
            NSApp?.dockTile.badgeLabel = next > 0 ? String(next) : nil
            NSApp?.dockTile.display()
            if settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional {
                try? await UNUserNotificationCenter.current().setBadgeCount(next)
            }
        }
    }
}
#endif

extension NotificationClient {
    static func live(check: CapabilityCheck) -> NotificationClient {
        #if os(macOS)
        // The native Mac app keeps its WebSocket open while running and delivers
        // local UserNotifications alongside the live Dock unread badge.
        let badgeCoordinator = MacBadgeCoordinator()
        return NotificationClient(
            setBadge: { count in
                await badgeCoordinator.apply(count: count)
            },
            enable: {
                try check.require(.notifications)
                guard Bundle.main.bundleIdentifier != nil else {
                    throw PlatformError.unavailable("Notifications require a bundled macOS app.")
                }
                let center = UNUserNotificationCenter.current()
                let settings = await center.notificationSettings()
                if settings.authorizationStatus == .denied {
                    throw PlatformError.denied(.notifications)
                }
                guard try await center.requestAuthorization(options: [.alert, .sound, .badge]) else {
                    throw PlatformError.denied(.notifications)
                }
            },
            registerIfAuthorized: {
                guard Bundle.main.bundleIdentifier != nil else { return false }
                let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
                return status == .authorized || status == .provisional
            },
            isDenied: {
                guard Bundle.main.bundleIdentifier != nil else { return false }
                return await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied
            },
            openSystemSettings: {
                if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                    NSWorkspace.shared.open(url)
                }
            },
            post: { note in
                guard Bundle.main.bundleIdentifier != nil else { return }
                let content = UNMutableNotificationContent()
                content.title = note.title
                content.body = note.body
                content.sound = .default
                if !note.thread.isEmpty {
                    content.threadIdentifier = note.thread
                    var info: [AnyHashable: Any] = ["thread": note.thread]
                    if let job = note.job, !job.isEmpty { info["job"] = job }
                    content.userInfo = info
                }
                let request = UNNotificationRequest(identifier: note.id, content: content, trigger: nil)
                try? await UNUserNotificationCenter.current().add(request)
                if NSApp?.isActive != true {
                    NSApp?.requestUserAttention(.informationalRequest)
                }
            },
            clearThread: { thread in
                guard Bundle.main.bundleIdentifier != nil, !thread.isEmpty else { return }
                let center = UNUserNotificationCenter.current()
                let delivered = await center.deliveredNotifications()
                let ids = delivered
                    .filter { $0.request.content.threadIdentifier == thread }
                    .map { $0.request.identifier }
                if !ids.isEmpty {
                    center.removeDeliveredNotifications(withIdentifiers: ids)
                }
            },
            isAppActive: {
                guard let app = NSApp, app.isActive,
                      let window = MacNotificationDelegate.mainWindow else { return false }
                return window.isKeyWindow && window.isVisible && !window.isMiniaturized
            },
            usesRemotePush: false,
            observe: { _, opened, _ in
                MacNotificationDelegate.opened = opened
                if let target = MacNotificationDelegate.pendingTarget {
                    MacNotificationDelegate.pendingTarget = nil
                    opened(target)
                }
            }
        )
        #else
        return NotificationClient(setBadge: { count in
            try? await UNUserNotificationCenter.current().setBadgeCount(count)
        }, enable: {
            try check.require(.notifications)
            guard try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) else {
                throw PlatformError.denied(.notifications)
            }
            UIApplication.shared.registerForRemoteNotifications()
        }, registerIfAuthorized: {
            let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
            guard status == .authorized || status == .provisional else { return false }
            UIApplication.shared.registerForRemoteNotifications()
            return true
        }, isDenied: {
            await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied
        }, openSystemSettings: {
            if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                UIApplication.shared.open(url)
            }
        }, observe: { token, opened, failed in
            NotificationDelegate.tokenReceived = token
            NotificationDelegate.opened = opened
            NotificationDelegate.failed = failed
            if let thread = NotificationDelegate.pendingThread {
                NotificationDelegate.pendingThread = nil
                opened(thread)
            }
        })
        #endif
    }
}
