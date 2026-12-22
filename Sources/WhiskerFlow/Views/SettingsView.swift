import AVFoundation
import AppKit
import SwiftUI
import WhiskerFlowAppSupport
import WhiskerFlowCore

struct SettingsView: View {
    @Bindable var appState: AppState
    @ObservedObject var updaterService: UpdaterService
    @State private var category: SettingsCategory = UIPreview.settingsCategory.flatMap(SettingsCategory.init) ?? .dictation

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 7) {
                Text("Settings").font(FlowStyle.subheading)
                    .padding(.horizontal, 12).padding(.top, 24).padding(.bottom, 24)
                ForEach(SettingsCategory.allCases) { item in
                    Button { category = item } label: {
                        Label(item.rawValue, systemImage: item.symbol)
                            .font(FlowStyle.callout).frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12).contentShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(category == item ? FlowStyle.accent : FlowStyle.ink)
                    .background(category == item ? FlowStyle.selection : .clear, in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityAddTraits(category == item ? .isSelected : [])
                }
                Spacer()
            }.padding(.horizontal, 12).frame(width: 155).flowSidebarBackground()
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                Text(category.rawValue).font(FlowStyle.heading)
                    .padding(.horizontal, 25).padding(.top, 25).padding(.bottom, 5)
                Group {
                    switch category {
                    case .dictation: dictationTab
                    case .text: vocabularyTab
                    case .cleanup: CleanupSettingsView(appState: appState)
                    case .history: historyTab
                    case .meetings: Form { MeetingSetupView(appState: appState) }.formStyle(.grouped)
                    case .app: appTab
                    case .advanced: engineTab
                    }
                }
                if let error = appState.settings.persistenceError {
                    Label(error, systemImage: "exclamationmark.triangle").font(.caption)
                        .foregroundStyle(FlowStyle.danger).padding(20)
                }
            }.frame(maxWidth: .infinity).background(FlowStyle.canvas)
        }
        // Each category is a scrolling form, so only the height is the user's call.
        .frame(width: 760)
        .frame(minHeight: 480, idealHeight: 650, maxHeight: .infinity)
        .foregroundStyle(FlowStyle.ink).tint(FlowStyle.accent)
        .onChange(of: appState.settings.cleanupEnabled) { _, _ in appState.configureCleanup() }
        .onAppear { appState.settings.launchAtLogin.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            appState.settings.launchAtLogin.refresh()
        }
    }

    private var voiceNoteShortcutHelp: String {
        let combo = appState.settings.voiceNoteHotkey
        let hold = combo.isModifierOnly ? "Hold \(combo.displayName) on its own" : "Hold \(combo.displayName)"
        return "\(hold) until the panel appears. Release to paste a WAV file, or press Esc to discard it. Voice notes follow your Output setting and stay out of History."
    }

    private var dictationTab: some View {
        Form {
            Section("Recording") {
                Picker("Hotkey", selection: $appState.settings.hotkey) {
                    ForEach(HotkeyTrigger.allCases) { Text($0.displayName).tag($0) }
                }
                .onChange(of: appState.settings.hotkey) { _, _ in appState.reloadHotkey() }

                if appState.settings.activeHotkeyCombo == HotkeyTrigger.fn.presetCombo {
                    Text(GlobeKeyUsage.shortcutOverrideExplanation)
                        .font(.caption).foregroundStyle(.secondary)
                    if appState.hasGlobeKeyConflict {
                        Label("macOS still has a competing Fn action. Set “Press 🌐 key to” to Do Nothing.", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(FlowStyle.warning)
                        Button("Open Keyboard Settings") { SystemSettingsLink.open(SystemSettingsLink.keyboard) }
                    }
                }

                if appState.settings.hotkey == .custom {
                    LabeledContent("Shortcut") {
                        KeyRecorderView(
                            combo: $appState.settings.customHotkey,
                            onChange: { appState.reloadHotkey() },
                            onRecordingChange: { appState.setHotkeyCaptureActive($0) }
                        )
                    }
                }

                Picker("Mode", selection: $appState.settings.recordingMode) {
                    ForEach(RecordingMode.allCases) { Text($0.displayName).tag($0) }
                }

                Toggle("Record voice notes", isOn: $appState.settings.voiceNotesEnabled)
                    .onChange(of: appState.settings.voiceNotesEnabled) { _, _ in appState.reloadHotkey() }
                if appState.settings.voiceNotesEnabled {
                    LabeledContent("Voice note shortcut") {
                        KeyRecorderView(
                            combo: $appState.settings.voiceNoteHotkey,
                            onChange: { appState.reloadHotkey() },
                            onRecordingChange: { appState.setHotkeyCaptureActive($0) }
                        )
                    }
                    if let conflict = appState.voiceNoteShortcutConflict {
                        Label(conflict, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(FlowStyle.warning)
                    } else {
                        Text(voiceNoteShortcutHelp)
                            .font(.caption).foregroundStyle(.secondary)
                        if appState.settings.voiceNoteHotkey == HotkeyTrigger.fn.presetCombo {
                            Text("While WhiskerFlow is running, Fn is reserved for voice notes. Your macOS Globe-key action returns when you choose another key or quit.")
                                .font(.caption).foregroundStyle(.secondary)
                            if appState.hasGlobeKeyConflict {
                                Label("macOS still has a competing Fn action. Set “Press 🌐 key to” to Do Nothing.", systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption).foregroundStyle(FlowStyle.warning)
                                Button("Open Keyboard Settings") { SystemSettingsLink.open(SystemSettingsLink.keyboard) }
                            }
                        }
                    }
                }

                Toggle("Pause media while dictating", isOn: $appState.settings.pauseMediaWhileDictating)
                Text("Pauses music or video when you start dictating and plays it again when you stop. If nothing is playing, or you're in a call, nothing changes.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Show recording panel", isOn: $appState.settings.showRecordingPanel)
                Text("The floating panel that says Listening while you dictate. With it off you still see a message if a dictation fails, and voice notes still show it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Live transcription", isOn: $appState.settings.liveTranscription)
                Text("Show what's being heard in the recording panel and main window while you speak. The pasted text still comes from a full pass when you finish.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Picker("Microphone", selection: $appState.settings.selectedInputUID) {
                    Text("System Default").tag("system-default")
                    if appState.settings.selectedInputUID != "system-default",
                       !appState.devices.contains(where: { $0.uid == appState.settings.selectedInputUID }) {
                        Text("Preferred microphone (disconnected)")
                            .tag(appState.settings.selectedInputUID)
                    }
                    ForEach(appState.devices) { Text($0.name).tag($0.uid) }
                }
                .disabled(appState.microphoneControlsLocked)
                Button("Refresh microphones") { appState.refreshDevices() }
                    .disabled(appState.microphoneControlsLocked)
            }

            Section("Language") {
                DictationLanguageControls(appState: appState)
            }
            Section("Output") {
                Picker("When done", selection: $appState.settings.delivery) {
                    ForEach(DeliveryMode.allCases) { Text($0.displayName).tag($0) }
                }
                Toggle("Play sound cues", isOn: $appState.settings.playSounds)
            }

        }.formStyle(.grouped)
    }

    private var appTab: some View {
        Form {
            Section("App") {
                Toggle("Show in menu bar", isOn: $appState.settings.showMenuBarExtra)
                Toggle("Meeting Record button in menu bar panel", isOn: $appState.settings.showMeetingRecordButton)
                Toggle("Show Dock icon", isOn: $appState.settings.showDockIcon)
                LaunchAtLoginRow(controller: appState.settings.launchAtLogin)
            }

            Section("Setup") {
                LabeledContent("First-run setup") { RunSetupAgainButton(appState: appState) }
                Text("Walks through permissions, your microphone, shortcut and a practice dictation again.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Performance diagnostics") {
                Text("WhiskerFlow records delays, resource usage and error codes on this Mac only, in ~/Library/Logs/WhiskerFlow, without audio or transcript text. These diagnostics are never sent anywhere.")
                    .font(.caption).foregroundStyle(.secondary)
                Link("Privacy", destination: PrivacyPage.url).foregroundStyle(FlowStyle.accent)
            }

            Section("Updates") {
                Toggle("Automatically check for updates",
                       isOn: $updaterService.automaticallyChecksForUpdates)
                CheckForUpdatesButton(updaterService: updaterService)
            }

        }.formStyle(.grouped)
    }

    // MARK: - History

    @State private var confirmResetInsights = false

    private var historyTab: some View {
        Form {
            Section("Transcript history") {
                HistoryRetentionControl(appState: appState)
                Text(appState.settings.historyRetention.savesTranscripts
                     ? "Older transcripts are deleted automatically. Recordings that failed to transcribe are kept until they are retried or expire."
                     : "Dictations are still pasted, and the latest can be copied for a few minutes, but no transcript is saved. Failed recordings are kept for 24 hours so you can retry them.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("Recordings") {
                Toggle("Keep recordings for 14 days", isOn: Binding(get: { appState.settings.keepRecentRecordings },
                                                                    set: { appState.setKeepRecentRecordings($0) }))
                Text(appState.settings.keepRecentRecordings
                     ? "The audio of every dictation from the last 14 days stays on this Mac, so you can play it back or transcribe it again with another engine in History."
                     : "Only the audio of your 25 most recent dictations is kept, for up to 30 days. Turn this on to keep every recording from the last 14 days.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("Insights") {
                Stepper(value: Binding(get: { appState.settings.typingWordsPerMinute }, set: { appState.setTypingSpeed($0) }),
                        in: InsightsSummary.typingWordsPerMinuteRange, step: 5) {
                    LabeledContent("Your typing speed", value: "\(appState.settings.typingWordsPerMinute) wpm")
                }
                Text("Insights keep counts only — words, speaking time, app and engine — never transcript text. They stay on this Mac, whatever the history setting; only daily totals go to the team leaderboard.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Reset insights…", role: .destructive) { confirmResetInsights = true }
                    .disabled(appState.insightsSummary.isEmpty)
            }
        }
        .formStyle(.grouped)
        .alert("Reset insights?", isPresented: $confirmResetInsights) {
            Button("Reset insights", role: .destructive) { appState.resetInsights() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your word counts, speed, streaks and activity start again from zero. History is not affected.")
        }
    }

    // MARK: - Engine

    private var engineTab: some View {
        Form {
            Section("Transcription engine") {
                Picker("Engine", selection: $appState.settings.engine) {
                    ForEach(TranscriptionEngineKind.selectableCases) { Text($0.displayName).tag($0) }
                }
                .onChange(of: appState.settings.engine) { _, _ in appState.warmUpEngine() }
                Text(appState.settings.engine.blurb)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Fall back to Apple Speech if the model is unavailable",
                       isOn: $appState.settings.allowAppleFallback)
                if appState.settings.allowAppleFallback || appState.settings.engine == .appleSpeech {
                    Button("Enable Apple Speech access") { Task { _ = await appState.requestSpeechPermission() } }
                }
            }

            Section("Model status") {
                HStack {
                    modelStatusView
                    Spacer()
                    Button("Reload") { appState.warmUpEngine() }
                }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private var modelStatusView: some View {
        switch appState.modelState {
        case .unloaded:
            Label("Not loaded", systemImage: "circle")
        case .preparing:
            Label("Preparing \(appState.settings.engine.displayName)…", systemImage: "arrow.down.circle")
        case .ready:
            Label("Ready", systemImage: "checkmark.circle.fill").foregroundStyle(FlowStyle.success)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(FlowStyle.danger)
        }
    }

    // MARK: - Vocabulary

    private var vocabularyTab: some View {
        Form {
            Section("Formatting") {
                Toggle("Spoken line commands", isOn: $appState.settings.formatting.spokenLineCommands)
                Text("Say \"new line\" or \"new paragraph\" to insert a line break.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Text("Capitalisation and end punctuation follow each app category's tone in Assistant → Styles.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Remove filler words", isOn: $appState.settings.formatting.removeFillerWords)
                Text("Drop \"um\", \"uh\", \"erm\" and \"uhm\", then tidy the spacing left behind.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Corrections") {
                Text("Cleanup uses the spellings you fix and relevant team terms in one local AI pass. Recognition fixes are learned automatically after AI checks them. View or forget saved entries in Corrections (⌘4).")
                    .font(.caption).foregroundStyle(.secondary)
                if !appState.settings.cleanupEnabled {
                    Text("Enable Cleanup to use contextual AI corrections. Existing spelling rules remain available as a fallback.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

}

private enum SettingsCategory: String, CaseIterable, Identifiable {
    case dictation = "Dictation", cleanup = "Cleanup", text = "Text", history = "History", meetings = "Meetings", app = "App", advanced = "Advanced"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .dictation: return "mic"
        case .text: return "textformat"
        case .cleanup: return "sparkles"
        case .history: return "clock.arrow.circlepath"
        case .meetings: return "calendar"
        case .app: return "macwindow"
        case .advanced: return "slider.horizontal.3"
        }
    }
}

/// The switch shows the system's login item, not the last request, with the
/// reason beside it when macOS is waiting for approval or refused the change.
private struct LaunchAtLoginRow: View {
    let controller: LaunchAtLoginController

    var body: some View {
        Toggle("Launch at login", isOn: Binding(get: { controller.isOn }, set: { controller.set($0) }))
        if controller.requiresApproval {
            HStack {
                Label("Needs your approval in Login Items before it takes effect.", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(FlowStyle.warning)
                Spacer()
                Button("Open Login Items") { controller.openLoginItemsSettings() }
                    .controlSize(.small)
            }
        }
        if let failure = controller.failure {
            Label(failure, systemImage: "exclamationmark.triangle.fill")
                .font(.caption).foregroundStyle(FlowStyle.danger)
        }
    }
}
