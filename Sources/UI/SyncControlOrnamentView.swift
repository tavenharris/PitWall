import PitWallShared
import SwiftUI

@MainActor
public struct SyncControlOrnamentView<Store: TelemetryStore>: View {
    private let store: Store
    private let onOpenTimingTower: (() -> Void)?
    private let onOpenInspector: (() -> Void)?
    private let onOpenMainFeed: (() -> Void)?
    private let onOpenSettings: (() -> Void)?

    @State private var isScrubbingReplay = false
    @State private var replayScrubSeconds: TimeInterval = 0

    private static var playbackRates: [Double] { [0.5, 1.0, 2.0, 4.0] }

    public init(
        store: Store,
        onOpenTimingTower: (() -> Void)? = nil,
        onOpenInspector: (() -> Void)? = nil,
        onOpenMainFeed: (() -> Void)? = nil,
        onOpenSettings: (() -> Void)? = nil
    ) {
        self.store = store
        self.onOpenTimingTower = onOpenTimingTower
        self.onOpenInspector = onOpenInspector
        self.onOpenMainFeed = onOpenMainFeed
        self.onOpenSettings = onOpenSettings
    }

    private var hasLauncherButtons: Bool {
        onOpenTimingTower != nil || onOpenInspector != nil || onOpenMainFeed != nil || onOpenSettings != nil
    }

    private var replayDuration: TimeInterval {
        max(0, store.syncClock.sessionEndTime.timeIntervalSince(store.syncClock.sessionStartTime))
    }

    private var replayElapsed: TimeInterval {
        let elapsed = store.syncClock.currentPlaybackTime.timeIntervalSince(store.syncClock.sessionStartTime)
        return min(max(elapsed, 0), replayDuration)
    }

