import PitWallShared
import SwiftUI

public enum RaceHubSessionFilter: String, CaseIterable, Identifiable, Sendable {
    case races = "Races"
    case sprints = "Sprints"
    case qualifying = "Qualifying"
    case all = "All"

    public var id: String { rawValue }
}

/// Primary visionOS Race Hub launcher window.
///
/// Opens alone on launch so the user can pick a race (Demo, 2026, 2025, or 2024), choose which
/// companion windows open alongside it (World Feed, 3D Track, Inspector), spawn
/// synced Driver Onboards, and trigger a manual **Sync All** command matching the World Feed master clock.
@MainActor
public struct RaceHubView<Store: TelemetryStore, TimingContent: View>: View {
    private let store: Store
    private let syncCoordinator: PlaybackSyncCoordinator
    private let onSelectRace: (SessionSummary) async -> Void
    private let onOpenWorldFeed: () -> Void
    private let onOpenTrackVolume: () -> Void
    private let timingContent: () -> TimingContent
    private let onOpenInspector: () -> Void
    private let onOpenOnboard: (DriverInfo) -> Void
    private let onOpenSettings: () -> Void
    private let isF1TVAuthenticated: Bool
    private let onSignInF1TV: (() -> Void)?
    private let onCalibrateToLap: ((Int) -> String?)?

    @State private var selectedYear: Int = 2026
    @State private var hasUserChangedYear: Bool = false
    @State private var sessionFilter: RaceHubSessionFilter = .races
    @State private var searchText: String = ""
    @State private var isLoadingSeason: Bool = false
    @State private var launchingSessionKey: Int?
    @State private var showingTimingTower = false
    @State private var syncFeedbackText: String?
    @State private var matchLapNumber: Int = 1

    private static var availableYears: [Int] { [2026, 2025, 2024] }

    public init(
        store: Store,
        syncCoordinator: PlaybackSyncCoordinator,
        onSelectRace: @escaping (SessionSummary) async -> Void,
        onOpenWorldFeed: @escaping () -> Void,
        onOpenTrackVolume: @escaping () -> Void,
        @ViewBuilder timingContent: @escaping () -> TimingContent,
        onOpenInspector: @escaping () -> Void,
        onOpenOnboard: @escaping (DriverInfo) -> Void,
        onOpenSettings: @escaping () -> Void,
        isF1TVAuthenticated: Bool = false,
        onSignInF1TV: (() -> Void)? = nil,
        onCalibrateToLap: ((Int) -> String?)? = nil
    ) {
        self.store = store
        self.syncCoordinator = syncCoordinator
        self.onSelectRace = onSelectRace
        self.onOpenWorldFeed = onOpenWorldFeed
        self.onOpenTrackVolume = onOpenTrackVolume
        self.timingContent = timingContent
        self.onOpenInspector = onOpenInspector
        self.onOpenOnboard = onOpenOnboard
        self.onOpenSettings = onOpenSettings
        self.isF1TVAuthenticated = isF1TVAuthenticated
        self.onSignInF1TV = onSignInF1TV
        self.onCalibrateToLap = onCalibrateToLap
    }

    private var filteredSessions: [SessionSummary] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return store.availableSessions.filter { session in
            if session.isDemo {
                return query.isEmpty || session.displayTitle.lowercased().contains(query) || session.circuitShortName.lowercased().contains(query)
            }

            guard session.year == selectedYear else { return false }

            let matchesFilter: Bool
            switch sessionFilter {
            case .races:
                matchesFilter = session.sessionType.localizedCaseInsensitiveContains("Race")
                    && !session.sessionName.localizedCaseInsensitiveContains("Sprint")
            case .sprints:
                matchesFilter = session.sessionName.localizedCaseInsensitiveContains("Sprint")
            case .qualifying:
                matchesFilter = session.sessionType.localizedCaseInsensitiveContains("Qualifying")
                    || session.sessionName.localizedCaseInsensitiveContains("Qualifying")
            case .all:
                matchesFilter = true
            }

            guard matchesFilter else { return false }
            guard !query.isEmpty else { return true }
            return session.countryName.lowercased().contains(query)
                || session.circuitShortName.lowercased().contains(query)
                || session.location.lowercased().contains(query)
                || session.sessionName.lowercased().contains(query)
        }
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    companionWindowStrip

