import AppKit
import SwiftUI
import WhiskerFlowCore

/// The content shown inside the floating HUD panel.
struct RecordingHUDView: View {
    @Bindable var appState: AppState

    var body: some View {
        HStack(spacing: 12) {
            if presentation == .recording {
                LiveFlowWaveform(appState: appState, recording: true, size: 26)
            } else { icon }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(FlowStyle.callout.weight(.semibold))
                    .foregroundStyle(FlowStyle.ink)
                    // A failure reason can run long: a fixed width (not a
                    // maximum, which the fixed-size panel would measure as one
                    // line) lets it wrap and the panel grow to fit.
                    .lineLimit(isFailure ? 3 : nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: isFailure ? 320 : nil, alignment: .leading)
                if presentation == .recording, !appState.liveText.isEmpty {
                    // Live transcript, most-recent words kept visible.
                    Text(appState.liveText)
                        .font(FlowStyle.caption)
                        .foregroundStyle(FlowStyle.ink)
                        .lineLimit(2)
                        .truncationMode(.head)
                        .frame(maxWidth: 320, alignment: .leading)
                } else if presentation == .recording {
                    TimelineView(.periodic(from: .now, by: 0.2)) { _ in
                        Text(elapsedString)
                            .font(FlowStyle.small.monospacedDigit())
                            .foregroundStyle(FlowStyle.muted)
                    }
                } else {
                    Text("WhiskerFlow")
                        .font(FlowStyle.small)
                        .foregroundStyle(FlowStyle.muted)
                }
                // Added below the transcript, never in its place: a thinking pause
                // reads as "too quiet" within a couple of seconds, and hiding the
                // growing transcript every time the speaker draws breath is worse
                // than the warning is useful.
                if presentation == .recording, let signalWarning {
                    Text(signalWarning)
                        .font(FlowStyle.small.weight(.medium))
                        .foregroundStyle(signalWarningTint)
                        .frame(maxWidth: 320, alignment: .leading)
                }
            }
            if presentation == .transcribing {
                ProgressView()
                    .controlSize(.small)
                    .tint(FlowStyle.accent)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(FlowStyle.surface)
                .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(isFailure ? FlowStyle.danger : FlowStyle.line))
        )
        .shadow(color: .black.opacity(0.35), radius: Self.shadowRadius, y: Self.shadowOffset)
        // The panel is sized to this view: leave transparent room for the
        // shadow so the panel edge doesn't clip it.
        .padding(Self.shadowInsets)
        .fixedSize()
    }

    static let shadowRadius: CGFloat = 16
    static let shadowOffset: CGFloat = 6
    /// The shadow's extent beyond the card on each side, offset included.
    static let shadowInsets = EdgeInsets(top: max(0, shadowRadius - shadowOffset), leading: shadowRadius,
                                         bottom: shadowRadius + shadowOffset, trailing: shadowRadius)

    private var icon: some View {
        Image(systemName: iconName)
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(iconTint)
            // Keep the post-recording HUD static.  The previous iterative SF
            // Symbol animation kept a Core Animation/Metal transaction alive
            // for the entire recognition phase; a captured stall showed the
            // main thread inside DisplayList/RenderBox while this HUD was
            // transcribing.  Recognition has no user action to animate, so a
            // static indicator avoids making the delivery path depend on the
            // window-server renderer.
    }

    private var presentation: FloatingHUDPresentation {
        appState.hudPresentation
    }

    private var isFailure: Bool {
        if case .failure = presentation { return true }
        return false
    }

    private var iconName: String {
        switch presentation {
        case .recording: return "waveform"
        case .transcribing: return "ellipsis"
        case .notification: return "checkmark.circle.fill"
        case .failure: return "exclamationmark.triangle.fill"
        case .hidden: return "ellipsis"
        }
    }

    private var iconTint: Color {
        switch presentation {
        case .recording: return FlowStyle.recording
        case .notification: return FlowStyle.success
        case .failure: return FlowStyle.danger
        case .transcribing, .hidden: return FlowStyle.accent
        }
    }

    private var title: String {
        switch presentation {
        case .recording: return appState.isRecordingVoiceNote ? "Recording voice note…" : "Listening…"
        case .transcribing: return "Transcribing…"
        case .notification(let message), .failure(let message): return message
        case .hidden: return appState.statusMessage
        }
    }

    private var signalWarning: String? {
        switch appState.signalQuality {
        case .tooQuiet: return "Mic may not be picking up speech"
        case .clipping: return "Audio is clipping — back off the mic"
        case .unknown, .ok: return nil
        }
    }

    private var signalWarningTint: Color {
        FlowStyle.warning
    }

    private var elapsedString: String {
        let total = Int(appState.recordingElapsed)
        return String(format: "%01d:%02d", total / 60, total % 60)
    }
}

