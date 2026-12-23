import AVKit
import Foundation
import os
import PitWallDataEngine
import PitWallShared
import SwiftUI

private let videoSyncLogger = Logger(subsystem: "com.pitwallspatial.app", category: "VideoSync")

/// PitWall controls and synchronization for direct replays, embedded F1 TV and AVPlayer.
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

    @State private var siteBackend: WebViewVideoBackend
    @State private var dashBackend: WebViewVideoBackend
    private var webBackend: WebViewVideoBackend { dashURL != nil ? dashBackend : siteBackend }
    @State private var avBackend: AVPlayerFallbackBackend
    @State private var backendMode: VideoBackendMode
    @State private var activeURL: URL
    @State private var resolvedSourcePageURL: URL?
    @State private var resolvingReplay: Bool
    @State private var dashURL: URL?
    @State private var onboardWidth: CGFloat = 0
    @State private var scrubTime: TimeInterval?
    @State private var replayStart = 0.0
    @State private var replayPlaying = true
    @State private var showTestPatternPlaceholder: Bool
    @State private var placeholderElapsed: TimeInterval = 0
    @State private var placeholderIsPlaying: Bool = true
    @State private var placeholderIsMuted: Bool
    @State private var sessionAnchorDate: Date = Date()

    @Namespace private var playbackHover
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @State private var manuallyOffset = false
    @State private var skipPending = false
    @State private var isEditingURL: Bool = false
    @State private var draftURLString: String = ""
    @State private var urlValidationError: String?
    @State private var syncToastMessage: String?
    @State private var toastTask: Task<Void, Never>?
    @State private var lastAppliedSyncGeneration: Int = 0
    @State private var hasPerformedInitialFollowerSnap: Bool = false
    @State private var onboardSwitchTask: Task<Void, Never>?
    @State private var hasAttemptedOnboardSwitch: Bool = false
    @State private var driftControl = FollowerDriftControl()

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

        let automatic = PlaybackSyncCoordinator.isDirectF1TVDetailURL(config.url) && (isMasterFeed || config.isOnboard)
            && syncCoordinator?.activeSession?.isDemo != true
            && (syncCoordinator?.activeSession?.dateEnd ?? .distantPast) < Date()
        _resolvingReplay = State(initialValue: automatic)
        _dashBackend = State(initialValue: WebViewVideoBackend(initialMuted: config.isMuted, feedLabel: config.feedType.badgeText))
        _siteBackend = State(initialValue: WebViewVideoBackend(initialMuted: config.isMuted, feedLabel: config.feedType.badgeText))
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
        if resolvingReplay || (dashURL != nil && !dashBackend.hasActiveVideoElement) { return true }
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
                        .hoverEffect(in: HoverEffectGroup(playbackHover)) { effect, active, _ in
                            effect.opacity(active ? 1 : 0.72)
                        }
                    Spacer()
                }
                Spacer()
            }
            .padding(16)
            .allowsHitTesting(false)

            if dashURL != nil, let duration = dashBackend.videoDuration, duration > 0 {
                VStack {
                    Spacer()
                    replayTimeline(duration: duration)
                        .hoverEffect(in: HoverEffectGroup(playbackHover), isEnabled: !voiceOverEnabled && scrubTime == nil) { effect, active, _ in
                            effect.animation(.easeInOut(duration: 0.18).delay(active ? 0 : 0.55)) {
                                $0.opacity(active ? 1 : 0)
                            }
                        }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 16)
            }

            // Sync confirmation toast
            if let syncToastMessage {
                VStack {
                    Spacer()
                    syncToastView(message: syncToastMessage)
                        .padding(.bottom, dashURL == nil ? 22 : 74)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                .allowsHitTesting(false)
            }
        }
        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 24))
        .hoverEffectGroup(HoverEffectGroup(playbackHover))
        .onGeometryChange(for: CGFloat.self) { proxy in
            config.isOnboard ? proxy.size.width : 0
        } action: { width in
            onboardWidth = width
        }
        .ornament(attachmentAnchor: .scene(.bottom), contentAlignment: .top) {
            sizedPlaybackButtons
                .contentShape(.hoverEffect, Rectangle())
                .hoverEffect(in: HoverEffectGroup(playbackHover), isEnabled: !voiceOverEnabled) { effect, active, _ in
                    effect.animation(.easeInOut(duration: 0.18).delay(active ? 0 : 0.55)) {
                        $0.opacity(active ? 1 : 0)
                    }
                }
        }
        .sheet(isPresented: $isEditingURL) {
            customURLSheet
        }
        .task(id: resolvingReplay) {
            if resolvingReplay { await resolveReplay() }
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
                if backendMode == .avPlayer && avBackend.currentURL == nil && VideoStreamURLClassifier.isDirectMediaURL(activeURL) {
                    sessionAnchorDate = Date()
                    avBackend.load(url: activeURL)
                }
            }
        }
        .onChange(of: avBackend.isPlaying) { _, nowPlaying in
            if backendMode == .avPlayer {
                if nowPlaying && !isMasterFeed && !manuallyOffset && !hasPerformedInitialFollowerSnap {
                    snapFollowerToMasterIfNeeded()
                }
                handleBackendStateTick()
            }
        }
        .onChange(of: avBackend.errorDescription) { _, err in
            if err != nil, backendMode == .avPlayer, resolvedSourcePageURL != nil {
                useF1TVPage()
            }
        }
        .onChange(of: webBackend.stateUpdateTick) { _, _ in
            if backendMode == .webView { handleBackendStateTick() }
        }
        .onChange(of: avBackend.currentPlaybackTime) { _, _ in
            if backendMode == .avPlayer {
                handleBackendStateTick()
            }
        }
        .onChange(of: syncCoordinator?.latestCommand?.generation ?? 0) { _, newGeneration in
            guard !isMasterFeed, let command = syncCoordinator?.latestCommand, newGeneration != lastAppliedSyncGeneration else {
                return
            }
            applyFollowerCommand(command)
        }
        .onChange(of: webBackend.hasActiveVideoElement) { _, hasVideo in
            if hasVideo && !isMasterFeed && !manuallyOffset && !hasPerformedInitialFollowerSnap {
                snapFollowerToMasterIfNeeded()
            }
            if hasVideo && dashURL == nil && !isMasterFeed && !hasAttemptedOnboardSwitch {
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
        } else if resolvingReplay {
            Color.clear
        } else if let dashURL {
            ShakaReplayView(stream: dashURL, backend: dashBackend, startTime: replayStart, playing: replayPlaying) {
                if self.dashURL == dashURL { useF1TVPage() }
            }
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
                if (avBackend.currentURL != nil || VideoStreamURLClassifier.isDirectMediaURL(activeURL)) && avBackend.errorDescription == nil {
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

    private var syncLabel: String {
        if isMasterFeed { return "MASTER" }
        if manuallyOffset { return "MANUAL" }
        guard let coordinator = syncCoordinator, coordinator.hasMasterSignal else { return "WAITING" }
        if !coordinator.autoSyncEnabled { return "MANUAL" }
        let drift = currentPlaybackTime - coordinator.estimatedMasterElapsed()
        let aligned = !PlaybackSyncCommand.needsFollowerSeek(drift: drift, isPlaying: coordinator.masterIsPlaying)
        return aligned && isPlaying == coordinator.masterIsPlaying && !isLoading && !webBackend.isWaitingForVideo
            ? "SYNCED" : "SYNCING"
    }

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
                Text(resolvingReplay ? "AUTO" : dashURL != nil ? "DASH" : backendMode.shortLabel.uppercased())
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }

            Text(VideoPlayerTheme.formatClock(currentPlaybackTime))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)

            if syncCoordinator != nil {
                Text(syncLabel)
                    .font(.race(9))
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
            Text(resolvingReplay || dashURL != nil ? "Loading replay…" : "Connecting to \(backendMode.displayName)…")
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

    private func replayTimeline(duration: Double) -> some View {
        let elapsed = min(duration, max(0, scrubTime ?? currentPlaybackTime))
        return HStack(spacing: 14) {
            Text(VideoPlayerTheme.formatClock(elapsed))
            GeometryReader { geometry in
                let width = max(1, geometry.size.width)
                let progress = width * CGFloat(elapsed / duration)
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.32))
                    Capsule().fill(accentColor).frame(width: progress)
                    Circle().fill(.white)
                        .frame(width: 10, height: 10)
                        .offset(x: progress - 5)
                }
                .frame(height: scrubTime == nil ? 4 : 7)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        scrubTime = duration * Double(min(1, max(0, value.location.x / width)))
                    }
                    .onEnded { value in
                        seekReplay(to: duration * Double(value.location.x / width), duration: duration)
                    })
            }
            .frame(height: 48)
            Text(VideoPlayerTheme.formatClock(duration))
        }
        .font(.caption.monospacedDigit().weight(.semibold))
        .foregroundStyle(.white)
        .padding(.horizontal, 18)
        .frame(maxWidth: 680)
        .background(.black.opacity(0.48), in: Capsule())
        .glassBackgroundEffect(in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Replay position")
        .accessibilityValue("\(VideoPlayerTheme.formatClock(elapsed)) of \(VideoPlayerTheme.formatClock(duration))")
        .accessibilityAdjustableAction { direction in
            seekReplay(to: elapsed + (direction == .increment ? 10 : -10), duration: duration)
        }
    }

    private func seekReplay(to target: Double, duration: Double) {
        scrubTime = nil
        if !isMasterFeed { manuallyOffset = true }
        dashBackend.seek(to: min(duration, max(0, target)))
    }

    @ViewBuilder
    private var sizedPlaybackButtons: some View {
        if config.isOnboard {
            playbackButtons
                .padding(.top, 12)
                .modifier(OnboardControlSizing(videoWidth: onboardWidth))
        } else {
            playbackButtons
                .padding(.top, 12)
        }
    }

    private var playbackButtons: some View {
        HStack(spacing: 6) {
            skipButton(forward: false)

            Button {
                togglePlayPause()
            } label: {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .frame(width: 22, height: 22)
            }
            .help(isPlaying ? "Pause" : "Play")

            skipButton(forward: true)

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

            if resolvedSourcePageURL != nil {
                Menu {
                    Button("Automatic", action: retryReplay)
                    Button("F1 TV website", action: useF1TVPage)
                } label: {
                    Image(systemName: "play.rectangle.on.rectangle").frame(width: 22, height: 22)
                }
                .accessibilityLabel("Playback source")
            } else if VideoStreamURLClassifier.isDirectMediaURL(activeURL) || backendMode == .avPlayer {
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
                .help("Use F1 TV web playback or try native HLS playback")
            }

            Button {
                triggerTelemetrySync()
            } label: {
                Label("Sync", systemImage: "arrow.triangle.2.circlepath")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 6)
            }
            .buttonStyle(.borderedProminent)
            .tint(accentColor)
            .help(isMasterFeed ? "Sync all feeds and timing" : "Sync to World Feed")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .glassBackgroundEffect(in: Capsule())
    }

    private func skipButton(forward: Bool) -> some View {
        let title = forward ? "Forward 10 seconds" : "Back 10 seconds"
        return Button {
            skip(by: forward ? 10 : -10)
        } label: {
            Image(systemName: forward ? "goforward.10" : "gobackward.10")
                .frame(width: 22, height: 22)
        }
        .accessibilityLabel(Text(title))
        .help(Text(title))
        .disabled(skipPending || (!showTestPatternPlaceholder && (backendMode == .webView
            ? !webBackend.hasActiveVideoElement : !avBackend.isSeekable)))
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

    private func skip(by seconds: TimeInterval) {
        if showTestPatternPlaceholder {
            placeholderElapsed = max(0, placeholderElapsed + seconds)
            return
        }
        guard !skipPending else { return }
        switch backendMode {
        case .webView:
            skipPending = true
            webBackend.skip(by: seconds) { success in
                skipPending = false
                if success {
                    if !isMasterFeed { manuallyOffset = true }
                } else {
                    showSyncToast("Couldn’t confirm the skip.")
                }
            }
        case .avPlayer:
            if avBackend.skip(by: seconds), !isMasterFeed { manuallyOffset = true }
        }
    }

    private func togglePlayPause() {
        if showTestPatternPlaceholder {
            placeholderIsPlaying.toggle()
            return
        }
        if !isMasterFeed { manuallyOffset = true }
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
        if resolvedSourcePageURL != nil && (dashURL != nil || backendMode == .avPlayer) {
            retryReplay()
        } else { activeBackendAction { $0.reload() } }
    }

    private func switchBackend(to newMode: VideoBackendMode) {
        skipPending = false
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
            if let page = resolvedSourcePageURL { activeURL = page }
            hasAttemptedOnboardSwitch = false
            hasPerformedInitialFollowerSnap = false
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

        // Race pages load once in WebKit. Direct media still uses AVPlayer.
        hasAttemptedOnboardSwitch = false
        hasPerformedInitialFollowerSnap = false
        let reloadPage = backendMode == .webView && url == activeURL
        let targetMode = forceMode ?? (VideoStreamURLClassifier.isDirectMediaURL(url) ? .avPlayer : .webView)
        let currentMuted = isMuted
        resolvedSourcePageURL = PlaybackSyncCoordinator.isDirectF1TVDetailURL(url) ? url : nil
        resolvingReplay = false
        dashURL = nil
        activeURL = url
        backendMode = targetMode

        switch targetMode {
        case .webView:
            webBackend.isMuted = currentMuted
            if reloadPage { webBackend.reload() }
        case .avPlayer:
            avBackend.isMuted = currentMuted
            avBackend.load(url: url)
        }
    }

    private func prepareReplayChange() {
        let muted = isMuted
        onboardSwitchTask?.cancel()
        webBackend.pause()
        avBackend.pause()
        dashURL = nil
        backendMode = .webView
        siteBackend.isMuted = muted
        dashBackend.isMuted = muted
        avBackend.isMuted = muted
        skipPending = false
        scrubTime = nil
        hasAttemptedOnboardSwitch = false
        hasPerformedInitialFollowerSnap = false
        if isMasterFeed { syncCoordinator?.clearMasterSignal() }
    }

    private func retryReplay() {
        replayStart = currentPlaybackTime
        replayPlaying = isPlaying || currentPlaybackTime == 0
        prepareReplayChange()
        resolvingReplay = true
    }

    private func useF1TVPage() {
        guard let page = resolvedSourcePageURL else { return }
        prepareReplayChange()
        activeURL = page
        resolvingReplay = false
    }

    private func resolveReplay() async {
        let auth = F1TVSessionAuth.shared
        guard let page = resolvedSourcePageURL, page.host?.lowercased() == "f1tv.formula1.com",
              let id = F1TVCatalogClient.extractContentID(from: page),
              await auth.refreshFromWebCookies(), let token = auth.subscriptionToken else {
            if !Task.isCancelled { resolvingReplay = false }
            return
        }
        let source = try? await catalogClient.resolveReplay(contentId: id, feed: config.feedType, token: token)
        guard !Task.isCancelled, resolvingReplay, page == resolvedSourcePageURL else { return }
        resolvingReplay = false
        if isMasterFeed, replayStart == 0 {
            replayStart = syncCoordinator?.masterElapsedSeconds ?? 0
        }
        if !isMasterFeed, !manuallyOffset, let syncCoordinator, syncCoordinator.hasMasterSignal, syncCoordinator.autoSyncEnabled {
            replayStart = syncCoordinator.estimatedMasterElapsed()
            replayPlaying = syncCoordinator.masterIsPlaying
        }
        switch source {
        case .dash(let url):
            videoSyncLogger.notice("Direct DASH selected for \(config.feedType.badgeText, privacy: .public)")
            dashURL = url
        case .hls(let url):
            backendMode = .avPlayer
            avBackend.load(url: url)
            if replayStart > 0 { avBackend.seek(to: replayStart) }
            if !replayPlaying { avBackend.pause() }
        case nil:
            break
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
        guard let coordinator = syncCoordinator, !resolvingReplay else { return }
        if dashURL != nil && (!dashBackend.hasActiveVideoElement || dashBackend.isWaitingForVideo) { return }
        if isMasterFeed {
            let hasVideo = showTestPatternPlaceholder
                || (backendMode == .avPlayer && avBackend.currentURL != nil)
                || (backendMode == .webView && webBackend.hasActiveVideoElement)
            coordinator.publishMasterState(
                elapsedSeconds: currentPlaybackTime,
                isPlaying: isPlaying,
                wallClockTimestamp: currentWallClockTimestamp,
                currentURL: backendMode == .webView && dashURL == nil ? webBackend.currentURL : activeURL,
                hasActiveVideo: hasVideo
            )
        } else if !skipPending && !manuallyOffset && coordinator.autoSyncEnabled && coordinator.hasMasterSignal {
            let now = Date()
            let target = coordinator.estimatedMasterElapsed(at: now)
            let ready = backendMode == .webView
                ? webBackend.hasActiveVideoElement && !webBackend.isWaitingForVideo
                : avBackend.isSeekable && !avBackend.isLoading
            let drift = currentPlaybackTime - target
            if driftControl.shouldSeek(drift: drift, ready: ready, at: now) {
                videoSyncLogger.notice("Correcting sustained drift for \(config.feedType.badgeText, privacy: .public): \(drift, privacy: .public)s")
                activeBackendAction { $0.seek(to: target) }
                if coordinator.masterIsPlaying && !isPlaying {
                    activeBackendAction { $0.play() }
                }
            }
        }
    }

    private func attemptDriverOnboardAutoSwitch() {
        guard case .driverOnboard(let driverNumber, let acronym) = config.feedType else { return }
        guard backendMode == .webView && dashURL == nil else { return }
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

    private func snapFollowerToMasterIfNeeded(manual: Bool = false) {
        guard let coordinator = syncCoordinator, coordinator.hasMasterSignal,
              coordinator.autoSyncEnabled || manual else { return }
        manuallyOffset = false
        hasPerformedInitialFollowerSnap = true
        let target = coordinator.estimatedMasterElapsed()
        activeBackendAction { backend in
            if PlaybackSyncCommand.needsFollowerSeek(
                drift: backend.currentPlaybackTime - target, isPlaying: coordinator.masterIsPlaying
            ) {
                driftControl.recordCommandSeek(at: Date())
                backend.seek(to: target)
            }
            if coordinator.masterIsPlaying {
                backend.play()
            } else {
                backend.pause()
            }
        }
        if manual { showSyncToast("Syncing with World Feed…") }
    }

    private func applyFollowerCommand(_ command: PlaybackSyncCommand) {
        guard let coordinator = syncCoordinator, !resolvingReplay, !skipPending,
              command.explicitSync || (coordinator.autoSyncEnabled && !manuallyOffset) else { return }
        if dashURL != nil && !dashBackend.hasActiveVideoElement { return }
        manuallyOffset = false
        lastAppliedSyncGeneration = command.generation

        let target = max(0, command.targetElapsedSeconds)
        activeBackendAction { backend in
            if PlaybackSyncCommand.needsFollowerSeek(
                drift: backend.currentPlaybackTime - target, isPlaying: command.isPlaying
            ) {
                driftControl.recordCommandSeek(at: Date())
                backend.seek(to: target)
            }
            if command.isPlaying {
                backend.play()
            } else {
                backend.pause()
            }
        }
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
                        currentURL: backendMode == .webView && dashURL == nil ? webBackend.currentURL : activeURL,
                        hasActiveVideo: true
                    )
                }
                if let cmd = coordinator.triggerManualSyncAll() {
                    showSyncToast("Syncing feeds @ \(VideoPlayerTheme.formatClockWithHours(cmd.targetElapsedSeconds))")
                    return
                }
            } else if !isMasterFeed, let coordinator = syncCoordinator, coordinator.hasMasterSignal {
                snapFollowerToMasterIfNeeded(manual: true)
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
        } else {
            openWindow.openFeed(feedConfig)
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
                    Text("Offline test placeholder — use Play/Pause and Sync to verify clock alignment.")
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

/// The ornament has its own layout, independent of the video window.
private struct OnboardControlSizing: ViewModifier {
    let videoWidth: CGFloat
    @State private var naturalSize: CGSize = .zero

    func body(content: Content) -> some View {
        let measured = naturalSize.width > 0 && videoWidth > 0
        let scale = measured ? min(1, videoWidth / max(560, naturalSize.width + 16)) : 1
        content
            .fixedSize()
            .onGeometryChange(for: CGSize.self) { $0.size } action: { naturalSize = $0 }
            .scaleEffect(scale)
            .frame(width: measured ? naturalSize.width * scale : nil,
                   height: measured ? naturalSize.height * scale : nil)
    }
}
