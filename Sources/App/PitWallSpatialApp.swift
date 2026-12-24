import Foundation
import os
import PitWallDataEngine
import PitWallShared
import SwiftUI
import UIKit

private let appLogger = Logger(subsystem: "com.pitwallspatial.app", category: "Lifecycle")

@main
struct PitWallSpatialApp: App {
    @State private var store: LiveTelemetryStore
    @State private var settings: AppSettingsStore
    @State private var syncCoordinator: PlaybackSyncCoordinator
    @State private var hasFetchedPastSeasons = false

    private let catalogClient = F1TVCatalogClient()

    @MainActor
    init() {
        let initialSettings = AppSettingsStore()
        _store = State(initialValue: LiveTelemetryStore(f1Token: {
            let auth = F1TVSessionAuth.shared
            guard await auth.refreshFromWebCookies(), auth.isAuthenticated else { return nil }
            return auth.subscriptionToken
        }))
        _settings = State(initialValue: initialSettings)
        _syncCoordinator = State(initialValue: PlaybackSyncCoordinator(defaultURL: initialSettings.resolvedF1TVURL))
    }

    private var hub: some View {
        RaceHubSceneContainer(
            store: store,
            settings: settings,
            syncCoordinator: syncCoordinator,
            catalogClient: catalogClient
        )
        .task {
            wireMasterTelemetrySync()
            await prefetchPastSeasonsIfNeeded()
        }
    }

    var body: some Scene {
        // MARK: - Primary Race Hub Window (Opens Alone on Launch)
        Window("PitWall Race Hub", id: PitWallConstants.raceHubWindowID) {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-PitWallReplayProbe") {
                ReplayProbeView()
            } else {
                hub
            }
            #else
            hub
            #endif
        }
        .defaultLaunchBehavior(.presented)
        .defaultSize(width: 1080, height: 740)

        // MARK: - OS-Enforced Singleton World Feed Window (Master Clock)
        Window("Main Feed", id: PitWallConstants.mainWorldFeedWindowID) {
            SpatialVideoPlayerView(
                config: .mainBroadcast(url: syncCoordinator.activeRaceVideoURL),
                drivers: store.drivers,
                syncCoordinator: syncCoordinator,
                isMasterFeed: true,
                catalogClient: catalogClient,
                onSyncVideoOffset: { wallClock, elapsed in
                    syncTelemetry(wallClock: wallClock, elapsedVideoSeconds: elapsed)
                }
            )
            .id(syncCoordinator.activeRaceLoadGeneration)
            .videoWindowSizing()
            .onAppear { syncCoordinator.openCompanionIDs.insert(PitWallConstants.mainWorldFeedWindowID) }
            .onDisappear {
                syncCoordinator.openCompanionIDs.remove(PitWallConstants.mainWorldFeedWindowID)
                syncCoordinator.clearMasterSignal()
            }
            .task {
                wireMasterTelemetrySync()
                await prefetchPastSeasonsIfNeeded()
            }
        }
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .windowStyle(.plain)
        .defaultSize(width: 832, height: 468)

        // MARK: - 3D Volumetric Tabletop Circuit
        Window("3D Track", id: PitWallConstants.volumetricWindowID) {
            TabletopSceneContainer(store: store)
            .onAppear { syncCoordinator.openCompanionIDs.insert(PitWallConstants.volumetricWindowID) }
            .onDisappear { syncCoordinator.openCompanionIDs.remove(PitWallConstants.volumetricWindowID) }
            .task {
                wireMasterTelemetrySync()
                await prefetchPastSeasonsIfNeeded()
            }
        }
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .windowStyle(.volumetric)
        .defaultSize(width: 0.92, height: 0.65, depth: 0.92, in: .meters)

