import SwiftUI

/// Ganclaw › Settings… (⌘,). Uses system colors and controls so it follows
/// the Mac's light or dark appearance, unlike the main window's Relay theme.
struct MacSettingsView: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        TabView {
            MacConnectionSettings()
                .tabItem { Label("Connection", systemImage: "network") }
            MacNotificationSettings()
                .tabItem { Label("Notifications", systemImage: "bell.badge") }
            MacTypingSettings()
                .tabItem { Label("Typing", systemImage: "keyboard") }
            MacVoiceSettings()
                .tabItem { Label("Voice", systemImage: "waveform") }
        }
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct MacConnectionSettings: View {
    @Environment(AppStore.self) private var store
    @State private var confirmUnpair = false

    var body: some View {
        let s = store.state
        Form {
            if s.connection == .unpaired {
                Text("Not paired. Pair this Mac from the main window.").foregroundStyle(.secondary)
            } else {
                Section {
                    if let name = s.deviceName { LabeledContent("Device", value: name) }
                    if let server = s.server { LabeledContent("Server", value: server.host ?? server.absoluteString) }
                    LabeledContent("Status", value: s.connection.rawValue.capitalized)
                }
                Section {
                    HStack {
                        Button("Refresh") { Task { await store.refresh() } }
                        Spacer()
                        Button("Unpair This Mac…", role: .destructive) { confirmUnpair = true }
                    }
                } footer: {
                    Text("Unpairing removes this Mac's access. Run `ganclaw app pair` on the server for a new code.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .confirmationDialog("Unpair this Mac?", isPresented: $confirmUnpair) {
            Button("Unpair", role: .destructive) { store.unpair() }
        } message: {
            Text("You'll need a new pairing code to reconnect.")
        }
    }
}

private struct MacNotificationSettings: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        let paired = store.state.connection != .unpaired
        let status = store.state.notifications
        Form {
            if !paired {
                Text("Not paired. Pair this Mac from the main window to enable notifications.")
                    .foregroundStyle(.secondary)
            } else {
                Section {
                    switch status {
                    case .on:
                        LabeledContent("Status") {
                            Label("Notifications are on", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(Theme.teal)
                        }
                        HStack {
                            Button("Open System Settings…") { store.openNotificationSettings() }
                            Spacer()
                            Button("Send Test Notification") { Task { await store.sendTestNotification() } }
                        }
                    case .enabling:
                        LabeledContent("Status") {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Waiting for permission…").foregroundStyle(.secondary)
                            }
                        }
                    case .denied:
                        LabeledContent("Status") {
                            Label("Blocked in System Settings", systemImage: "bell.slash")
                                .foregroundStyle(.secondary)
                        }
                        HStack {
                            Spacer()
                            Button("Open System Settings…") { store.openNotificationSettings() }
                        }
                    case .failed:
                        LabeledContent("Status") {
                            Label(store.state.notificationError ?? "Couldn't enable notifications.", systemImage: "exclamationmark.triangle")
                                .foregroundStyle(Theme.red)
                        }
                        HStack {
                            Spacer()
                            Button("Try Again") { Task { await store.enableNotifications() } }
                        }
                    case .off, .unknown:
                        LabeledContent("Status") {
                            Text("Off").foregroundStyle(.secondary)
                        }
                        HStack {
                            Spacer()
                            Button("Turn On Notifications") { Task { await store.enableNotifications() } }
                                .buttonStyle(.borderedProminent)
                        }
                    }
                } footer: {
                    Text(footerText(status))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .task {
            if paired { await store.syncNotifications() }
        }
    }

    private func footerText(_ status: NotificationStatus) -> String {
        switch status {
        case .on:
            "Shows macOS banners, sounds, and the Dock unread badge for agent replies and failed scheduled jobs while Ganclaw is running."
        case .denied:
            "macOS is blocking alerts from Ganclaw. Enable Allow Notifications in System Settings › Notifications › Ganclaw, then return here."
        default:
            "Allow macOS notifications to get banners, sounds, and the Dock badge when agents reply or a scheduled job fails."
        }
    }
}

private struct MacTypingSettings: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        Form {
            Section {
                Toggle("Predictive text", isOn: Binding(
                    get: { store.state.predictiveText },
                    set: { store.setPredictiveText($0) }
                ))
            } footer: {
                Text("Turn off to disable inline predictive text and automatic text completions in the message box.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
    }
}

/// Drive mode's spoken replies: speed and voice, with a sample to hear them.
private struct MacVoiceSettings: View {
    @Environment(AppStore.self) private var store
    @State private var voices: [SpeechVoice] = []

    private var preferences: SpeechPreferences { store.state.speechPreferences }

    var body: some View {
        Form {
            if store.state.serverTTSAvailable {
                Section {
                    Toggle("Server neural voice", isOn: Binding(
                        get: { preferences.useServerTTS },
                        set: {
                            var value = preferences
                            value.useServerTTS = $0
                            store.setSpeechPreferences(value)
                        }
                    ))
                } footer: {
                    Text("Uses the neural voice configured on your ganclaw server. Falls back automatically to the on-device voice if offline or over quota.")
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                Picker("Voice", selection: Binding(get: { preferences.voiceID }, set: { store.chooseVoice($0) })) {
                    Text("System default").tag("")
                    if !preferences.voiceID.isEmpty, !voices.contains(where: { $0.id == preferences.voiceID }) {
                        Text("Unavailable voice").tag(preferences.voiceID)
                    }
                    ForEach(Dictionary(grouping: voices, by: \.language).sorted(by: { $0.key < $1.key }), id: \.key) { language, group in
                        Section(language) {
                            ForEach(group) { v in
                                Text(v.quality.isEmpty ? v.name : "\(v.name) (\(v.quality))").tag(v.id)
                            }
                        }
                    }
                }
                LabeledContent("Speaking speed") {
                    HStack(spacing: 10) {
                        Slider(value: Binding(get: { preferences.speed }, set: {
                            var value = preferences
                            value.speed = $0
                            store.setSpeechPreferences(value)
                        }), in: SpeechPreferences.speeds, step: 0.05) {
                            Text("Speaking speed")
                        } minimumValueLabel: {
                            Image(systemName: "tortoise").foregroundStyle(.secondary)
                        } maximumValueLabel: {
                            Image(systemName: "hare").foregroundStyle(.secondary)
                        }
                        .labelsHidden()
                        .frame(width: 200)
                        Text(String(format: "%.2f×", preferences.speed))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 44, alignment: .trailing)
                    }
                }
                HStack {
                    Spacer()
                    Button { store.stopSpeaking() } label: { Label("Stop", systemImage: "stop.fill") }
                    Button { store.previewVoice() } label: { Label("Play Sample", systemImage: "play.fill") }
                }
            } footer: {
                Text("Used for replies in drive mode. Enhanced and Premium voices sound much better: download them in System Settings › Accessibility › Spoken Content › System Voice › Manage Voices.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .onAppear { voices = store.platform.speech.voices() }
        .onDisappear { store.stopSpeaking() }
    }
}
