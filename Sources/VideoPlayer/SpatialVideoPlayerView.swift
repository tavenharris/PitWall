import AVKit
import Foundation
import os
import PitWallDataEngine
import PitWallShared
import SwiftUI

private let videoSyncLogger = Logger(subsystem: "com.pitwallspatial.app", category: "VideoSync")

/// Glassmorphic visionOS video window hosting either an F1 TV `WKWebView` or native `AVPlayer` backend
/// alongside telemetry sync controls and multi-window onboard spawning.
public struct SpatialVideoPlayerView: View {
    public let config: VideoFeedConfig
    public let drivers: [DriverInfo]
    public let syncCoordinator: PlaybackSyncCoordinator?
    public let isMasterFeed: Bool
    public let catalogClient: F1TVCatalogClient
    public let onSyncTimestamp: ((Date) -> Void)?
    public let onSyncVideoOffset: ((Date?, TimeInterval) -> String?)?
    public let onSpawnFeed: ((VideoFeedConfig) -> Void)?

    @Environment(\.openWindow) private var openWindow

    @State private var webBackend: WebViewVideoBackend
    @State private var avBackend: AVPlayerFallbackBackend
    @State private var backendMode: VideoBackendMode
    @State private var activeURL: URL
    @State private var resolvedSourcePageURL: URL?
    @State private var isResolvingNativeStream: Bool = false
    @State private var needsF1TVSignIn: Bool = false
    @State private var forceWebViewFallback: Bool = false
    @State private var didAutoFallbackForError: Bool = false
    @State private var showLoginSheet: Bool = false
    @State private var showTestPatternPlaceholder: Bool
    @State private var placeholderElapsed: TimeInterval = 0
    @State private var placeholderIsPlaying: Bool = true
    @State private var placeholderIsMuted: Bool
    @State private var sessionAnchorDate: Date = Date()

    @State private var isHovering: Bool = false
    @State private var isEditingURL: Bool = false
    @State private var draftURLString: String = ""
    @State private var urlValidationError: String?
    @State private var showOnboardPicker: Bool = false
    @State private var syncToastMessage: String?
    @State private var toastTask: Task<Void, Never>?
    @State private var lastAppliedSyncGeneration: Int = 0
    @State private var hasPerformedInitialFollowerSnap: Bool = false
    @State private var onboardSwitchTask: Task<Void, Never>?
    @State private var hasAttemptedOnboardSwitch: Bool = false
    @State private var lastAutoDriftSeekAt: Date = .distantPast

    public init(
        config: VideoFeedConfig,
        drivers: [DriverInfo] = [],
        syncCoordinator: PlaybackSyncCoordinator? = nil,
        isMasterFeed: Bool = false,
        catalogClient: F1TVCatalogClient = F1TVCatalogClient(),
        onSyncTimestamp: ((Date) -> Void)? = nil,
        onSyncVideoOffset: ((Date?, TimeInterval) -> String?)? = nil,
        onSpawnFeed: ((VideoFeedConfig) -> Void)? = nil
    ) {
        self.config = config
        self.drivers = drivers
        self.syncCoordinator = syncCoordinator
        self.isMasterFeed = isMasterFeed
        self.catalogClient = catalogClient
        self.onSyncTimestamp = onSyncTimestamp
        self.onSyncVideoOffset = onSyncVideoOffset
        self.onSpawnFeed = onSpawnFeed

        let recommendedMode = VideoStreamURLClassifier.recommendedBackend(for: config)
        let shouldStartPlaceholder = config.isLocalFallback && config.url.isFileURL && !FileManager.default.fileExists(atPath: config.url.path)

        _webBackend = State(initialValue: WebViewVideoBackend(initialMuted: config.isMuted))
        _avBackend = State(initialValue: AVPlayerFallbackBackend(initialMuted: config.isMuted))
        _backendMode = State(initialValue: recommendedMode)
        _activeURL = State(initialValue: config.url)
        _resolvedSourcePageURL = State(initialValue: PlaybackSyncCoordinator.isDirectF1TVDetailURL(config.url) ? config.url : nil)
        _showTestPatternPlaceholder = State(initialValue: shouldStartPlaceholder)
        _placeholderIsMuted = State(initialValue: config.isMuted)
    }

    private var accentColor: Color {
        VideoPlayerTheme.accentColor(for: config.feedType, drivers: drivers)
    }

    private var currentPlaybackTime: TimeInterval {
        if showTestPatternPlaceholder { return placeholderElapsed }
        switch backendMode {
        case .webView: return webBackend.currentPlaybackTime
        case .avPlayer: return avBackend.currentPlaybackTime
        }
    }