        Window("Driver Cockpit", id: PitWallConstants.cockpitWindowID) {
            DriverCockpitVolume(store: store, coordinator: syncCoordinator)
                .task { wireMasterTelemetrySync() }
        }
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .windowStyle(.volumetric)
        .defaultSize(width: 0.32, height: 0.14, depth: 0.32, in: .meters)

        // MARK: - Selected Driver Telemetry Inspector
        Window("Driver Telemetry", id: PitWallConstants.driverInspectorWindowID) {
            DriverInspectorSceneContainer(
                store: store,
                settings: settings,
                syncCoordinator: syncCoordinator
            )
            .onAppear { syncCoordinator.openCompanionIDs.insert(PitWallConstants.driverInspectorWindowID) }
            .onDisappear { syncCoordinator.openCompanionIDs.remove(PitWallConstants.driverInspectorWindowID) }
            .task {
                wireMasterTelemetrySync()
                await prefetchPastSeasonsIfNeeded()
            }
        }
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .windowStyle(.plain)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 500, height: 640)

        // MARK: - Standalone Strategy & Telemetry Graph Windows
        WindowGroup("Race Graph", id: PitWallConstants.graphsWindowID, for: RaceGraphKind.self) { $kind in
            if let kind {
                RaceGraphWindowView(store: store, kind: kind)
                    .environment(\.telemetryUnits, settings.telemetryUnits)
                    .background(
                        GraphWindowGeometry(
                            defaultSize: RaceGraphWindowView<LiveTelemetryStore>.defaultSize(for: kind),
                            minimumSize: RaceGraphWindowView<LiveTelemetryStore>.minimumSize(for: kind)
                        )
                    )
                    .task {
                        wireMasterTelemetrySync()
                        await prefetchPastSeasonsIfNeeded()
                    }
            }
        }
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .windowStyle(.plain)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 420, height: 340)

        // MARK: - Multi-Window Driver Onboards & Custom Streams (Followers)
        WindowGroup(id: PitWallConstants.videoFeedWindowID, for: FollowerWindow.self) { $window in
            Group {
                if case .onboard = window, syncCoordinator.activeSession?.sessionKey != store.selectedSession?.sessionKey {
                    if let error = store.errorMessage {
                        ContentUnavailableView("Onboard unavailable", systemImage: "video.slash", description: Text(error))
                    } else {
                        ProgressView("Loading race…")
                    }
                } else if let window, let config = window.resolve(
                    drivers: store.drivers,
                    raceURL: syncCoordinator.onboardLaunchURL(fallback: settings.resolvedF1TVURL)
                ) {
                    SpatialVideoPlayerView(
                        config: config,
                        drivers: store.drivers,
                        syncCoordinator: syncCoordinator,
                        isMasterFeed: false,
                        catalogClient: catalogClient,
                        onSyncVideoOffset: { wallClock, elapsed in
                            syncTelemetry(wallClock: wallClock, elapsedVideoSeconds: elapsed)
                        }
                    )
                    .id(config.isOnboard ? syncCoordinator.activeRaceLoadGeneration : 0)
                } else if case .onboard(let code) = window {
                    ContentUnavailableView("\(code) unavailable for this race", systemImage: "video.slash")
                }
            }
            .videoWindowSizing(for: window)
            .modifier(OnboardPresenceModifier(window: window, syncCoordinator: syncCoordinator))
            .task {
                wireMasterTelemetrySync()
                await prefetchPastSeasonsIfNeeded()
            }
        }
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .windowStyle(.plain)
        .defaultSize(width: 832, height: 468)

        // MARK: - Settings Window
        Window("Settings", id: PitWallConstants.settingsWindowID) {
            SettingsSceneContainer(store: store, settings: settings)
        }
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .defaultSize(width: 540, height: 620)
    }

    // MARK: - Shared Bootstrap & Master Sync

    @MainActor
    private func wireMasterTelemetrySync() {
        // Correct accumulated drift even when the track window (which advances replay) is closed.
        syncCoordinator.onMasterClockTick = { [weak store] wallClock, elapsed, playing in
            guard let store, case .replay(let key) = store.syncClock.playbackMode,
                  key == syncCoordinator.activeSession?.sessionKey,
                  store.selectedSession?.isDemo == false else { return }
            _ = syncTelemetry(wallClock: wallClock, elapsedVideoSeconds: elapsed, into: store,
                              isPlaying: playing, correctingDrift: true)
        }
        syncCoordinator.onMasterSyncTelemetry = { [weak store] wallClock, elapsed, isPlaying in
            guard let store else { return }
            _ = syncTelemetry(wallClock: wallClock, elapsedVideoSeconds: elapsed, into: store, isPlaying: isPlaying)
        }
    }

    @MainActor
    private func prefetchPastSeasonsIfNeeded() async {
        guard !hasFetchedPastSeasons else { return }
        hasFetchedPastSeasons = true

        appLogger.notice("Prefetching F1 historical sessions (2026 -> 2025 fallback)...")
        await store.refreshSessions(year: 2026)
        if store.errorMessage == nil, !store.availableSessions.contains(where: { !$0.isDemo }) {
            appLogger.notice("No 2026 sessions returned; falling back to 2025 season.")
            await store.refreshSessions(year: 2025)
        }
    }

    @MainActor
    private func syncTelemetry(
        wallClock: Date?,
        elapsedVideoSeconds: TimeInterval,
        into targetStore: LiveTelemetryStore? = nil,
        isPlaying: Bool? = nil,
        correctingDrift: Bool = false
    ) -> String {
        let activeStore = targetStore ?? store
        guard !activeStore.drivers.isEmpty else {
            appLogger.warning("Sync ignored: no telemetry session/drivers currently loaded.")
            return "Load a session first (no drivers)"
        }

        let clock = activeStore.syncClock
        switch clock.playbackMode {
        case .live:
            guard let wallClock else { return "Live sync needs HLS program-date-time" }
            activeStore.alignToVideoTimestamp(wallClock)
            if let isPlaying {
                activeStore.syncClock.isPlaying = isPlaying
            }
            appLogger.notice("Aligned telemetry via wall-clock timestamp: \(wallClock.ISO8601Format(), privacy: .public)")
            return "Synced (Wall-Clock)"
        case .replay(let key):
            let duration = max(clock.sessionEndTime.timeIntervalSince(clock.sessionStartTime), 1.0)
            let isDemo = activeStore.selectedSession?.isDemo == true
            let calibratedOffset = isDemo ? 0 : syncCoordinator.videoToTelemetryOffset(for: key)
            let adjustedSeconds: TimeInterval
            if !isDemo, !syncCoordinator.hasVideoCalibration(for: key), let wallClock,
               wallClock >= clock.sessionStartTime, wallClock <= clock.sessionEndTime {
                adjustedSeconds = wallClock.timeIntervalSince(clock.sessionStartTime)
            } else {
                adjustedSeconds = elapsedVideoSeconds + calibratedOffset
            }
            let clampedOffset: TimeInterval
            let labelPrefix: String
            if isDemo && adjustedSeconds > duration {
                clampedOffset = max(0, adjustedSeconds).truncatingRemainder(dividingBy: duration)
                labelPrefix = "Demo (2m cap) @"
            } else {
                clampedOffset = min(max(0, adjustedSeconds), duration)
                labelPrefix = "Synced Replay @"
            }
            let target = activeStore.syncClock.sessionStartTime.addingTimeInterval(clampedOffset)
            if let isPlaying {
                // Hold the clock at the boundary during the intro and after the last sample.
                let shouldPlay = isPlaying && (isDemo || (adjustedSeconds >= 0 && adjustedSeconds < duration))
                if activeStore.syncClock.isPlaying != shouldPlay {
                    activeStore.syncClock.isPlaying = shouldPlay
                }
            }
            if correctingDrift && abs(target.timeIntervalSince(clock.currentPlaybackTime)) < 1 {
                return "In sync"
            }
            if correctingDrift {
                activeStore.seek(to: target, prioritizeCancelExisting: false)
                return "Corrected replay drift"
            }
            activeStore.setDelayOffset(0.0)
            activeStore.seek(to: target)
            let formatted = TimingFormatter.formatElapsed(clampedOffset)
            appLogger.notice("Aligned replay to video elapsed \(elapsedVideoSeconds, format: .fixed(precision: 2))s (offset=\(calibratedOffset, format: .fixed(precision: 1))s) -> clamped \(clampedOffset, format: .fixed(precision: 2))s (isDemo=\(isDemo, privacy: .public), duration=\(duration, format: .fixed(precision: 0))s)")
            return "\(labelPrefix) \(formatted)"
        }
    }
}

