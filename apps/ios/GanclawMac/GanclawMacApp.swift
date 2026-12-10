import AppKit
import SwiftUI

/// The native macOS app. It shares the iOS app's state, networking and
/// platform layers (Ganclaw/Model, Net, Platform) and most message views,
/// and has its own window: a sidebar of agents beside the open thread,
/// menu commands, and a Settings window.
@main
struct GanclawMacApp: App {
    @NSApplicationDelegateAdaptor(MacNotificationDelegate.self) private var appDelegate
    @State private var store = AppStore(platform: .live())
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("Ganclaw", id: "main") {
            MacRootView()
                .environment(store)
                .frame(minWidth: 760, minHeight: 520)
                .background(MacMainWindowTracker().frame(width: 0, height: 0).allowsHitTesting(false))
                .onAppear {
                    MacNotificationDelegate.openMainWindow = { openWindow(id: "main") }
                }
                .task(id: store.state.connection != .unpaired) {
                    guard store.state.connection != .unpaired else { return }
                    await store.syncNotifications(promptIfNotDetermined: true)
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    guard store.state.connection != .unpaired else { return }
                    Task {
                        await store.syncNotifications()
                        await store.refresh()
                    }
                }
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
                    guard store.state.connection != .unpaired else { return }
                    store.verifyEventStream()
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active, store.state.connection != .unpaired {
                        Task {
                            await store.syncNotifications()
                            await store.refresh()
                        }
                    }
                }
                .onOpenURL { url in
                    if let link = PairLink(url) { Task { await store.open(link: link) } }
                }
        }
        .defaultSize(width: 1100, height: 760)
        .commands { MacCommands(store: store) }

        Settings {
            MacSettingsView()
                .environment(store)
        }
    }
}