    private var currentWallClockTimestamp: Date? {
        if showTestPatternPlaceholder { return nil }
        switch backendMode {
        case .webView: return webBackend.currentWallClockTimestamp
        case .avPlayer: return avBackend.currentWallClockTimestamp
        }
    }

    private var isPlaying: Bool {
        if showTestPatternPlaceholder { return placeholderIsPlaying }
        switch backendMode {
        case .webView: return webBackend.isPlaying
        case .avPlayer: return avBackend.isPlaying
        }
    }

    private var isMuted: Bool {
        if showTestPatternPlaceholder { return placeholderIsMuted }
        switch backendMode {
        case .webView: return webBackend.isMuted
        case .avPlayer: return avBackend.isMuted
        }
    }

    private var isLoading: Bool {
        if showTestPatternPlaceholder { return false }
        switch backendMode {
        case .webView: return webBackend.isLoading
        case .avPlayer: return avBackend.isLoading
        }
    }

    private var activeErrorDescription: String? {
        if showTestPatternPlaceholder { return nil }
        switch backendMode {
        case .webView: return webBackend.errorDescription
        case .avPlayer: return avBackend.errorDescription
        }
    }

    public var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(Color(red: 0.04, green: 0.05, blue: 0.07))

            playerContent
                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))

            if let errorDescription = activeErrorDescription {
                errorOverlay(message: errorDescription)
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
            } else if isLoading {
                loadingPill
                    .transition(.opacity)
            }

            // Top-leading floating feed pill
            VStack {
                HStack {
                    feedBadgePill
                        .opacity(isHovering || isLoading || showTestPatternPlaceholder || activeErrorDescription != nil ? 1.0 : 0.72)
                    Spacer()
                }
                Spacer()
            }
            .padding(16)
            .allowsHitTesting(false)

            // Sync confirmation toast
            if let syncToastMessage {
                VStack {
                    Spacer()
                    syncToastView(message: syncToastMessage)
                        .padding(.bottom, 22)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                .allowsHitTesting(false)
            }
        }
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.2)) {
                isHovering = hovering
            }
        }
        .ornament(attachmentAnchor: .scene(.bottom), contentAlignment: .top) {
            bottomControlOrnament
                .padding(.top, 12)
        }
        .sheet(isPresented: $isEditingURL) {
            customURLSheet
        }
        .sheet(isPresented: $showLoginSheet) {
            F1TVLoginSheetView {
                forceWebViewFallback = false
                needsF1TVSignIn = false
                didAutoFallbackForError = false
                if let pageURL = resolvedSourcePageURL ?? (PlaybackSyncCoordinator.isDirectF1TVDetailURL(activeURL) ? activeURL : nil) {
                    Task { await attemptNativeF1TVStream(from: pageURL) }
                }
            }
        }
        .task(id: showTestPatternPlaceholder && placeholderIsPlaying) {
            guard showTestPatternPlaceholder && placeholderIsPlaying else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                placeholderElapsed += 0.25
            }
        }
        .onAppear {
            if !showTestPatternPlaceholder {
                if PlaybackSyncCoordinator.isDirectF1TVDetailURL(activeURL) && !forceWebViewFallback {
                    Task { await attemptNativeF1TVStream(from: activeURL) }
                } else if backendMode == .avPlayer && avBackend.currentURL == nil && VideoStreamURLClassifier.isDirectMediaURL(activeURL) {
                    sessionAnchorDate = Date()
                    avBackend.load(url: activeURL)
                }
            }
        }
        .onChange(of: avBackend.isPlaying) { _, nowPlaying in
            if backendMode == .avPlayer {
                if nowPlaying && !isMasterFeed && !hasPerformedInitialFollowerSnap {
                    snapFollowerToMasterIfNeeded()
                }
                handleBackendStateTick()
            }
        }
        .onChange(of: avBackend.errorDescription) { _, err in
            guard let err, backendMode == .avPlayer, !didAutoFallbackForError, let pageURL = resolvedSourcePageURL else { return }
            didAutoFallbackForError = true
            videoSyncLogger.warning("Native AVPlayer failed (\(err, privacy: .public)); falling back to WebView for \(pageURL.absoluteString, privacy: .public)")
            forceWebViewFallback = true
            backendMode = .webView
            activeURL = pageURL
            webBackend.isMuted = isMuted
            webBackend.load(url: pageURL)
            showSyncToast("Using WebView fallback (DRM / codec)")
        }
        .onChange(of: webBackend.stateUpdateTick) { _, _ in
            handleBackendStateTick()
        }
        .onChange(of: avBackend.currentPlaybackTime) { _, _ in
            if backendMode == .avPlayer {
                handleBackendStateTick()
            }
        }
        .onChange(of: syncCoordinator?.activeRaceLoadGeneration ?? 0) { _, _ in
            guard isMasterFeed, let coordinator = syncCoordinator else { return }
            let targetURL = coordinator.activeRaceVideoURL
            if targetURL != (resolvedSourcePageURL ?? activeURL) {
                videoSyncLogger.notice("Master World Feed switching to newly selected race URL: \(targetURL.absoluteString, privacy: .public)")
                forceWebViewFallback = false
                didAutoFallbackForError = false
                needsF1TVSignIn = false
                loadURL(targetURL)
            }
        }
        .onChange(of: syncCoordinator?.latestCommand?.generation ?? 0) { _, newGeneration in
            guard !isMasterFeed, let command = syncCoordinator?.latestCommand, newGeneration != lastAppliedSyncGeneration else {
                return
            }
            applyFollowerCommand(command)
        }
        .onChange(of: webBackend.hasActiveVideoElement) { _, hasVideo in
            if hasVideo && !isMasterFeed && !hasPerformedInitialFollowerSnap {
                snapFollowerToMasterIfNeeded()
            }
            if hasVideo && !isMasterFeed && !hasAttemptedOnboardSwitch {
                attemptDriverOnboardAutoSwitch()
            }
        }
        .onDisappear {
            onboardSwitchTask?.cancel()
            toastTask?.cancel()
            webBackend.pause()
            avBackend.pause()
        }
        .animation(.easeInOut(duration: 0.22), value: activeErrorDescription != nil)
        .animation(.easeInOut(duration: 0.2), value: syncToastMessage)
        .animation(.easeInOut(duration: 0.2), value: isLoading)
    }

    // MARK: - Player Content

    @ViewBuilder
    private var playerContent: some View {
        if showTestPatternPlaceholder {
            TestPatternPlaceholderView(
                feedBadge: config.feedType.badgeText,
                title: config.title,
                accentColor: accentColor,
                elapsedSeconds: placeholderElapsed,
                isPlaying: placeholderIsPlaying,
                onLoadSampleHLS: { loadURL(VideoStreamURLClassifier.sampleHLSStreamURL, forceMode: .avPlayer) },
                onEditURL: openURLEditor
            )
        } else if isResolvingNativeStream {
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.large)
                Text("Loading direct native AVPlayer stream…")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(config.title)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if needsF1TVSignIn && !forceWebViewFallback {
            f1TVSignInPrompt
        } else {
            switch backendMode {
            case .webView:
                F1WebViewWrapper(
                    url: activeURL,
                    backend: webBackend,
                    onOpenPopup: { popupURL in
                        let popupConfig = VideoFeedConfig(
                            title: "F1 TV — Feed",
                            feedType: .customURL(popupURL),
                            url: popupURL,
                            isLocalFallback: false,
                            isMuted: true
                        )
                        spawnFeed(popupConfig)
                    }
                )
            case .avPlayer:
                if VideoStreamURLClassifier.isDirectMediaURL(activeURL) && avBackend.errorDescription == nil {
                    AVPlayerContainerView(
                        player: avBackend.player,
                        showsPlaybackControls: false
                    )
                } else if avBackend.errorDescription == nil {
                    avDirectStreamPrompt
                } else {
                    Color.clear
                }
            }
        }
    }

    private var f1TVSignInPrompt: some View {
        VStack(spacing: 16) {
            Image(systemName: "play.tv.fill")
                .font(.system(size: 38, weight: .semibold))
                .foregroundStyle(accentColor)

            VStack(spacing: 6) {
                Text("Sign in for Native AVPlayer")
                    .font(.headline)
                Text("Sign into F1 TV once via the login sheet so PitWall can stream World Feed and every driver onboard directly in Apple's native AVPlayer — no heavy web pages in the background.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 440)
            }

            HStack(spacing: 12) {
                Button {
                    showLoginSheet = true
                } label: {
                    Label("Sign in to F1 TV", systemImage: "person.badge.key.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(accentColor)

                Button {
                    forceWebViewFallback = true
                    needsF1TVSignIn = false
                    backendMode = .webView
                    if let pageURL = resolvedSourcePageURL {
                        activeURL = pageURL
                    }
                    webBackend.isMuted = isMuted
                    webBackend.load(url: activeURL)
                } label: {
                    Label("Use WebView", systemImage: "globe")
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Floating Chrome

    private var feedBadgePill: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(activeErrorDescription != nil ? Color.orange : accentColor)
                .frame(width: 8, height: 8)

            Text(config.feedType.badgeText)
                .font(.caption.weight(.bold))
                .tracking(0.8)

            if showTestPatternPlaceholder {
                Text("TEST")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            } else {
                Text(backendMode.shortLabel.uppercased())
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }

            Text(VideoPlayerTheme.formatClock(currentPlaybackTime))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)

            if syncCoordinator != nil {
                Text(isMasterFeed ? "MASTER" : "SYNCED")
                    .font(.system(size: 9, weight: .black, design: .rounded))
                    .tracking(0.6)
                    .foregroundStyle(isMasterFeed ? Color.green : Color.cyan)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background((isMasterFeed ? Color.green : Color.cyan).opacity(0.18), in: Capsule())
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .glassBackgroundEffect(in: Capsule())
    }

    private var loadingPill: some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
            Text("Connecting to \(backendMode.displayName)…")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .glassBackgroundEffect(in: Capsule())
    }

    private var avDirectStreamPrompt: some View {
        VStack(spacing: 16) {
            Image(systemName: "play.rectangle.on.rectangle")
                .font(.system(size: 36, weight: .semibold))
                .foregroundStyle(accentColor)

            VStack(spacing: 6) {
                Text("AVPlayer Needs a Direct Video Stream")
                    .font(.headline)
                Text("The current URL is a web page (`\(activeURL.host ?? activeURL.absoluteString)`). Switch back to WebView to browse F1 TV, or load a direct `.m3u8` / `.mp4` stream URL for native playback.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }

            VStack(spacing: 10) {
                Button {
                    switchBackend(to: .webView)
                } label: {
                    Label("Switch Back to WebView", systemImage: "globe")
                        .frame(maxWidth: 280)
                }
                .buttonStyle(.borderedProminent)
                .tint(accentColor)

                HStack(spacing: 10) {
                    Button {
                        loadURL(VideoStreamURLClassifier.sampleHLSStreamURL, forceMode: .avPlayer)
                    } label: {
                        Label("Sample HLS", systemImage: "play.circle")
                    }
                    .buttonStyle(.bordered)

                    Button {
                        openURLEditor()
                    } label: {
                        Label("Enter Stream URL", systemImage: "link")
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func errorOverlay(message: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 34, weight: .semibold))
                .foregroundStyle(.orange)

            VStack(spacing: 6) {
                Text("Stream Unavailable")
                    .font(.headline)
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                Text(activeURL.absoluteString)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            VStack(spacing: 10) {
                Button {
                    switchToPlaceholder()
                } label: {
                    Label("Switch to Test Stream Placeholder", systemImage: "tv.and.mediabox")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(accentColor)

                HStack(spacing: 10) {
                    Button {
                        reloadActiveFeed()
                    } label: {
                        Label("Retry", systemImage: "arrow.clockwise")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)

                    Button {
                        openURLEditor()
                    } label: {
                        Label("Edit URL", systemImage: "link")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .frame(maxWidth: 320)
        }
        .padding(28)
        .frame(maxWidth: 440)
        .glassBackgroundEffect(in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .padding(24)
    }

    private func syncToastView(message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
            Text(message)
                .font(.caption.weight(.semibold))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .glassBackgroundEffect(in: Capsule())
    }

    // MARK: - Bottom Ornament Controls

    private var bottomControlOrnament: some View {
        HStack(spacing: 10) {
            Button {
                togglePlayPause()
            } label: {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .frame(width: 22, height: 22)
            }
            .help(isPlaying ? "Pause" : "Play")

            Button {
                toggleMute()
            } label: {
                Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .frame(width: 22, height: 22)
            }
            .help(isMuted ? "Unmute" : "Mute")

            Button {
                reloadActiveFeed()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .frame(width: 22, height: 22)
            }
            .help("Reload Stream")

            Divider()
                .frame(height: 22)

            if VideoStreamURLClassifier.isDirectMediaURL(activeURL) || backendMode == .avPlayer {
                Picker("Backend", selection: Binding(
                    get: { backendMode },
                    set: { switchBackend(to: $0) }
                )) {
                    ForEach(VideoBackendMode.allCases) { mode in
                        Text(mode.shortLabel).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 112)
                .help("Switch between WebView and AVPlayer backends")
            }

            Button {
                openURLEditor()
            } label: {
                Image(systemName: "link.badge.plus")
                    .frame(width: 22, height: 22)
            }
            .help("Custom Stream URL")

            if !drivers.isEmpty {
                Button {
                    showOnboardPicker.toggle()
                } label: {
                    Image(systemName: "plus.rectangle.on.rectangle")
                        .frame(width: 22, height: 22)
                }
                .help("Spawn Driver Onboard Window")
                .popover(isPresented: $showOnboardPicker) {
                    onboardPickerPopover
                }
            }

            Divider()
                .frame(height: 22)

            Button {
                triggerTelemetrySync()
            } label: {
                Label("Sync Telemetry", systemImage: "arrow.triangle.2.circlepath")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 6)
            }
            .buttonStyle(.borderedProminent)
            .tint(accentColor)
            .help("Align the 3D track telemetry clock to this video feed")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .glassBackgroundEffect(in: Capsule())
    }

    private var onboardPickerPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Spawn Driver Onboard")
                .font(.headline)
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(drivers) { driver in
                        Button {
                            showOnboardPicker = false
                            let onboardConfig = VideoFeedConfig.driverOnboard(
                                driver: driver,
                                url: PitWallConstants.defaultF1TVURL
                            )
                            spawnFeed(onboardConfig)
                        } label: {
                            HStack(spacing: 10) {
                                Text("\(driver.driverNumber)")
                                    .font(.caption.weight(.bold).monospacedDigit())
                                    .foregroundStyle(.white)
                                    .frame(width: 28, height: 22)
                                    .background(
                                        VideoPlayerTheme.color(from: driver.teamColorRGB),
                                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    )
                                Text(driver.acronym)
                                    .font(.subheadline.weight(.bold))
                                Text(driver.fullName)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Spacer()
                                Image(systemName: "arrow.up.forward.app")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: 280)
        }
        .padding(16)
        .frame(width: 280)
    }

    private var customURLSheet: some View {
        NavigationStack {
            Form {
                Section("Stream URL") {
                    TextField("https://... (HLS .m3u8, MP4, or F1 TV link)", text: $draftURLString)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)

                    if let urlValidationError {
                        Text(urlValidationError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                Section("Quick Presets") {
                    Button {
                        draftURLString = PitWallConstants.defaultF1TVURL.absoluteString
                        urlValidationError = nil
                    } label: {
                        Label("F1 TV Home (WebView)", systemImage: "globe")
                    }

                    Button {
                        draftURLString = VideoStreamURLClassifier.sampleHLSStreamURL.absoluteString
                        urlValidationError = nil
                    } label: {
                        Label("Sample HLS Test Stream (AVPlayer)", systemImage: "play.rectangle")
                    }

                    Button {
                        isEditingURL = false
                        switchToPlaceholder()
                    } label: {
                        Label("Offline Test Pattern Placeholder", systemImage: "tv.and.mediabox")
                    }
                }
            }
            .navigationTitle("Stream Source")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        isEditingURL = false
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Load") {
                        commitCustomURL()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .frame(minWidth: 420, minHeight: 320)
    }

    // MARK: - Actions

    private func togglePlayPause() {
        if showTestPatternPlaceholder {
            placeholderIsPlaying.toggle()
            return
        }
        if isPlaying {
            activeBackendAction { $0.pause() }
        } else {
            activeBackendAction { $0.play() }
        }
    }

    private func toggleMute() {
        if showTestPatternPlaceholder {
            placeholderIsMuted.toggle()
            return
        }
        switch backendMode {
        case .webView:
            webBackend.isMuted.toggle()
        case .avPlayer:
            avBackend.isMuted.toggle()
        }
    }

    private func reloadActiveFeed() {
        if showTestPatternPlaceholder {
            placeholderElapsed = 0
            placeholderIsPlaying = true
            sessionAnchorDate = Date()
            return
        }
        activeBackendAction { $0.reload() }
    }

    private func switchBackend(to newMode: VideoBackendMode) {
        let wasPlaceholder = showTestPatternPlaceholder
        showTestPatternPlaceholder = false
        guard wasPlaceholder || newMode != backendMode else { return }

        if wasPlaceholder && activeURL.isFileURL && !FileManager.default.fileExists(atPath: activeURL.path) {
            activeURL = (newMode == .webView)
                ? PitWallConstants.defaultF1TVURL
                : VideoStreamURLClassifier.sampleHLSStreamURL
        }

        let currentMuted = isMuted
        // Pause the previous backend so audio never overlaps across modes.
        webBackend.pause()
        avBackend.pause()

        backendMode = newMode
        switch newMode {
        case .webView:
            webBackend.isMuted = currentMuted
            webBackend.load(url: activeURL)
        case .avPlayer:
            avBackend.isMuted = currentMuted
            if VideoStreamURLClassifier.isDirectMediaURL(activeURL) {
                avBackend.load(url: activeURL)
            }
        }
    }

    private func switchToPlaceholder() {
        let currentMuted = isMuted
        webBackend.pause()
        avBackend.pause()
        placeholderIsMuted = currentMuted
        placeholderElapsed = 0
        placeholderIsPlaying = true
        sessionAnchorDate = Date()
        showTestPatternPlaceholder = true
    }

    private func loadURL(_ url: URL, forceMode: VideoBackendMode? = nil) {
        webBackend.pause()
        avBackend.pause()
        showTestPatternPlaceholder = false
        sessionAnchorDate = Date()

        // Prefer native AVPlayer automatically for F1 TV detail race URLs when signed in.
        if forceMode == nil && !forceWebViewFallback && PlaybackSyncCoordinator.isDirectF1TVDetailURL(url) {
            resolvedSourcePageURL = url
            activeURL = url
            hasPerformedInitialFollowerSnap = false
            Task { await attemptNativeF1TVStream(from: url) }
            return
        }

        let targetMode = forceMode ?? (VideoStreamURLClassifier.isDirectMediaURL(url) ? .avPlayer : .webView)
        let currentMuted = isMuted
        resolvedSourcePageURL = PlaybackSyncCoordinator.isDirectF1TVDetailURL(url) ? url : nil
        needsF1TVSignIn = false
        isResolvingNativeStream = false
        activeURL = url
        backendMode = targetMode

        switch targetMode {
        case .webView:
            webBackend.isMuted = currentMuted
            webBackend.load(url: url)
        case .avPlayer:
            avBackend.isMuted = currentMuted
            avBackend.load(url: url)
        }
    }

    @MainActor
    private func attemptNativeF1TVStream(from detailURL: URL) async {
        guard let contentId = F1TVCatalogClient.extractContentID(from: detailURL) else {
            forceWebViewFallback = true
            backendMode = .webView
            webBackend.isMuted = isMuted
            webBackend.load(url: detailURL)
            return
        }

        resolvedSourcePageURL = detailURL
        isResolvingNativeStream = true
        needsF1TVSignIn = false
        webBackend.pause()
        avBackend.pause()

        let auth = F1TVSessionAuth.shared
        let hasSession = await auth.refreshFromWebCookies()
        guard hasSession, let token = auth.subscriptionToken else {
            isResolvingNativeStream = false
            needsF1TVSignIn = true
            videoSyncLogger.notice("No F1 TV login-session cookie found; showing sign-in prompt for native AVPlayer.")
            return
        }

        let channelMeta = await catalogClient.fetchChannels(contentId: contentId)
        let selectedChannel = F1TVCatalogClient.selectChannel(
            for: config.feedType,
            in: channelMeta.streams,
            contentId: contentId
        )

        do {
            let playable = try await catalogClient.resolvePlayableStream(
                playbackPath: selectedChannel.playbackPath,
                ascendonToken: token
            )
            videoSyncLogger.notice(
                "Resolved native HLS stream for \(self.config.feedType.badgeText, privacy: .public) (ch=\(selectedChannel.channelId), type=\(playable.streamType, privacy: .public), host=\(playable.streamURL.host ?? "nil", privacy: .public), ext=\(playable.streamURL.pathExtension, privacy: .public), drm=\(playable.drmType ?? "none", privacy: .public))"
            )
            let cookies = await SharedWebDataStoreProvider.shared.dataStore.httpCookieStore.allCookies()
                .filter { $0.domain.lowercased().contains("formula1.com") }
            let headers: [String: String] = [
                "User-Agent": SharedWebDataStoreProvider.desktopSafariUserAgent,
                "Referer": "https://f1tv.formula1.com/",
                "Origin": "https://f1tv.formula1.com",
                "ascendontoken": token
            ]
            isResolvingNativeStream = false
            activeURL = playable.streamURL
            backendMode = .avPlayer
            avBackend.isMuted = isMuted
            avBackend.load(
                url: playable.streamURL,
                httpHeaders: headers,
                cookies: cookies,
                fairPlayLAURL: playable.laURL,
                drmToken: playable.drmToken,
                certificateURL: playable.certificateURL
            )
            showSyncToast("Native AV • \(selectedChannel.title)")
        } catch F1TVCatalogClient.PlaybackError.unauthorized {
            isResolvingNativeStream = false
            auth.markUnauthorized()
            needsF1TVSignIn = true
            videoSyncLogger.warning("F1 TV ascendontoken unauthorized/expired; prompting re-login.")
        } catch {
            isResolvingNativeStream = false
            forceWebViewFallback = true
            backendMode = .webView
            activeURL = detailURL
            webBackend.isMuted = isMuted
            webBackend.load(url: detailURL)
            videoSyncLogger.warning("Direct HLS resolution failed (\(error.localizedDescription, privacy: .public)); falling back to WebView.")
            showSyncToast("Using WebView fallback")
        }
    }

    private func openURLEditor() {
        draftURLString = activeURL.absoluteString
        urlValidationError = nil
        isEditingURL = true
    }

    private func commitCustomURL() {
        guard let parsed = VideoStreamURLClassifier.normalizedURL(from: draftURLString) else {
            urlValidationError = "Enter a valid http(s):// stream URL or file:// media path."
            return
        }
        isEditingURL = false
        loadURL(parsed)
    }

    private func activeBackendAction(_ action: (any VideoPlayerBackend) -> Void) {
        switch backendMode {
        case .webView:
            action(webBackend)
        case .avPlayer:
            action(avBackend)
        }
    }

    private func handleBackendStateTick() {
        guard let coordinator = syncCoordinator else { return }
        if isMasterFeed {
            let hasVideo = showTestPatternPlaceholder
                || (backendMode == .avPlayer && avBackend.currentURL != nil)
                || (backendMode == .webView && webBackend.hasActiveVideoElement)
            coordinator.publishMasterState(
                elapsedSeconds: currentPlaybackTime,
                isPlaying: isPlaying,
                wallClockTimestamp: currentWallClockTimestamp,
                currentURL: backendMode == .webView ? webBackend.currentURL : activeURL,
                hasActiveVideo: hasVideo
            )
        } else if coordinator.autoSyncEnabled && coordinator.hasMasterSignal {
            // Only auto-correct follower drift when significantly off (> 5.0s) and enforce a 6.0s cooldown
            // so buffering WebKit onboard streams never enter a choppy repeated-seek loop.
            let now = Date()
            guard now.timeIntervalSince(lastAutoDriftSeekAt) >= 6.0 else { return }
            let target = coordinator.estimatedMasterElapsed(at: now)
            let hasVideo = (backendMode == .webView && webBackend.hasActiveVideoElement) || backendMode == .avPlayer
            if hasVideo && abs(currentPlaybackTime - target) > 5.0 {
                lastAutoDriftSeekAt = now
                activeBackendAction { $0.seek(to: target) }
                if coordinator.masterIsPlaying && !isPlaying {
                    activeBackendAction { $0.play() }
                }
            }
        }
    }

    private func attemptDriverOnboardAutoSwitch() {
        guard case .driverOnboard(let driverNumber, let acronym) = config.feedType else { return }
        guard backendMode == .webView else { return }
        hasAttemptedOnboardSwitch = true

        let fullName = drivers.first(where: { $0.driverNumber == driverNumber })?.fullName ?? ""
        let lastName = fullName.split(separator: " ").last.map(String.init) ?? ""

        showSyncToast("Switching to #\(driverNumber) \(acronym) onboard…")
        onboardSwitchTask?.cancel()
        onboardSwitchTask = Task { @MainActor in
            for attempt in 1...14 {
                guard !Task.isCancelled else { return }
                let status = await withCheckedContinuation { continuation in
                    webBackend.selectDriverOnboard(
                        acronym: acronym,
                        driverNumber: driverNumber,
                        lastName: lastName
                    ) { result in
                        continuation.resume(returning: result)
                    }
                }
                videoSyncLogger.notice(
                    "Onboard switch attempt \(attempt) for #\(driverNumber) \(acronym, privacy: .public): \(status, privacy: .public)"
                )
                if status.hasPrefix("switched:") {
                    showSyncToast("#\(driverNumber) \(acronym) Onboard Active")
                    return
                }
                try? await Task.sleep(for: .milliseconds(750))
            }
            showSyncToast("Open F1 TV camera menu → #\(driverNumber) \(acronym)")
        }
    }

    private func snapFollowerToMasterIfNeeded() {
        guard let coordinator = syncCoordinator, coordinator.autoSyncEnabled, coordinator.hasMasterSignal else { return }
        hasPerformedInitialFollowerSnap = true
        let target = coordinator.estimatedMasterElapsed()
        activeBackendAction { backend in
            backend.seek(to: target)
            if coordinator.masterIsPlaying {
                backend.play()
            } else {
                backend.pause()
            }
        }
        showSyncToast("Aligned with World Feed @ \(VideoPlayerTheme.formatClockWithHours(target))")
    }

    private func applyFollowerCommand(_ command: PlaybackSyncCommand) {
        guard let coordinator = syncCoordinator, coordinator.autoSyncEnabled else { return }
        lastAppliedSyncGeneration = command.generation

        let target = max(0, command.targetElapsedSeconds)
        activeBackendAction { backend in
            if abs(backend.currentPlaybackTime - target) > 1.0 {
                backend.seek(to: target)
            }
            if command.isPlaying {
                backend.play()
            } else {
                backend.pause()
            }
        }
        showSyncToast(
            command.isPlaying
                ? "Synced to Master @ \(VideoPlayerTheme.formatClockWithHours(target))"
                : "Paused with Master @ \(VideoPlayerTheme.formatClockWithHours(target))"
        )
    }

    private func triggerTelemetrySync() {
        Task { @MainActor in
            var liveElapsed = currentPlaybackTime
            var liveWallClock = currentWallClockTimestamp
            var liveIsPlaying = isPlaying
            var liveVideoDetected = showTestPatternPlaceholder
                || (backendMode == .avPlayer && avBackend.currentURL != nil)
                || (backendMode == .webView && webBackend.hasActiveVideoElement)

            if backendMode == .webView && !showTestPatternPlaceholder {
                let fresh = await webBackend.readLiveVideoState()
                liveVideoDetected = fresh.found
                liveElapsed = fresh.elapsed
                liveIsPlaying = fresh.isPlaying
                liveWallClock = fresh.wallClock
            }

            if isMasterFeed, let coordinator = syncCoordinator {
                if liveVideoDetected {
                    coordinator.publishMasterState(
                        elapsedSeconds: liveElapsed,
                        isPlaying: liveIsPlaying,
                        wallClockTimestamp: liveWallClock,
                        currentURL: backendMode == .webView ? webBackend.currentURL : activeURL,
                        hasActiveVideo: true
                    )
                }
                if let cmd = coordinator.triggerManualSyncAll() {
                    showSyncToast("Synced All @ \(VideoPlayerTheme.formatClockWithHours(cmd.targetElapsedSeconds))")
                    return
                }
            } else if !isMasterFeed, let coordinator = syncCoordinator, coordinator.hasMasterSignal {
                snapFollowerToMasterIfNeeded()
                return
            }

            videoSyncLogger.notice(
                "Sync requested | mode=\(self.backendMode.rawValue, privacy: .public) url=\(self.activeURL.absoluteString, privacy: .public) videoDetected=\(liveVideoDetected, privacy: .public) elapsed=\(liveElapsed, format: .fixed(precision: 2)) wallClock=\(liveWallClock?.ISO8601Format() ?? "nil", privacy: .public)"
            )

            if let onSyncVideoOffset, let customMessage = onSyncVideoOffset(liveWallClock, liveElapsed) {
                showSyncToast(customMessage)
                return
            }

            let syncDate: Date
            let sourceLabel: String

            if let liveWallClock {
                syncDate = liveWallClock
                sourceLabel = "Synced (Wall-Clock)"
            } else if !liveVideoDetected {
                sourceLabel = "No HTML5 video element detected"
                showSyncToast(sourceLabel)
                return
            } else {
                syncDate = sessionAnchorDate.addingTimeInterval(liveElapsed)
                sourceLabel = "Synced @ \(VideoPlayerTheme.formatClockWithHours(liveElapsed))"
            }

            onSyncTimestamp?(syncDate)
            showSyncToast(sourceLabel)
        }
    }

    private func showSyncToast(_ message: String) {
        toastTask?.cancel()
        syncToastMessage = message
        toastTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(2500))
            guard !Task.isCancelled else { return }
            syncToastMessage = nil
        }
    }

    private func spawnFeed(_ feedConfig: VideoFeedConfig) {
        if let onSpawnFeed {
            onSpawnFeed(feedConfig)
        } else if case .mainBroadcast = feedConfig.feedType {
            openWindow(id: PitWallConstants.mainWorldFeedWindowID)
        } else {
            openWindow(id: PitWallConstants.videoFeedWindowID, value: feedConfig)
        }
    }
}

// MARK: - Offline Test Pattern Placeholder

private struct TestPatternPlaceholderView: View {
    let feedBadge: String
    let title: String
    let accentColor: Color
    let elapsedSeconds: TimeInterval
    let isPlaying: Bool
    let onLoadSampleHLS: () -> Void
    let onEditURL: () -> Void

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.06, green: 0.08, blue: 0.12),
                    Color(red: 0.03, green: 0.04, blue: 0.06)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            // Subtle motorsport telemetry grid lines
            Canvas { context, size in
                let step: CGFloat = 44
                var path = Path()
                for x in stride(from: 0, through: size.width, by: step) {
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: size.height))
                }
                for y in stride(from: 0, through: size.height, by: step) {
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: size.width, y: y))
                }
                context.stroke(path, with: .color(.white.opacity(0.05)), lineWidth: 1)
            }

            VStack(spacing: 18) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(isPlaying ? Color.green : Color.orange)
                        .frame(width: 9, height: 9)
                    Text(feedBadge)
                        .font(.caption.weight(.bold))
                        .tracking(1.2)
                        .foregroundStyle(accentColor)
                }

                Text(VideoPlayerTheme.formatClock(elapsedSeconds))
                    .font(.system(size: 52, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white)

                VStack(spacing: 4) {
                    Text(title)
                        .font(.headline)
                    Text("Offline test placeholder — use Play/Pause and Sync Telemetry to verify clock alignment.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 24)

                HStack(spacing: 12) {
                    Button(action: onLoadSampleHLS) {
                        Label("Load Sample HLS", systemImage: "play.rectangle")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(accentColor)

                    Button(action: onEditURL) {
                        Label("Enter Stream URL", systemImage: "link")
                    }
                    .buttonStyle(.bordered)
                }
                .controlSize(.small)
            }
            .padding(24)
        }
    }
}