// MARK: - Scene Containers

private struct RaceHubSceneContainer: View {
    let store: LiveTelemetryStore
    let settings: AppSettingsStore
    let syncCoordinator: PlaybackSyncCoordinator
    let catalogClient: F1TVCatalogClient

    @Environment(\.openWindow) private var openWindow
    @State private var showingLoginSheet = false
    @State private var launchingRace: SessionSummary?
    private let f1Auth = F1TVSessionAuth.shared

    var body: some View {
        RaceHubView(
            store: store,
            syncCoordinator: syncCoordinator,
            onConnectLive: {
                guard await f1Auth.refreshFromWebCookies(), f1Auth.isAuthenticated,
                      let token = f1Auth.subscriptionToken else {
                    throw F1TimingConnection.Failure.rejected(401)
                }
                let session = try await store.connectF1Timing(token: token, delay: settings.preferredDelayOffset)
                let match = await catalogClient.resolveRaceURL(for: session)
                syncCoordinator.activateRace(session, videoURL: match?.url ?? settings.resolvedF1TVURL,
                                             isDirectVideoURL: match != nil)
                openCompanions()
            },
            onSelectRace: { session in
                await launchRace(session)
            },
            onOpenWorldFeed: {
                openWindow(id: PitWallConstants.mainWorldFeedWindowID)
            },
            onOpenTrackVolume: {
                openWindow(id: PitWallConstants.volumetricWindowID)
            },
            timingContent: {
                if let launchingRace {
                    ProgressView("Loading \(launchingRace.displayTitle)…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if syncCoordinator.activeSession?.sessionKey != store.selectedSession?.sessionKey {
                    ContentUnavailableView("Race unavailable", systemImage: "flag.checkered",
                                           description: Text(store.errorMessage ?? "Return to Race Hub to try again."))
                } else {
                    TimingTowerContainer(store: store, settings: settings, syncCoordinator: syncCoordinator)
                }
            },
            onOpenInspector: {
                openWindow(id: PitWallConstants.driverInspectorWindowID)
            },
            onOpenOnboard: { driver in
                let raceURL = syncCoordinator.onboardLaunchURL(fallback: settings.resolvedF1TVURL)
                openWindow.openFeed(.driverOnboard(driver: driver, url: raceURL))
            },
            onOpenSettings: {
                openWindow(id: PitWallConstants.settingsWindowID)
            },
            isF1TVAuthenticated: f1Auth.isAuthenticated,
            onSignInF1TV: {
                showingLoginSheet = true
            }
        )
        .sheet(isPresented: $showingLoginSheet) {
            F1TVLoginSheetView(auth: f1Auth) {
                Task { await store.refreshSessions(year: store.requestedYear) }
            }
        }
        .task {
            await f1Auth.refreshFromWebCookies()
        }
    }

    @MainActor
    private func launchRace(_ session: SessionSummary) async {
        // Returning from the picker must not reset the master clock or reload the replay.
        if !store.syncClock.playbackMode.isLive, store.errorMessage == nil,
           syncCoordinator.canResumeRace(session.sessionKey, loadedSessionKey: store.selectedSession?.sessionKey) {
            openCompanions()
            return
        }
        launchingRace = session
        defer { launchingRace = nil }

        // Resolve best F1 TV URL: saved bookmark -> public catalog match -> search fallback.
        let resolvedURL: URL
        let isDirect: Bool

        let saved = syncCoordinator.savedVideoURL(for: session)
        if saved == nil, syncCoordinator.savedVideoURL(for: session.sessionKey) != nil {
            appLogger.notice("Discarding mismatched F1 TV bookmark for session \(session.sessionKey)")
            syncCoordinator.clearSavedVideoURL(for: session.sessionKey)
        }
        if !session.isDemo, let saved {
            resolvedURL = saved
            isDirect = PlaybackSyncCoordinator.isDirectF1TVDetailURL(saved)
            appLogger.notice("Using bookmarked F1 TV URL for session \(session.sessionKey): \(saved.absoluteString, privacy: .public)")
        } else if let catalogMatch = await catalogClient.resolveRaceURL(for: session) {
            resolvedURL = catalogMatch.url
            isDirect = true
            appLogger.notice("Resolved F1 TV catalog match '\(catalogMatch.title, privacy: .public)' -> \(catalogMatch.url.absoluteString, privacy: .public)")
        } else {
            resolvedURL = F1TVCatalogClient.archiveFallbackURL(for: session)
            isDirect = false
            appLogger.notice("No direct catalog match for \(session.displayTitle, privacy: .public); opening F1 TV archive fallback.")
        }

        syncCoordinator.activateRace(session, videoURL: resolvedURL, isDirectVideoURL: isDirect)

        openCompanions()
        await store.loadSession(session)
        // The feed may have paused or sought while the timing data was downloading.
        if store.selectedSession?.sessionKey == session.sessionKey, syncCoordinator.autoSyncEnabled {
            syncCoordinator.syncTelemetryToCurrentMaster()
        }
    }

    private func openCompanions() {
        if syncCoordinator.openWorldFeedOnLaunch,
           !syncCoordinator.openCompanionIDs.contains(PitWallConstants.mainWorldFeedWindowID) {
            openWindow(id: PitWallConstants.mainWorldFeedWindowID)
        }
        if syncCoordinator.openTrackVolumeOnLaunch,
           !syncCoordinator.openCompanionIDs.contains(PitWallConstants.volumetricWindowID) {
            openWindow(id: PitWallConstants.volumetricWindowID)
        }
        if syncCoordinator.openInspectorOnLaunch,
           !syncCoordinator.openCompanionIDs.contains(PitWallConstants.driverInspectorWindowID) {
            openWindow(id: PitWallConstants.driverInspectorWindowID)
        }
    }
}

private struct TabletopSceneContainer: View {
    let store: LiveTelemetryStore

