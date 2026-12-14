import SwiftUI
import WhiskerFlowCore

struct DictationView: View {
    @Bindable var appState: AppState
    var openSetup: () -> Void
    var openHistory: (TranscriptRecord?) -> Void
    private var presentation: DictationPresentation { DictationPresentation(appState: appState) }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 0) {
                    HStack {
                        Text("Dictate").font(FlowStyle.body.weight(.medium))
                        Spacer()
                        FlowStatus(title: presentation.statusTitle, color: presentation.statusColor)
                    }
                    .padding(.top, 28)

                    VStack(spacing: 23) {
                        LiveFlowWaveform(appState: appState, recording: appState.isRecording, size: 67)
                        Text(presentation.heading)
                            .font(FlowStyle.display)
                            .tracking(-1.1)
                            .multilineTextAlignment(.center)
                            .accessibilityAddTraits(.isHeader)
                        HStack(spacing: 12) {
                            Text(appState.isRecording ? presentation.finish : presentation.gesture)
                            FlowKeycap(title: presentation.recordingKey)
                            Text(appState.isRecording ? "to finish" : "to dictate")
                        }
                        .font(FlowStyle.subheading.weight(.regular)).fontDesign(.default)
                        .accessibilityElement(children: .combine)

                        Text(presentation.deliveryDescription)
                            .font(FlowStyle.body)
                            .foregroundStyle(FlowStyle.muted)
                            .multilineTextAlignment(.center)

                        if appState.voiceNoteShortcutAvailable, !appState.isRecording {
                            HStack(spacing: 8) {
                                Text("Hold")
                                FlowKeycap(title: appState.settings.voiceNoteHotkey.displayName, compact: true)
                                Text("to record a voice note")
                            }
                            .font(FlowStyle.callout)
                            .accessibilityElement(children: .combine)
                        }

                        if appState.isShortcutPausedBySecureInput {
                            SecureInputNotice()
                        }

                        if presentation.needsSetup {
                            Button("Set up dictation", action: openSetup)
                                .buttonStyle(FlowPrimaryButtonStyle())
                        } else if let failure = presentation.failure {
                            VStack(spacing: 10) {
                                Text(failure).font(.callout).foregroundStyle(FlowStyle.danger).multilineTextAlignment(.center)
                                HStack {
                                    Button("Check setup", action: openSetup)
                                    Button("Reload transcription") { appState.warmUpEngine() }
                                }
                            }
                        } else if appState.isTranscribing || appState.modelState == .preparing {
                            ProgressView().controlSize(.small)
                        } else {
                            SettingsLink { Text("Change shortcut") }
                                .buttonStyle(.plain).foregroundStyle(FlowStyle.accent)
                        }

                        if appState.isRecording && !appState.liveText.isEmpty {
                            Text(appState.liveText).font(.body).lineLimit(3)
                                .foregroundStyle(FlowStyle.muted)
                                .frame(maxWidth: 520)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, max(35, min(80, geometry.size.height * 0.09)))

                    if let client = appState.assistant.saved.clients.first(where: { $0.reference == appState.assistant.saved.selectedClient }) {
                        Text("Client vocabulary: \(client.name)").font(.caption).foregroundStyle(FlowStyle.muted).padding(.bottom, 14)
                    }
                    if let style = appState.lastWritingStyle, !appState.isRecording {
                        Label(style.description, systemImage: style.resolution.category.symbol)
                            .font(.caption).foregroundStyle(FlowStyle.muted).padding(.bottom, 10)
                            .help("Change how each category is written in Assistant → Styles.")
                    }
                    if let url = appState.lastVoiceNote, !appState.isRecording {
                        HStack(spacing: 14) {
                            Label("Latest voice note", systemImage: "waveform")
                            Spacer()
                            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                            Button("Copy file") { Task { await appState.copyVoiceNote(url) } }
                        }.font(FlowStyle.callout)
                            .padding(16).background(FlowStyle.line.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
                            .padding(.bottom, 20)
                    }
                    if let receipt = appState.lastPasteReceipt {
                        HStack(spacing: 14) {
                            Image(systemName: receipt.state == .verified ? "checkmark.circle" : "doc.on.clipboard")
                                .accessibilityHidden(true)
                            Text(receipt.message).font(.callout).frame(maxWidth: .infinity, alignment: .leading)
                            if receipt.retrySelection != nil, receipt.state == .failed {
                                Button("Retry paste") { Task { await appState.retryFailedPaste() } }
                                    .disabled(appState.isRecording || appState.isTranscribing || appState.assistant.busy)
                            }
                            Button("Copy text") { appState.copy(receipt.text) }
                            Button { appState.lastPasteReceipt = nil } label: { Image(systemName: "xmark") }
                                .buttonStyle(.plain).accessibilityLabel("Dismiss paste result")
                                .help("Dismiss")
                        }.padding(16).background(FlowStyle.line.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
                            .padding(.bottom, 20)
                    }
                    if let notice = appState.autoStopNotice, !appState.isRecording {
                        HStack(spacing: 14) {
                            Image(systemName: "stop.circle")
                                .accessibilityHidden(true)
                            Text(notice.message).font(.callout).frame(maxWidth: .infinity, alignment: .leading)
                            if let record = appState.records.first(where: { $0.id == notice.recordID }) {
                                Button("Open in History") { openHistory(record) }
                            }
                            Button { appState.autoStopNotice = nil } label: { Image(systemName: "xmark") }
                                .buttonStyle(.plain).accessibilityLabel("Dismiss")
                                .help("Dismiss")
                        }.padding(16).background(FlowStyle.line.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
                            .padding(.bottom, 20)
                    }
                    if appState.assistant.capturePurpose != .dictation {
                        HStack {
                            Text("Next recording: \(appState.assistant.capturePurpose.rawValue)").font(.callout)
                            Spacer()
                            Button("Return to dictation") { appState.assistant.capturePurpose = .dictation }
                        }.padding(.bottom, 16)
                    }
                    recentSection
                    Spacer(minLength: 24)
                }
                .frame(maxWidth: 780)
                .padding(.horizontal, 42)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height, alignment: .top)
            }
        }
    }

    private var recentSection: some View {
        VStack(spacing: 0) {
            Divider().overlay(FlowStyle.line)
            HStack {
                Text("Recent dictation").font(FlowStyle.callout.weight(.medium))
                Spacer()
                Button("View history") { openHistory(nil) }
                    .buttonStyle(.plain).foregroundStyle(FlowStyle.accent)
            }.padding(.vertical, 23)

            let recent = appState.recentTranscripts(limit: 3)
            if recent.isEmpty {
                HStack(spacing: 12) {
                    Image(systemName: "text.alignleft").foregroundStyle(FlowStyle.muted)
                        .accessibilityHidden(true)
                    Text("Your words will appear here after your first dictation.")
                        .font(FlowStyle.callout).foregroundStyle(FlowStyle.muted)
                    Spacer()
                }.padding(.vertical, 20)
            } else {
                ForEach(recent) { record in
                    HStack(spacing: 16) {
                        Button { openHistory(record) } label: {
                            Text(record.text.isEmpty ? "Empty transcript" : record.text)
                                .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        Text(record.createdAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                            .font(FlowStyle.small).foregroundStyle(FlowStyle.muted)
                        FlowCopyButton(text: record.text, compact: true, copy: appState.copy)
                            .buttonStyle(.plain).foregroundStyle(FlowStyle.muted)
                    }
                    .font(FlowStyle.callout).padding(.vertical, 19)
                    if record.id != recent.last?.id { Divider().opacity(0.5) }
                }
            }
            if !appState.retryQueue.isEmpty {
                HStack {
                    Label(appState.retryQueue.count == 1 ? "1 recording needs another try" : "\(appState.retryQueue.count) recordings need another try", systemImage: "exclamationmark.circle")
                        .foregroundStyle(FlowStyle.muted)
                    Spacer()
                    Button("Review") { openHistory(appState.retryQueue.first) }
                        .buttonStyle(.plain).foregroundStyle(FlowStyle.accent)
                }.font(.caption).padding(.top, 16)
            }
        }
    }
}
