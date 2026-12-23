import Foundation
import os
import PitWallDataEngine
import PitWallShared
import SwiftUI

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
        let liveStore = LiveTelemetryStore()
        let coordinator = PlaybackSyncCoordinator(defaultURL: initialSettings.resolvedF1TVURL)

        // Synchronously load the bundled Spa-Francorchamps demo before ANY scene renders so
        // drivers, circuit geometry, and replay telemetry are immediately available everywhere.
        Self.loadBundledDemo(into: liveStore)
        coordinator.activeSession = liveStore.selectedSession

        _store = State(initialValue: liveStore)
        _settings = State(initialValue: initialSettings)
        _syncCoordinator = State(initialValue: coordinator)
    }

    var body: some Scene {
        // MARK: - Primary Race Hub Window (Opens Alone on Launch)
        Window("PitWall Race Hub", id: PitWallConstants.raceHubWindowID) {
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
        .defaultLaunchBehavior(.presented)
        .defaultSize(width: 1080, height: 740)

        // MARK: - OS-Enforced Singleton World Feed Window (Master Clock)
        Window("F1 TV — World Feed", id: PitWallConstants.mainWorldFeedWindowID) {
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
            .frame(minWidth: 560, minHeight: 340)
            .onAppear { syncCoordinator.openCompanionIDs.insert(PitWallConstants.mainWorldFeedWindowID) }
            .onDisappear { syncCoordinator.openCompanionIDs.remove(PitWallConstants.mainWorldFeedWindowID) }
            .task {
                wireMasterTelemetrySync()
                await prefetchPastSeasonsIfNeeded()
            }
        }
        .defaultLaunchBehavior(.suppressed)
        .windowStyle(.plain)
        .defaultSize(width: 820, height: 500)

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
        .windowStyle(.volumetric)
        .defaultSize(width: 1.25, height: 0.72, depth: 1.25, in: .meters)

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
        .windowStyle(.plain)
        .defaultSize(width: 500, height: 640)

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
            .frame(minWidth: 560, minHeight: 340)
            .task {
                wireMasterTelemetrySync()
                await prefetchPastSeasonsIfNeeded()
            }
        }
        .defaultLaunchBehavior(.suppressed)
        .windowStyle(.plain)
        .defaultSize(width: 820, height: 500)

        // MARK: - Settings Window
        Window("Settings", id: PitWallConstants.settingsWindowID) {
            SettingsSceneContainer(store: store, settings: settings)
        }
        .defaultLaunchBehavior(.suppressed)
        .defaultSize(width: 540, height: 620)
    }

    // MARK: - Shared Bootstrap & Master Sync

    @MainActor
    private static func loadBundledDemo(into store: LiveTelemetryStore) {
        guard store.circuit == nil else { return }
        guard let url = Bundle.main.url(forResource: "SampleRaceData", withExtension: "json") else {
            appLogger.error("Bundled SampleRaceData.json resource not found in app bundle.")
            store.errorMessage = "Bundled SampleRaceData.json resource not found."
            return
        }
        do {
            try store.loadBundledDemo(from: url)
            if store.selectedDriverNumber == nil,
               let leaderNumber = store.timingSnapshot.positions.first?.driverNumber ?? store.drivers.first?.driverNumber {
                store.selectDriver(leaderNumber)
            }
            appLogger.notice("Loaded bundled Spa demo: \(store.drivers.count, privacy: .public) drivers.")
        } catch {
            appLogger.error("Failed to decode SampleRaceData.json: \(error.localizedDescription, privacy: .public)")
            store.errorMessage = "Failed to load bundled demo data: \(error.localizedDescription)"
        }
    }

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

        appLogger.notice("Prefetching OpenF1 historical sessions (2026 -> 2025 fallback)...")
        await store.refreshSessions(year: 2026)
        if !store.availableSessions.contains(where: { !$0.isDemo }) {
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
            if correctingDrift && abs(target.timeIntervalSince(clock.currentPlaybackTime)) < 1 {
                return "In sync"
            }
            if correctingDrift {
                activeStore.seek(to: target, prioritizeCancelExisting: false)
                return "Corrected replay drift"
            }
            activeStore.setDelayOffset(0.0)
            activeStore.seek(to: target)
            if let isPlaying {
                activeStore.syncClock.isPlaying = isPlaying
            }
            let totalSec = Int(clampedOffset)
            let formatted = totalSec >= 3600
                ? String(format: "%d:%02d:%02d", totalSec / 3600, (totalSec % 3600) / 60, totalSec % 60)
                : String(format: "%02d:%02d", totalSec / 60, totalSec % 60)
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
            },
            onCalibrateToLap: { lapNumber in
                guard let lapStart = store.lapStartTimestamp(for: lapNumber) else {
                    return "Lap \(lapNumber) timestamp unavailable"
                }
                guard let offset = syncCoordinator.calibrateActiveOffset(
                    to: lapStart,
                    sessionStartTime: store.syncClock.sessionStartTime
                ) else {
                    return "Start World Feed video first"
                }
                let absSec = Int(abs(offset).rounded())
                let formatted = String(format: "%@%d:%02d", offset >= 0 ? "+" : "−", absSec / 60, absSec % 60)
                appLogger.notice("Calibrated intro offset to Lap \(lapNumber): \(offset, format: .fixed(precision: 1))s")
                return "Locked to Lap \(lapNumber) (\(formatted))"
            }
        )
        .sheet(isPresented: $showingLoginSheet) {
            F1TVLoginSheetView(auth: f1Auth)
        }
        .task {
            await f1Auth.refreshFromWebCookies()
        }
    }

    @MainActor
    private func launchRace(_ session: SessionSummary) async {
        // Returning from the picker must not reset the master clock or reload the replay.
        if store.errorMessage == nil,
           syncCoordinator.canResumeRace(session.sessionKey, loadedSessionKey: store.selectedSession?.sessionKey) {
            openCompanions()
            return
        }
        launchingRace = session
        defer { launchingRace = nil }

        // Resolve best F1 TV URL: saved bookmark -> public catalog match -> search fallback.
        let resolvedURL: URL
        let isDirect: Bool

        if !session.isDemo, let saved = syncCoordinator.savedVideoURL(for: session.sessionKey) {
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

    var body: some View {
        TabletopTrackView(store: store) { tappedDriver in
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
    @State private var showingVideoLauncher = false

    var body: some View {
        VStack(spacing: 8) {
            TimingTowerView(
                store: store,
                onOpenInspector: { _ in
                    openWindow(id: PitWallConstants.driverInspectorWindowID)
                },
                onOpenOnboard: { driver in
                    let raceURL = syncCoordinator.onboardLaunchURL(fallback: settings.resolvedF1TVURL)
                    openWindow.openFeed(.driverOnboard(driver: driver, url: raceURL))
                }
            )

            RaceControlBannerView(
                messages: store.timingSnapshot.activeMessages,
                flagStatus: store.timingSnapshot.flagStatus
            )
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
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
                    Label("World Feed", systemImage: "tv")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .hoverEffect(.highlight)

                Button {
                    showingVideoLauncher = true
                } label: {
                    Label("Multi-Cam", systemImage: "rectangle.grid.2x2")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .hoverEffect(.highlight)
                .popover(isPresented: $showingVideoLauncher) {
                    VideoWindowLauncherView(
                        drivers: store.drivers,
                        f1TVBaseURL: syncCoordinator.onboardLaunchURL(fallback: settings.resolvedF1TVURL)
                    )
                    .frame(width: 440, height: 500)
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

private struct DriverInspectorSceneContainer: View {
    let store: LiveTelemetryStore
    let settings: AppSettingsStore
    let syncCoordinator: PlaybackSyncCoordinator

    @Environment(\.openWindow) private var openWindow

    var body: some View {
        DriverTelemetryInspectorView(store: store) { driver in
            let raceURL = syncCoordinator.onboardLaunchURL(fallback: settings.resolvedF1TVURL)
            openWindow.openFeed(.driverOnboard(driver: driver, url: raceURL))
        }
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