/// Owns a non-activating floating panel and shows/hides it as recording state changes.
@MainActor
final class RecordingHUDController {
    private unowned let appState: AppState
    private var panel: NSPanel?
    private var hideWorkItem: DispatchWorkItem?
    private var showTask: Task<Void, Never>?
    /// VoiceOver hears the same outcome the HUD shows, after the state has changed.
    private let announcements: DictationAnnouncementTracker

    init(appState: AppState, announcer: DictationAnnouncing? = nil) {
        self.appState = appState
        announcements = DictationAnnouncementTracker(announcer: announcer ?? VoiceOverAnnouncer())
        observe()
    }

    private func observe() {
        withObservationTracking {
            _ = appState.isRecording
            _ = appState.isTranscribing
            _ = appState.status
            // Re-fit the panel as the live transcript grows.
            _ = appState.liveText
            _ = appState.signalQuality
            _ = appState.settings.showRecordingPanel
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.updateVisibility()
                self?.observe()
            }
        }
        updateVisibility()
    }

    private func updateVisibility() {
        let presentation = appState.hudPresentation.onScreen(panelEnabled: appState.settings.showRecordingPanel || appState.isRecordingVoiceNote)
        switch presentation {
        case .recording, .transcribing:
            show()
        case .notification, .failure:
            // The hide is scheduled from inside the show task: cancelling that
            // task here would leave a panel that was already ordered out hidden,
            // and the message never shown.
            show(thenHideAfter: presentation.displayDuration)
        case .hidden:
            scheduleHide()
        }
        announcements.observe(appState.hudPresentation)
    }

    private func makePanelIfNeeded() -> NSPanel {
        if let panel { return panel }

        let hosting = NSHostingView(rootView: RecordingHUDView(appState: appState))
        hosting.frame = NSRect(x: 0, y: 0, width: 260, height: 56)

        let panel = NSPanel(
            contentRect: hosting.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.contentView = hosting
        self.panel = panel
        return panel
    }

    private static let notificationDuration = FloatingHUDPresentation.notificationDuration

    private func show(thenHideAfter hideDelay: TimeInterval? = nil) {
        hideWorkItem?.cancel()
        let panel = makePanelIfNeeded()
        panel.alphaValue = 1
        showTask?.cancel()
        showTask = Task { @MainActor [weak self, weak panel] in
            // SwiftUI can notify while AppKit is already laying out the hosting view.
            // Position on the next actor turn instead of forcing nested layout.
            await Task.yield()
            guard !Task.isCancelled, let self, let panel else { return }
            self.positionNearBottomCenter(panel)
            panel.orderFrontRegardless()
            // Timed from when the message is actually on screen.
            if let hideDelay { self.scheduleOrderOut(after: hideDelay) }
        }
    }

    private func scheduleHide() {
        showTask?.cancel()
        scheduleOrderOut(after: Self.notificationDuration)
    }

    private func scheduleOrderOut(after delay: TimeInterval) {
        hideWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.panel?.orderOut(nil)
        }
        hideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func positionNearBottomCenter(_ panel: NSPanel) {
        guard let screen = NSScreen.main else { return }
        let size = panel.contentView?.fittingSize ?? NSSize(width: 260, height: 56)
        panel.setContentSize(size)
        let frame = screen.visibleFrame
        // Place the card, not the panel's transparent shadow margin.
        let insets = RecordingHUDView.shadowInsets
        let x = frame.midX - size.width / 2 - (insets.leading - insets.trailing) / 2
        let y = frame.minY + 90 - insets.bottom
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }
}