    public var body: some View {
        HStack(spacing: 12) {
            sessionPickerMenu

            dividerLine

            playbackControls

            timelineSection

            dividerLine

            liveDelaySection

            if hasLauncherButtons {
                dividerLine
                windowLaunchers
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(minHeight: 62)
        .glassBackgroundEffect(in: Capsule())
    }

    // MARK: - Session Picker

    private var sessionPickerMenu: some View {
        let isLive = store.syncClock.playbackMode.isLive
        let isDemo = store.selectedSession?.isDemo == true

        let badgeColor: Color = isLive ? PitWallPalette.liveRed : (isDemo ? PitWallPalette.demoIndigo : PitWallPalette.replayBlue)
        let labelText: String = isLive ? "LIVE" : (store.selectedSession?.circuitShortName ?? (isDemo ? "DEMO" : "SESSION"))

        return Menu {
            let demoSessions = store.availableSessions.filter(\.isDemo)
            let historicalSessions = store.availableSessions.filter { !$0.isDemo }

            if !demoSessions.isEmpty {
                Section("Demo") {
                    ForEach(demoSessions) { session in
                        sessionMenuItem(session)
                    }
                }
            }

            if !historicalSessions.isEmpty {
                let raceSessions = historicalSessions.filter {
                    $0.sessionType.localizedCaseInsensitiveContains("Race") || $0.sessionName.localizedCaseInsensitiveContains("Sprint")
                }
                let listToShow = raceSessions.isEmpty ? Array(historicalSessions.prefix(25)) : raceSessions
                Section("Past Races & Sprints") {
                    ForEach(listToShow) { session in
                        sessionMenuItem(session)
                    }
                }
            }

            Menu("Browse Season (OpenF1)") {
                ForEach([2026, 2025, 2024], id: \.self) { year in
                    Button {
                        Task {
                            await store.refreshSessions(year: year)
                        }
                    } label: {
                        Label("Load \(year) Season", systemImage: "calendar")
                    }
                }
            }

            Divider()

            Button {
                Task {
                    await store.startLiveMode(apiToken: AppSettingsStore.storedAPIToken())
                }
            } label: {
                Label("Connect Live Mode", systemImage: "dot.radiowaves.left.and.right")
            }
        } label: {
            HStack(spacing: 6) {
                if store.isLoading {
                    ProgressView()
                        .controlSize(.mini)
                } else if isLive {
                    PitWallPulseDot(color: badgeColor, diameter: 6, isActive: true)
                } else {
                    Image(systemName: isDemo ? "sparkles" : "flag.checkered")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(badgeColor)
                }
                Text(store.isLoading ? "LOADING…" : labelText)
                    .font(.system(size: 12, weight: .black, design: .rounded))
                    .tracking(0.4)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .background(badgeColor.opacity(0.18), in: Capsule())
            .overlay(Capsule().strokeBorder(badgeColor.opacity(0.48), lineWidth: 0.9))
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .accessibilityLabel("Select session")
    }

    private func sessionMenuItem(_ session: SessionSummary) -> some View {
        let isCurrent = !store.syncClock.playbackMode.isLive && store.selectedSession?.id == session.id
        return Button {
            Task {
                await store.loadSession(session)
            }
        } label: {
            HStack {
                Text(session.isDemo ? "\(session.circuitShortName) (Demo)" : session.displayTitle)
                if isCurrent {
                    Image(systemName: "checkmark")
                }
            }
        }
    }

    // MARK: - Playback Controls

    private var playbackControls: some View {
        let isReplay = !store.syncClock.playbackMode.isLive

        return HStack(spacing: 6) {
            Button {
                store.togglePlayPause()
            } label: {
                Image(systemName: store.syncClock.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 15, weight: .bold))
                    .frame(width: 44, height: 44)
                    .background(PitWallPalette.cardFillStrong, in: Circle())
                    .overlay(Circle().strokeBorder(PitWallPalette.cardStroke, lineWidth: 0.8))
            }
            .buttonStyle(.plain)
            .disabled(!isReplay)
            .opacity(isReplay ? 1.0 : 0.4)
            .hoverEffect(.highlight)
            .accessibilityLabel(store.syncClock.isPlaying ? "Pause replay" : "Play replay")

            Menu {
                ForEach(Self.playbackRates, id: \.self) { rate in
                    Button {
                        store.syncClock.playbackRate = rate
                    } label: {
                        HStack {
                            Text(PitWallUIFormatter.formatPlaybackRate(rate))
                                .monospacedDigit()
                            if abs(store.syncClock.playbackRate - rate) < 0.01 {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Text(PitWallUIFormatter.formatPlaybackRate(store.syncClock.playbackRate))
                    .font(.system(size: 12, weight: .black, design: .rounded))
                    .monospacedDigit()
                    .frame(minWidth: 44, minHeight: 44)
                    .background(PitWallPalette.cardFill, in: Capsule())
                    .overlay(Capsule().strokeBorder(PitWallPalette.cardStroke, lineWidth: 0.8))
            }
            .buttonStyle(.plain)
            .disabled(!isReplay)
            .opacity(isReplay ? 1.0 : 0.4)
            .hoverEffect(.highlight)
            .accessibilityLabel("Playback speed")
        }
    }

    // MARK: - Timeline / Live Clock

    @ViewBuilder
    private var timelineSection: some View {
        if store.syncClock.playbackMode.isLive {
            TimelineView(.periodic(from: .now, by: 1.0)) { context in
                let effective = store.syncClock.effectiveTimestamp(referenceNow: context.date)
                HStack(spacing: 8) {
                    PitWallPulseDot(color: PitWallPalette.liveRed, diameter: 7, isActive: true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("LIVE CLOCK")
                            .font(.system(size: 9, weight: .black, design: .rounded))
                            .tracking(0.8)
                            .foregroundStyle(PitWallPalette.liveRed)
                        Text(PitWallUIFormatter.formatWallClock(effective))
                            .font(.system(size: 14, weight: .bold, design: .rounded))
                            .monospacedDigit()
                    }
                }
                .padding(.horizontal, 10)
            }
        } else {
            let duration = replayDuration
            let sliderMax = max(duration, 1.0)
            let displayedElapsed = isScrubbingReplay ? replayScrubSeconds : replayElapsed

            HStack(spacing: 8) {
                Text(PitWallUIFormatter.formatElapsed(displayedElapsed))
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 46, alignment: .trailing)

                Slider(
                    value: Binding(
                        get: { min(max(displayedElapsed, 0), sliderMax) },
                        set: { newValue in
                            replayScrubSeconds = newValue
                            if duration > 0 {
                                let target = store.syncClock.sessionStartTime.addingTimeInterval(newValue)
                                store.seek(to: target)
                            }
                        }
                    ),
                    in: 0...sliderMax,
                    onEditingChanged: { editing in
                        isScrubbingReplay = editing
                        if !editing && duration > 0 {
                            let target = store.syncClock.sessionStartTime.addingTimeInterval(replayScrubSeconds)
                            store.seek(to: target)
                        } else if editing {
                            replayScrubSeconds = replayElapsed
                        }
                    }
                )
                .frame(width: 150)
                .disabled(duration <= 0)
                .accessibilityLabel("Replay timeline")

                Text(PitWallUIFormatter.formatElapsed(duration))
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 46, alignment: .leading)
            }
        }
    }

    // MARK: - Live Delay Scrubber

    private var liveDelaySection: some View {
        let isAtBroadcastPreset = abs(store.syncClock.delayOffsetSeconds - SyncClockState.defaultLiveDelaySeconds) < 0.05

        return HStack(spacing: 8) {
            VStack(alignment: .trailing, spacing: 0) {
                Text("DELAY")
                    .font(.system(size: 8.5, weight: .black, design: .rounded))
                    .tracking(0.8)
                    .foregroundStyle(.secondary)
                Text(TimingFormatter.formatDelay(store.syncClock.delayOffsetSeconds))
                    .font(.system(size: 12, weight: .black, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .foregroundStyle(isAtBroadcastPreset ? PitWallPalette.drsOpenGreen : Color.primary)
            }
            .frame(width: 72, alignment: .trailing)

            Slider(
                value: Binding(
                    get: { store.syncClock.delayOffsetSeconds },
                    set: { store.setDelayOffset($0) }
                ),
                in: SyncClockState.minDelaySeconds...SyncClockState.maxDelaySeconds,
                step: SyncClockState.delayStepSeconds
            )
            .frame(width: 124)
            .accessibilityLabel("Live delay offset")
            .accessibilityValue(TimingFormatter.formatDelay(store.syncClock.delayOffsetSeconds))

            Button {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                    store.syncToBroadcast()
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 11, weight: .bold))
                    Text("Sync to Broadcast")
                        .font(.system(size: 11, weight: .black, design: .rounded))
                        .lineLimit(1)
                }
                .foregroundStyle(isAtBroadcastPreset ? PitWallPalette.drsOpenGreen : Color.primary)
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .background(
                    Capsule()
                        .fill(isAtBroadcastPreset ? PitWallPalette.drsOpenGreen.opacity(0.20) : PitWallPalette.cardFillStrong)
                )
                .overlay(
                    Capsule()
                        .strokeBorder(
                            isAtBroadcastPreset ? PitWallPalette.drsOpenGreen.opacity(0.60) : PitWallPalette.cardStroke,
                            lineWidth: 0.9
                        )
                )
            }
            .buttonStyle(.plain)
            .hoverEffect(.highlight)
            .accessibilityHint("Snaps delay offset to minus 45 seconds")
        }
    }

    // MARK: - Window Launchers

    private var windowLaunchers: some View {
        HStack(spacing: 6) {
            if let onOpenTimingTower {
                launcherButton(symbol: "list.number", label: "Timing Tower", action: onOpenTimingTower)
            }
            if let onOpenInspector {
                launcherButton(symbol: "gauge.with.dots.needle.67percent", label: "Telemetry Inspector", action: onOpenInspector)
            }
            if let onOpenMainFeed {
                launcherButton(symbol: "play.rectangle.on.rectangle.fill", label: "Video Feed", action: onOpenMainFeed)
            }
            if let onOpenSettings {
                launcherButton(symbol: "gearshape.fill", label: "Settings", action: onOpenSettings)
            }
        }
    }

    private func launcherButton(symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.primary.opacity(0.92))
                .frame(width: 44, height: 44)
                .background(PitWallPalette.cardFill, in: Circle())
                .overlay(Circle().strokeBorder(PitWallPalette.cardStroke, lineWidth: 0.8))
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .help(label)
        .accessibilityLabel(label)
    }

    private var dividerLine: some View {
        Rectangle()
            .fill(Color.white.opacity(0.14))
            .frame(width: 1, height: 28)
    }
}