                    if let errorMessage = store.errorMessage {
                        HStack(spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Text(errorMessage)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                            Spacer()
                        }
                        .padding(12)
                        .background(Color.orange.opacity(0.16), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.orange.opacity(0.45), lineWidth: 0.9))
                    }

                    if let active = syncCoordinator.activeSession ?? store.selectedSession {
                        activeRaceControlCard(active)
                    }

                    seasonFilterBar

                    if isLoadingSeason && filteredSessions.isEmpty {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Loading \(selectedYear) OpenF1 race calendar…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 48)
                    } else if filteredSessions.isEmpty {
                        ContentUnavailableView(
                            "No Matching Sessions",
                            systemImage: "flag.checkered",
                            description: Text("Try another season year, filter pill, or search term.")
                        )
                        .padding(.vertical, 32)
                    } else {
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 270, maximum: 360), spacing: 14)],
                            spacing: 14
                        ) {
                            ForEach(filteredSessions) { session in
                                raceCard(session)
                            }
                        }
                    }
                }
                .padding(24)
            }
            .navigationDestination(isPresented: $showingTimingTower) {
                timingContent()
                    .navigationTitle("Race Timing")
                    .navigationBarTitleDisplayMode(.inline)
            }
            .navigationTitle("PitWall Race Hub")
            .searchable(text: $searchText, prompt: "Search country, circuit, or session")
            .toolbar {
                if let onSignInF1TV {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(action: onSignInF1TV) {
                            Label(
                                isF1TVAuthenticated ? "F1 TV Connected" : "Sign in to F1 TV",
                                systemImage: isF1TVAuthenticated ? "checkmark.shield.fill" : "person.badge.key.fill"
                            )
                            .foregroundStyle(isF1TVAuthenticated ? Color.green : Color.primary)
                        }
                        .hoverEffect(.highlight)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: onOpenSettings) {
                        Label("Settings", systemImage: "gearshape.fill")
                    }
                    .hoverEffect(.highlight)
                }
            }
        }
        .glassBackgroundEffect()
        .onDisappear { showingTimingTower = false }
        .onAppear {
            if !hasUserChangedYear, let firstNonDemo = store.availableSessions.first(where: { !$0.isDemo }) {
                selectedYear = firstNonDemo.year
            }
        }
        .onChange(of: store.availableSessions) { _, sessions in
            if !hasUserChangedYear, let firstNonDemo = sessions.first(where: { !$0.isDemo }) {
                selectedYear = firstNonDemo.year
            }
        }
    }

    // MARK: - Companion Window Launch Toggles

    private var companionWindowStrip: some View {
        @Bindable var coordinator = syncCoordinator

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Open With Race")
                    .font(.caption.weight(.black))
                    .tracking(0.8)
                    .foregroundStyle(.secondary)
                Spacer()
                Toggle(isOn: $coordinator.autoSyncEnabled) {
                    Label("Auto-Sync to World Feed", systemImage: "link")
                        .font(.caption.weight(.semibold))
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .fixedSize()
            }

            HStack(spacing: 10) {
                companionToggleChip(
                    title: "World Feed",
                    symbol: "tv.fill",
                    isOn: $coordinator.openWorldFeedOnLaunch,
                    tint: .red
                )
                companionToggleChip(
                    title: "3D Track",
                    symbol: "cube.transparent.fill",
                    isOn: $coordinator.openTrackVolumeOnLaunch,
                    tint: .cyan
                )
                companionToggleChip(
                    title: "Inspector",
                    symbol: "gauge.with.dots.needle.67percent",
                    isOn: $coordinator.openInspectorOnLaunch,
                    tint: .green
                )

                Spacer()

                HStack(spacing: 6) {
                    quickOpenButton("World Feed", symbol: "tv", action: onOpenWorldFeed)
                    quickOpenButton("3D Track", symbol: "cube.transparent", action: onOpenTrackVolume)
                    quickOpenButton("Timing", symbol: "list.number") {
                        showingTimingTower = true
                    }
                }
            }
        }
        .padding(14)
        .background(PitWallPalette.cardFill, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(PitWallPalette.cardStroke, lineWidth: 0.8)
        )
    }

    private func companionToggleChip(
        title: String,
        symbol: String,
        isOn: Binding<Bool>,
        tint: Color
    ) -> some View {
        Button {
            withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) {
                isOn.wrappedValue.toggle()
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .bold))
                Text(title)
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                Image(systemName: isOn.wrappedValue ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 12))
            }
            .foregroundStyle(isOn.wrappedValue ? tint : .secondary)
            .padding(.horizontal, 12)
            .frame(minHeight: 40)
            .background(
                Capsule()
                    .fill(isOn.wrappedValue ? tint.opacity(0.18) : Color.white.opacity(0.05))
            )
            .overlay(
                Capsule()
                    .strokeBorder(isOn.wrappedValue ? tint.opacity(0.55) : PitWallPalette.cardStroke, lineWidth: 0.9)
            )
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
    }

    private func quickOpenButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .frame(width: 40, height: 40)
                .background(PitWallPalette.cardFillStrong, in: Circle())
                .overlay(Circle().strokeBorder(PitWallPalette.cardStroke, lineWidth: 0.8))
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .help("Open \(title)")
        .accessibilityLabel("Open \(title)")
    }

    // MARK: - Active Race Control Card

    private func activeRaceControlCard(_ session: SessionSummary) -> some View {
        let isMasterActive = syncCoordinator.hasMasterSignal
        let masterTime = PitWallUIFormatter.formatElapsed(syncCoordinator.masterElapsedSeconds)
        let hasSavedLink = syncCoordinator.savedVideoURL(for: session.sessionKey) != nil

        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text("ACTIVE RACE")
                            .font(.system(size: 10, weight: .black, design: .rounded))
                            .tracking(0.8)
                            .foregroundStyle(PitWallPalette.drsOpenGreen)
                        if session.isDemo {
                            badgePill("OFFLINE DEMO", tint: PitWallPalette.demoIndigo)
                        } else if hasSavedLink {
                            badgePill("F1 TV LINK SAVED", tint: PitWallPalette.drsOpenGreen)
                        }
                    }

                    Text(session.displayTitle)
                        .font(.title3.weight(.bold))

                    HStack(spacing: 12) {
                        Label(
                            store.isLoading ? "Loading OpenF1 telemetry…" : "\(store.drivers.count) drivers loaded",
                            systemImage: store.isLoading ? "arrow.triangle.2.circlepath" : "checkmark.circle.fill"
                        )
                        .font(.caption.weight(.medium))
                        .foregroundStyle(store.isLoading ? .orange : .secondary)

                        Label(
                            isMasterActive
                                ? "World Feed \(masterTime) • \(syncCoordinator.masterIsPlaying ? "PLAYING" : "PAUSED")"
                                : "World Feed clock idle (start video to sync)",
                            systemImage: "clock.fill"
                        )
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(isMasterActive ? Color.primary : .secondary)
                    }
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 6) {
                    Button {
                        if let cmd = syncCoordinator.triggerManualSyncAll() {
                            let totalSec = max(0, Int(cmd.targetElapsedSeconds.rounded(.down)))
                            let formatted = String(format: "%d:%02d:%02d", totalSec / 3600, (totalSec % 3600) / 60, totalSec % 60)
                            syncFeedbackText = "Synced All @ \(formatted)"
                        } else {
                            syncFeedbackText = "Start World Feed video first"
                        }
                        Task { @MainActor in
                            try? await Task.sleep(for: .seconds(2.5))
                            syncFeedbackText = nil
                        }
                    } label: {
                        Label("Sync All Windows", systemImage: "arrow.triangle.2.circlepath")
                            .font(.subheadline.weight(.bold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(PitWallPalette.liveRed)
                    .hoverEffect(.highlight)

                    if let syncFeedbackText {
                        Text(syncFeedbackText)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if !session.isDemo, let onCalibrateToLap {
                videoOffsetCalibrationRow(session: session, onCalibrateToLap: onCalibrateToLap)
            }

            if !store.drivers.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("DRIVER ONBOARDS (SYNCED TO ACTIVE RACE)")
                        .font(.system(size: 9.5, weight: .black, design: .rounded))
                        .tracking(0.8)
                        .foregroundStyle(.secondary)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(store.drivers) { driver in
                                Button {
                                    onOpenOnboard(driver)
                                } label: {
                                    HStack(spacing: 6) {
                                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                                            .fill(Color(pitWallRGB: driver.teamColorRGB))
                                            .frame(width: 4, height: 18)
                                        Text("\(driver.driverNumber)")
                                            .font(.caption2.weight(.bold).monospacedDigit())
                                            .foregroundStyle(.secondary)
                                        Text(driver.acronym)
                                            .font(.caption.weight(.black))
                                        Image(systemName: "video.fill")
                                            .font(.system(size: 10))
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.horizontal, 10)
                                    .frame(minHeight: 38)
                                    .background(PitWallPalette.cardFillStrong, in: Capsule())
                                    .overlay(Capsule().strokeBorder(PitWallPalette.cardStroke, lineWidth: 0.7))
                                }
                                .buttonStyle(.plain)
                                .hoverEffect(.highlight)
                            }
                        }
                    }
                }
            }
        }
        .padding(18)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(PitWallPalette.drsOpenGreen.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(PitWallPalette.drsOpenGreen.opacity(0.35), lineWidth: 1.0)
        )
    }

    // MARK: - Video Offset Calibration Row

    private func videoOffsetCalibrationRow(
        session: SessionSummary,
        onCalibrateToLap: @escaping (Int) -> String?
    ) -> some View {
        let offset = syncCoordinator.videoToTelemetryOffset(for: session.sessionKey)
        let absSec = Int(abs(offset).rounded())
        let formattedOffset = String(
            format: "%@%d:%02d",
            offset >= 0 ? "+" : "−",
            absSec / 60,
            absSec % 60
        )

        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text("INTRO OFFSET")
                    .font(.system(size: 8.5, weight: .black, design: .rounded))
                    .tracking(0.8)
                    .foregroundStyle(.secondary)
                Text(absSec == 0 ? "0:00 (default)" : formattedOffset)
                    .font(.caption.weight(.bold).monospacedDigit())
                    .foregroundStyle(absSec == 0 ? .secondary : PitWallPalette.drsOpenGreen)
            }

            Divider().frame(height: 24)

            Button {
                syncFeedbackText = onCalibrateToLap(1)
            } label: {
                Label("Lights Out = Now", systemImage: "flag.fill")
                    .font(.caption2.weight(.bold))
            }
            .buttonStyle(.bordered)
            .hoverEffect(.highlight)

            HStack(spacing: 4) {
                Button { matchLapNumber = max(1, matchLapNumber - 1) } label: {
                    Image(systemName: "minus").font(.caption2.weight(.bold))
                }
                .buttonStyle(.bordered)
                .frame(minWidth: 30)

                Text("LAP \(matchLapNumber)")
                    .font(.caption2.weight(.black).monospacedDigit())
                    .frame(minWidth: 50)

                Button { matchLapNumber = min(max(store.timingSnapshot.totalLaps, 78), matchLapNumber + 1) } label: {
                    Image(systemName: "plus").font(.caption2.weight(.bold))
                }
                .buttonStyle(.bordered)
                .frame(minWidth: 30)

                Button {
                    syncFeedbackText = onCalibrateToLap(matchLapNumber)
                } label: {
                    Text("Match Lap")
                        .font(.caption2.weight(.bold))
                }
                .buttonStyle(.borderedProminent)
                .tint(PitWallPalette.replayBlue)
            }

            Spacer()

            HStack(spacing: 4) {
                ForEach([-60.0, -10.0, 10.0, 60.0], id: \.self) { delta in
                    Button {
                        syncCoordinator.adjustActiveVideoOffset(by: delta)
                    } label: {
                        Text(delta > 0 ? "+\(Int(delta))s" : "\(Int(delta))s")
                            .font(.caption2.weight(.bold).monospacedDigit())
                    }
                    .buttonStyle(.bordered)
                }
                if absSec != 0 {
                    Button {
                        syncCoordinator.setVideoToTelemetryOffset(0, for: session.sessionKey)
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.caption2.weight(.bold))
                    }
                    .buttonStyle(.bordered)
                    .help("Reset intro offset to 0:00")
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Season & Filter Bar

    private var seasonFilterBar: some View {
        HStack(spacing: 12) {
            Picker("Season", selection: $selectedYear) {
                ForEach(Self.availableYears, id: \.self) { year in
                    Text("\(year) Season").tag(year)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 320)
            .onChange(of: selectedYear) { _, newYear in
                hasUserChangedYear = true
                Task {
                    isLoadingSeason = true
                    await store.refreshSessions(year: newYear)
                    isLoadingSeason = false
                }
            }

            Spacer()

            HStack(spacing: 6) {
                ForEach(RaceHubSessionFilter.allCases) { filter in
                    Button {
                        withAnimation(.spring(response: 0.22, dampingFraction: 0.85)) {
                            sessionFilter = filter
                        }
                    } label: {
                        Text(filter.rawValue)
                            .font(.caption.weight(.bold))
                            .padding(.horizontal, 12)
                            .frame(minHeight: 36)
                            .background(
                                Capsule()
                                    .fill(sessionFilter == filter ? Color.primary.opacity(0.20) : Color.white.opacity(0.05))
                            )
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                }
            }
        }
    }

    // MARK: - Race Card

    private func raceCard(_ session: SessionSummary) -> some View {
        let isActive = (syncCoordinator.activeSession?.sessionKey ?? store.selectedSession?.sessionKey) == session.sessionKey
        let isLaunching = launchingSessionKey == session.sessionKey
        let hasSavedURL = syncCoordinator.savedVideoURL(for: session.sessionKey) != nil

        return Button {
            guard launchingSessionKey == nil else { return }
            launchingSessionKey = session.sessionKey
            Task {
                showingTimingTower = true
                await onSelectRace(session)
                launchingSessionKey = nil
            }
        } label: {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    if session.isDemo {
                        badgePill("2M DEMO", tint: PitWallPalette.demoIndigo)
                    } else if session.sessionName.localizedCaseInsensitiveContains("Sprint") {
                        badgePill("SPRINT", tint: .orange)
                    } else if session.sessionType.localizedCaseInsensitiveContains("Qualifying") {
                        badgePill("QUALIFYING", tint: .purple)
                    } else {
                        badgePill("RACE", tint: PitWallPalette.liveRed)
                    }

                    if hasSavedURL {
                        badgePill("SAVED LINK", tint: PitWallPalette.drsOpenGreen)
                    }

                    Spacer()

                    Text("\(session.year)")
                        .font(.caption.weight(.bold).monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(session.countryName)
                        .font(.title3.weight(.bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text("\(session.circuitShortName) • \(session.sessionName)")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                HStack {
                    Text(session.dateStart.formatted(date: .abbreviated, time: .omitted))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)

                    Spacer()

                    if isLaunching {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Label(isActive ? "Active" : "Watch Race", systemImage: isActive ? "checkmark.circle.fill" : "play.fill")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(isActive ? PitWallPalette.drsOpenGreen : Color.primary)
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(isActive ? PitWallPalette.drsOpenGreen.opacity(0.12) : PitWallPalette.cardFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(
                        isActive ? PitWallPalette.drsOpenGreen.opacity(0.55) : PitWallPalette.cardStroke,
                        lineWidth: isActive ? 1.2 : 0.8
                    )
            )
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
    }

    private func badgePill(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.system(size: 9.5, weight: .black, design: .rounded))
            .tracking(0.6)
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(0.18), in: Capsule())
            .overlay(Capsule().strokeBorder(tint.opacity(0.42), lineWidth: 0.7))
    }
}
