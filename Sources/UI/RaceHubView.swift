import PitWallDataEngine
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
/// Opens alone on launch so the user can pick a race, choose which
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
    private let onConnectLive: () async throws -> Void
    @State private var checkingLive = false
    @State private var liveNotice: String?
    private let onSignInF1TV: (() -> Void)?

    @State private var selectedYear: Int = 2026
    @State private var hasUserChangedYear: Bool = false
    @State private var sessionFilter: RaceHubSessionFilter = .races
    @State private var searchText: String = ""
    @State private var isLoadingSeason: Bool = false
    @State private var launchingSessionKey: Int?
    @State private var showingTimingTower = false
    @State private var syncFeedbackText: String?

    private static var availableYears: [Int] { [2025, 2026, 2027] }

    public init(
        store: Store,
        syncCoordinator: PlaybackSyncCoordinator,
        onConnectLive: @escaping () async throws -> Void,
        onSelectRace: @escaping (SessionSummary) async -> Void,
        onOpenWorldFeed: @escaping () -> Void,
        onOpenTrackVolume: @escaping () -> Void,
        @ViewBuilder timingContent: @escaping () -> TimingContent,
        onOpenInspector: @escaping () -> Void,
        onOpenOnboard: @escaping (DriverInfo) -> Void,
        onOpenSettings: @escaping () -> Void,
        isF1TVAuthenticated: Bool = false,
        onSignInF1TV: (() -> Void)? = nil
    ) {
        self.store = store
        self.syncCoordinator = syncCoordinator
        self.onConnectLive = onConnectLive
        self.onSelectRace = onSelectRace
        self.onOpenWorldFeed = onOpenWorldFeed
        self.onOpenTrackVolume = onOpenTrackVolume
        self.timingContent = timingContent
        self.onOpenInspector = onOpenInspector
        self.onOpenOnboard = onOpenOnboard
        self.onOpenSettings = onOpenSettings
        self.isF1TVAuthenticated = isF1TVAuthenticated
        self.onSignInF1TV = onSignInF1TV
    }

    private var filteredSessions: [SessionSummary] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return store.availableSessions.filter { session in
            guard !session.isDemo, session.year == selectedYear else { return false }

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

                    if let active = syncCoordinator.activeSession ?? store.selectedSession, !active.isDemo {
                        activeRaceControlCard(active)
                    }

                    seasonFilterBar

                    if filteredSessions.isEmpty && (isLoadingSeason || store.isLoading) {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Loading \(String(selectedYear)) F1 race calendar…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 48)
                    } else if store.errorMessage == nil && !store.availableSessions.contains(where: { !$0.isDemo && $0.year == selectedYear }) {
                        ContentUnavailableView(
                            "No \(String(selectedYear)) Replays Yet",
                            systemImage: "calendar",
                            description: Text("Sessions appear here after their scheduled end time.")
                        )
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 32)
                    } else if filteredSessions.isEmpty {
                        ContentUnavailableView(
                            "No Matching Sessions",
                            systemImage: "flag.checkered",
                            description: Text("Try another season year, filter pill, or search term.")
                        )
                        .frame(maxWidth: .infinity, alignment: .center)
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
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        if !isF1TVAuthenticated {
                            onSignInF1TV?()
                            return
                        }
                        checkingLive = true
                        Task {
                            defer { checkingLive = false }
                            do {
                                try await onConnectLive()
                                showingTimingTower = true
                            } catch {
                                liveNotice = (error as? F1TimingConnection.Failure)?.localizedDescription
                                    ?? "Couldn’t connect to F1 timing. Check your network and try again."
                            }
                        }
                    } label: {
                        if checkingLive {
                            ProgressView().controlSize(.small)
                        } else {
                            Label("Live Timing", systemImage: "dot.radiowaves.left.and.right")
                                .labelStyle(.titleAndIcon)
                        }
                    }
                    .disabled(checkingLive || launchingSessionKey != nil)
                    .help("Check F1 TV for a live session")
                }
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
        .alert("F1 Live Timing", isPresented: Binding(
            get: { liveNotice != nil }, set: { if !$0 { liveNotice = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(liveNotice ?? "")
        }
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
                    Label("Auto-Sync to Main Feed", systemImage: "link")
                        .font(.caption.weight(.semibold))
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .fixedSize()
            }

            HStack(spacing: 10) {
                companionToggleChip(
                    title: "Main Feed",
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
                    quickOpenButton("Main Feed", symbol: "tv", action: onOpenWorldFeed)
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
                    .font(.race(12))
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
        let hasSavedLink = syncCoordinator.savedVideoURL(for: session) != nil

        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(store.syncClock.playbackMode.isLive ? "F1 LIVE TIMING" : "ACTIVE RACE")
                            .font(.race(10))
                            .tracking(0.8)
                            .foregroundStyle(PitWallPalette.drsOpenGreen)
                        if hasSavedLink {
                            badgePill("F1 TV LINK SAVED", tint: PitWallPalette.drsOpenGreen)
                        }
                    }

                    Text(session.displayTitle)
                        .font(.race(20, .display, relativeTo: .title3))

                    HStack(spacing: 12) {
                        Label(
                            store.isLoading ? "Loading F1 telemetry…" : "\(store.drivers.count) drivers loaded",
                            systemImage: store.isLoading ? "arrow.triangle.2.circlepath" : "checkmark.circle.fill"
                        )
                        .font(.caption.weight(.medium))
                        .foregroundStyle(store.isLoading ? .orange : .secondary)

                        Label(
                            isMasterActive
                                ? "Main Feed \(masterTime) • \(syncCoordinator.masterIsPlaying ? "PLAYING" : "PAUSED")"
                                : "Main Feed clock idle (start video to sync)",
                            systemImage: "clock.fill"
                        )
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(isMasterActive ? Color.primary : .secondary)
                    }
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 6) {
                    if store.syncClock.playbackMode.isLive {
                        Button("Return to Timing") { showingTimingTower = true }
                    }
                    Button {
                        if let cmd = syncCoordinator.triggerManualSyncAll() {
                            let totalSec = max(0, Int(cmd.targetElapsedSeconds.rounded(.down)))
                            let formatted = String(format: "%d:%02d:%02d", totalSec / 3600, (totalSec % 3600) / 60, totalSec % 60)
                            syncFeedbackText = "Synced All @ \(formatted)"
                        } else {
                            syncFeedbackText = "Start Main Feed video first"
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

            if !store.drivers.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("DRIVER ONBOARDS (SYNCED TO ACTIVE RACE)")
                        .font(.race(9.5))
                        .tracking(0.8)
                        .foregroundStyle(.secondary)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(store.drivers) { driver in
                                let isOpen = syncCoordinator.isOnboardOpen(for: driver.acronym)
                                let teamColor = Color(pitWallRGB: driver.teamColorRGB)
                                Button {
                                    onOpenOnboard(driver)
                                } label: {
                                    HStack(spacing: 6) {
                                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                                            .fill(teamColor)
                                            .frame(width: 4, height: 18)
                                        Text("\(driver.driverNumber)")
                                            .font(.caption2.weight(.bold).monospacedDigit())
                                            .foregroundStyle(.secondary)
                                        Text(driver.acronym)
                                            .font(.caption.weight(.black))
                                        Image(systemName: "video.fill")
                                            .font(.system(size: 10))
                                            .foregroundStyle(isOpen ? teamColor : .secondary)
                                    }
                                    .padding(.horizontal, 10)
                                    .frame(minHeight: 38)
                                    .background(isOpen ? teamColor.opacity(0.20) : PitWallPalette.cardFillStrong, in: Capsule())
                                    .overlay(
                                        Capsule()
                                            .strokeBorder(isOpen ? teamColor.opacity(0.75) : PitWallPalette.cardStroke, lineWidth: isOpen ? 1.1 : 0.7)
                                    )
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

    // MARK: - Season & Filter Bar

    private var seasonFilterBar: some View {
        HStack(spacing: 12) {
            Picker("Season", selection: $selectedYear) {
                ForEach(Self.availableYears, id: \.self) { year in
                    Text(String(year)).tag(year)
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
        let hasSavedURL = syncCoordinator.savedVideoURL(for: session) != nil
        let cornerRadius: CGFloat = 18
        let cardShape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        return Button {
            guard !checkingLive, launchingSessionKey == nil else { return }
            launchingSessionKey = session.sessionKey
            Task {
                showingTimingTower = true
                await onSelectRace(session)
                launchingSessionKey = nil
            }
        } label: {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    if session.sessionName.localizedCaseInsensitiveContains("Sprint") {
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

                    Text(String(session.year))
                        .font(.caption.weight(.bold).monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(session.countryName)
                        .font(.race(20, .display, relativeTo: .title3))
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
                cardShape
                    .fill(isActive ? PitWallPalette.drsOpenGreen.opacity(0.12) : PitWallPalette.cardFill)
            )
            .overlay(
                cardShape
                    .strokeBorder(
                        isActive ? PitWallPalette.drsOpenGreen.opacity(0.55) : PitWallPalette.cardStroke,
                        lineWidth: isActive ? 1.2 : 0.8
                    )
            )
            .contentShape(.interaction, cardShape)
        }
        .buttonStyle(.plain)
        .buttonBorderShape(.roundedRectangle(radius: cornerRadius))
        .contentShape(.hoverEffect, cardShape)
        .hoverEffect(.highlight)
    }

    private func badgePill(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.race(9.5))
            .tracking(0.6)
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(0.18), in: Capsule())
            .overlay(Capsule().strokeBorder(tint.opacity(0.42), lineWidth: 0.7))
    }
}