    @Environment(\.openWindow) private var openWindow
    @State private var showingGraphPicker = false

    var body: some View {
        TabletopTrackView(store: store, onYaw: { store.tabletopYaw = $0 }) { tappedDriver in
            if tappedDriver != nil {
                openWindow(id: PitWallConstants.driverInspectorWindowID)
            }
        }
    }
}

private struct TimingTowerContainer: View {
    let store: LiveTelemetryStore
    let settings: AppSettingsStore
    let syncCoordinator: PlaybackSyncCoordinator

    @Environment(\.openWindow) private var openWindow
    @State private var showingGraphPicker = false

    var body: some View {
        VStack(spacing: 8) {
            TimingTowerView(
                store: store,
                openOnboardAcronyms: syncCoordinator.openOnboardAcronyms,
                onOpenInspector: { _ in
                    openWindow(id: PitWallConstants.driverInspectorWindowID)
                },
                onOpenOnboard: { driver in
                    let raceURL = syncCoordinator.onboardLaunchURL(fallback: settings.resolvedF1TVURL)
                    openWindow.openFeed(.driverOnboard(driver: driver, url: raceURL))
                }
            )
            .environment(\.telemetryUnits, settings.telemetryUnits)

            RaceControlBannerView(
                messages: store.timingSnapshot.activeMessages,
                flagStatus: store.timingSnapshot.flagStatus
            )
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
        .toolbar {
            if let session = store.selectedSession, !session.isDemo {
                ToolbarItem(placement: .topBarTrailing) {
                    if store.syncClock.playbackMode.isLive {
                        Button {
                            openWindow(id: PitWallConstants.settingsWindowID)
                        } label: {
                            Label("Live Delay", systemImage: "clock.arrow.circlepath")
                        }
                    } else {
                        RaceTimingSyncControls(store: store, coordinator: syncCoordinator)
                            .id(session.sessionKey)
                    }
                }
            }
        }
        .ornament(
            visibility: .visible,
            attachmentAnchor: .scene(.bottom),
            contentAlignment: .top
        ) {
            HStack(spacing: 10) {
                Button {
                    openWindow(id: PitWallConstants.volumetricWindowID)
                } label: {
                    Label("3D Track", systemImage: "cube.transparent")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .hoverEffect(.highlight)

                Button {
                    openWindow(id: PitWallConstants.mainWorldFeedWindowID)
                } label: {
                    Label("Main Feed", systemImage: "tv")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .hoverEffect(.highlight)

                Button {
                    showingGraphPicker = true
                } label: {
                    Label("Graphs", systemImage: "chart.xyaxis.line")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .hoverEffect(.highlight)
                .popover(isPresented: $showingGraphPicker) {
                    GraphPickerPopoverView(session: store.selectedSession, isLive: store.syncClock.playbackMode.isLive) { kind in
                        showingGraphPicker = false
                        openWindow(id: PitWallConstants.graphsWindowID, value: kind)
                    }
                }

                Button {
                    openWindow(id: PitWallConstants.driverInspectorWindowID)
                } label: {
                    Label("Telemetry", systemImage: "gauge.with.dots.needle.67percent")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .hoverEffect(.highlight)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .glassBackgroundEffect()
        }
    }
}

/// Balances open/close registration for driver onboard windows inside `PlaybackSyncCoordinator`.
private struct OnboardPresenceModifier: ViewModifier {
    let window: FollowerWindow?
    let syncCoordinator: PlaybackSyncCoordinator

    @State private var registeredAcronym: String?

    private var desiredAcronym: String? {
        if case .onboard(let code) = window {
            return code.uppercased()
        }
        return nil
    }

    func body(content: Content) -> some View {
        content
            .onAppear {
                updateRegistration(to: desiredAcronym)
            }
            .onChange(of: desiredAcronym) { _, newValue in
                updateRegistration(to: newValue)
            }
            .onDisappear {
                updateRegistration(to: nil)
            }
    }

    private func updateRegistration(to newCode: String?) {
        guard newCode != registeredAcronym else { return }
        if let old = registeredAcronym {
            syncCoordinator.registerOnboardClosed(acronym: old)
        }
        if let next = newCode {
            syncCoordinator.registerOnboardOpen(acronym: next)
        }
        registeredAcronym = newCode
    }
}

private struct DriverInspectorSceneContainer: View {
    let store: LiveTelemetryStore
    let settings: AppSettingsStore
    let syncCoordinator: PlaybackSyncCoordinator

    @Environment(\.openWindow) private var openWindow
    @State private var showingGraphPicker = false

    var body: some View {
        DriverTelemetryInspectorView(store: store) { driver in
            let raceURL = syncCoordinator.onboardLaunchURL(fallback: settings.resolvedF1TVURL)
            openWindow.openFeed(.driverOnboard(driver: driver, url: raceURL))
        }
        .environment(\.telemetryUnits, settings.telemetryUnits)
    }
}

private struct SettingsSceneContainer: View {
    let store: LiveTelemetryStore
    let settings: AppSettingsStore

    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        SettingsView(store: store, settings: settings) {
            dismissWindow(id: PitWallConstants.settingsWindowID)
        }
    }
}

private extension View {
    func videoWindowSizing(for follower: FollowerWindow? = nil) -> some View {
        let width: CGFloat
        if case .onboard = follower {
            width = 320
        } else {
            width = 560
        }
        let minimum = CGSize(width: width, height: width * 9 / 16)
        return aspectRatio(16.0 / 9.0, contentMode: .fit)
            .frame(minWidth: minimum.width, minHeight: minimum.height)
            .background(VideoWindowGeometry(minimum: minimum))
    }
}

/// Sets freeform compact minimum and initial sizes for each standalone graph window.
private struct GraphWindowGeometry: UIViewRepresentable {
    let defaultSize: CGSize
    let minimumSize: CGSize

    final class Anchor: UIView {
        var defaultSize: CGSize = .zero
        var minimumSize: CGSize = .zero
        private var hasApplied = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            applyIfNeeded()
        }

        private func applyIfNeeded() {
            guard !hasApplied, let window, let scene = window.windowScene else { return }
            hasApplied = true
            let preferences = UIWindowScene.GeometryPreferences.Vision(
                size: defaultSize,
                minimumSize: minimumSize,
                resizingRestrictions: .freeform
            )
            scene.requestGeometryUpdate(preferences) { error in
                appLogger.warning("Graph window sizing failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func makeUIView(context: Context) -> Anchor {
        let view = Anchor()
        view.defaultSize = defaultSize
        view.minimumSize = minimumSize
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: Anchor, context: Context) {
        uiView.defaultSize = defaultSize
        uiView.minimumSize = minimumSize
    }
}

/// Apply the restriction to the window containing this player, including restored windows.
private struct VideoWindowGeometry: UIViewRepresentable {
    let minimum: CGSize

    final class Anchor: UIView {
        var minimum: CGSize = .zero {
            didSet {
                if minimum != oldValue { applyGeometry() }
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            applyGeometry()
        }

        private func applyGeometry() {
            guard let window, let scene = window.windowScene else { return }
            let width = max(window.bounds.width, minimum.width)
            let preferences = UIWindowScene.GeometryPreferences.Vision(
                size: CGSize(width: width, height: width * 9 / 16),
                minimumSize: minimum,
                resizingRestrictions: .uniform
            )
            scene.requestGeometryUpdate(preferences) { error in
                appLogger.warning("Video window sizing failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func makeUIView(context: Context) -> Anchor {
        let view = Anchor()
        view.minimum = minimum
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: Anchor, context: Context) {
        uiView.minimum = minimum
    }
}

private struct RaceTimingSyncControls: View {
    let store: LiveTelemetryStore
    let coordinator: PlaybackSyncCoordinator
    @State private var showingOptions = false
    @State private var lap = 1
    @State private var feedback: String?
    @State private var confirmation: UUID?

    private var offsetText: String {
        String(format: "%+.3f s", coordinator.activeVideoToTelemetryOffset)
    }

    var body: some View {
        HStack(spacing: 8) {
            Button {
                if store.selectedSession?.isQualifying == true {
                    feedback = nil
                    showingOptions = true
                } else {
                    match(1, lightsOut: true)
                }
            } label: {
                Label(confirmation == nil ? (store.selectedSession?.isQualifying == true ? "Quali Sync" : "Lights Out") : "Saved",
                      systemImage: confirmation == nil ? "flag.fill" : "checkmark.circle.fill")
                    .labelStyle(.titleAndIcon)
            }
            .tint(confirmation == nil ? nil : Color.green)
            .help(store.selectedSession?.isQualifying == true ? "Match a qualifying clock" : "Align lap 1 with the current Main Feed time")
            .task(id: confirmation) {
                guard let current = confirmation else { return }
                try? await Task.sleep(for: .seconds(3))
                if !Task.isCancelled, confirmation == current { confirmation = nil }
            }

            Button {
                showingOptions.toggle()
            } label: {
                Label("Adjust Sync", systemImage: "slider.horizontal.3")
                    .labelStyle(.iconOnly)
            }
            .popover(isPresented: $showingOptions) {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Main Feed Sync").font(.headline)
                    if let race = store.selectedSession {
                        Text("\(String(race.year)) · \(race.circuitShortName) · \(race.sessionName)")
                            .font(.subheadline.bold())
                    }
                    if store.selectedSession?.isQualifying == true {
                        Text(feedback ?? "Pause the Main Feed when the qualifying clock starts or reaches zero. Match the same period below.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        ForEach(store.qualifyingPeriods, id: \.name) { period in
                            HStack {
                                Text(period.name).bold()
                                Spacer()
                                Button(period.scheduledFallback ? "Scheduled start" : "Start") {
                                    align(period.start, label: "\(period.name) start", confirm: true)
                                }
                                if let finish = period.finish {
                                    Button("0:00") {
                                        align(finish, label: "\(period.name) finish", confirm: true)
                                    }
                                }
                            }
                        }
                    } else {
                        Text(feedback ?? "Pause the Main Feed at lights out or when the leader starts a lap.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack {
                            Stepper("Lap \(lap)", value: $lap, in: 1...max(1, store.timingSnapshot.totalLaps))
                            Button("Match Lap") { match(lap) }
                        }
                    }
                    Divider()
                    HStack {
                        Text("Timing offset (s)")
                        Spacer()
                        Text(offsetText)
                            .monospacedDigit()
                        Button {
                            guard let key = store.selectedSession?.sessionKey else { return }
                            confirmation = nil
                            coordinator.resetVideoToTelemetryOffset(for: key)
                            feedback = "Timing offset reset"
                        } label: {
                            Label("Reset offset", systemImage: "arrow.counterclockwise").labelStyle(.iconOnly)
                        }
                    }
                    HStack(spacing: 4) {
                        ForEach([-1.0, -0.1, -0.05, 0.05, 0.1, 1.0], id: \.self) { delta in
                            let label = String(format: "%+.2g", delta)
                            Button {
                                confirmation = nil
                                coordinator.adjustActiveVideoOffset(by: delta)
                                feedback = "Timing offset adjusted by \(label) s"
                            } label: {
                                Text(verbatim: label)
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                                    .frame(maxWidth: .infinity)
                            }
                            .controlSize(.small)
                            .accessibilityLabel("Adjust timing by \(label) seconds")
                        }
                    }
                    Button("Sync All") {
                        feedback = coordinator.triggerManualSyncAll() == nil
                            ? "Start the Main Feed first" : "Synced to the Main Feed"
                    }
                }
                .padding(22)
                .frame(width: 430)
            }
        }
    }

    private func match(_ number: Int, lightsOut: Bool = false) {
        confirmation = nil
        guard let start = store.lapStartTimestamp(for: number) else {
            feedback = "Lap \(number) has no recorded start time"
            showingOptions = true
            return
        }
        align(start, label: "Lap \(number)", confirm: lightsOut)
    }

    private func align(_ start: Date, label: String, confirm: Bool) {
        confirmation = nil
        guard let key = store.selectedSession?.sessionKey, key == coordinator.activeSession?.sessionKey,
              store.syncClock.playbackMode == .replay(sessionKey: key) else {
            feedback = "Wait for this session to finish loading"
            showingOptions = true
            return
        }
        guard coordinator.calibrateActiveOffset(to: start, sessionStartTime: store.syncClock.sessionStartTime) != nil else {
            feedback = "Start the Main Feed first"
            showingOptions = true
            return
        }
        feedback = "\(label) aligned to the Main Feed"
        if confirm { confirmation = UUID() }
    }
}
