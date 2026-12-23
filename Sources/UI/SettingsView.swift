import PitWallShared
import SwiftUI

@MainActor
public struct SettingsView<Store: TelemetryStore>: View {
    private let store: Store
    @Bindable private var settings: AppSettingsStore
    private let onClose: (() -> Void)?

    @State private var selectedYear: Int = 2025
    @State private var isConnectingLive = false
    @State private var isRefreshingSessions = false
    @State private var showResetConfirmation = false

    private static var availableYears: [Int] { [2024, 2025, 2026] }
    private static var delayPresets: [TimeInterval] { [-60.0, -45.0, -30.0, 0.0] }

    public init(
        store: Store,
        settings: AppSettingsStore,
        onClose: (() -> Void)? = nil
    ) {
        self.store = store
        self.settings = settings
        self.onClose = onClose
    }

    private var isWebSocketURLInvalid: Bool {
        let trimmed = settings.openF1WebSocketURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && settings.resolvedWebSocketURL == nil
    }

    private var isF1TVURLInvalid: Bool {
        let trimmed = settings.f1TVBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed), let scheme = url.scheme?.lowercased() else {
            return true
        }
        return (scheme != "https" && scheme != "http") || url.host == nil
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section("Units") {
                    Picker("Measurement system", selection: $settings.telemetryUnits) {
                        Text("Metric").tag(TelemetryUnits.metric)
                        Text("Imperial").tag(TelemetryUnits.imperial)
                    }
                    .pickerStyle(.segmented)
                    LabeledContent("Speed", value: settings.telemetryUnits.speedSymbol)
                    LabeledContent("Distance", value: settings.telemetryUnits.distanceSymbol)
                }

                openF1Section
                videoSection
                syncDelaySection
                dataActionsSection
                statusSection
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .navigationTitle("Pit Wall Settings")
            .toolbar {
                if let onClose {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done", action: onClose)
                            .hoverEffect(.highlight)
                    }
                }
            }
        }
        .frame(minWidth: 420, idealWidth: 480, minHeight: 500, idealHeight: 620)
        .glassBackgroundEffect(in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .onAppear {
            if let year = store.selectedSession?.year, Self.availableYears.contains(year) {
                selectedYear = year
            }
        }
        .confirmationDialog("Reset all Pit Wall settings to defaults?", isPresented: $showResetConfirmation, titleVisibility: .visible) {
            Button("Reset Settings", role: .destructive) {
                settings.resetToDefaults()
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    // MARK: - Sections

    private var openF1Section: some View {
        Section {
            SecureField("OpenF1 API Token", text: $settings.openF1APIToken)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            TextField("WebSocket / MQTT URL (Optional)", text: $settings.openF1WebSocketURL)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            if isWebSocketURLInvalid {
                Label("Enter a valid ws://, wss://, mqtt://, or https:// URL.", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(PitWallPalette.drsAvailableAmber)
            }
        } header: {
            Text("Live Telemetry (OpenF1)")
        } footer: {
            Text("Stored locally on device for authenticating live OpenF1 streams.")
        }
    }

    private var videoSection: some View {
        Section {
            TextField("F1 TV Base URL", text: $settings.f1TVBaseURL)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            if isF1TVURLInvalid {
                Label("Invalid URL — companion player will fall back to f1tv.formula1.com.", systemImage: "exclamationmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(PitWallPalette.drsAvailableAmber)
            }

            Button {
                settings.f1TVBaseURL = PitWallConstants.defaultF1TVURL.absoluteString
            } label: {
                Label("Restore Default F1 TV URL", systemImage: "arrow.counterclockwise")
            }
            .hoverEffect(.highlight)
        } header: {
            Text("F1 TV Companion Player")
        }
    }

    private var syncDelaySection: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Preferred Default Live Delay")
                    Spacer()
                    Text(TimingFormatter.formatDelay(settings.preferredDelayOffset))
                        .font(.body.weight(.bold))
                        .monospacedDigit()
                        .foregroundStyle(PitWallPalette.drsOpenGreen)
                }

                Slider(
                    value: $settings.preferredDelayOffset,
                    in: SyncClockState.minDelaySeconds...SyncClockState.maxDelaySeconds,
                    step: SyncClockState.delayStepSeconds
                )
                .accessibilityLabel("Preferred default live delay")

                HStack(spacing: 8) {
                    ForEach(Self.delayPresets, id: \.self) { preset in
                        let isActive = abs(settings.preferredDelayOffset - preset) < 0.05
                        Button {
                            withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) {
                                settings.preferredDelayOffset = preset
                            }
                        } label: {
                            Text(preset == 0 ? "0s" : "\(Int(preset))s")
                                .font(.race(12))
                                .monospacedDigit()
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .background(
                                    Capsule()
                                        .fill(isActive ? PitWallPalette.drsOpenGreen.opacity(0.24) : PitWallPalette.cardFill)
                                )
                                .overlay(
                                    Capsule()
                                        .strokeBorder(isActive ? PitWallPalette.drsOpenGreen.opacity(0.65) : PitWallPalette.cardStroke, lineWidth: 0.9)
                                )
                        }
                        .buttonStyle(.plain)
                        .hoverEffect(.highlight)
                    }
                }
            }
            .padding(.vertical, 4)

            Button {
                store.setDelayOffset(settings.preferredDelayOffset)
            } label: {
                Label("Apply Delay to Active Clock", systemImage: "clock.arrow.circlepath")
            }
            .hoverEffect(.highlight)
        } header: {
            Text("Broadcast Sync Delay")
        } footer: {
            Text("Negative offsets hold telemetry behind live time so 3D cars match F1 TV / broadcast video.")
        }
    }

    private var dataActionsSection: some View {
        Section {
            Picker("Historical Season", selection: $selectedYear) {
                ForEach(Self.availableYears, id: \.self) { year in
                    Text(String(year))
                        .monospacedDigit()
                        .tag(year)
                }
            }

            Button {
                connectLiveFeed()
            } label: {
                HStack {
                    Label("Connect Live Feed", systemImage: "dot.radiowaves.left.and.right")
                    Spacer()
                    if isConnectingLive {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
                .frame(minHeight: 34)
            }
            .disabled(isConnectingLive)
            .hoverEffect(.highlight)

            Button {
                reloadHistoricalSessions()
            } label: {
                HStack {
                    Label("Reload Historical Sessions", systemImage: "arrow.clockwise")
                    Spacer()
                    if isRefreshingSessions {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
                .frame(minHeight: 34)
            }
            .disabled(isRefreshingSessions)
            .hoverEffect(.highlight)

            Button(role: .destructive) {
                showResetConfirmation = true
            } label: {
                Label("Reset Settings to Defaults", systemImage: "trash")
            }
            .hoverEffect(.highlight)
        } header: {
            Text("Data Source & Sessions")
        }
    }

    @ViewBuilder
    private var statusSection: some View {
        if store.statusMessage != nil || store.errorMessage != nil {
            Section("Status") {
                if let status = store.statusMessage, !status.isEmpty {
                    Label(status, systemImage: "info.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let error = store.errorMessage, !error.isEmpty {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(PitWallPalette.liveRed)
                }
            }
        }
    }

    // MARK: - Actions

    private func connectLiveFeed() {
        isConnectingLive = true
        store.setDelayOffset(settings.preferredDelayOffset)
        Task {
            await store.startLiveMode(apiToken: settings.sanitizedAPIToken)
            isConnectingLive = false
        }
    }

    private func reloadHistoricalSessions() {
        isRefreshingSessions = true
        Task {
            await store.refreshSessions(year: selectedYear)
            isRefreshingSessions = false
        }
    }
}
