import AVFoundation
import AVKit
import Foundation
import Observation
import os
import PitWallShared
import SwiftUI
import UIKit

private let avPlayerLogger = Logger(subsystem: "com.pitwallspatial.app", category: "AVPlayer")

/// Native `AVPlayer` backend for local MP4/MOV assets, HLS streams, and future FairPlay HLS playback.
@MainActor
@Observable
public final class AVPlayerFallbackBackend: VideoPlayerBackend {
    public let player: AVPlayer
    public private(set) var currentPlaybackTime: TimeInterval = 0
    public private(set) var currentWallClockTimestamp: Date?
    public private(set) var isPlaying: Bool = false
    public var isMuted: Bool {
        didSet {
            player.isMuted = isMuted
        }
    }
    public private(set) var isLoading: Bool = false
    public private(set) var errorDescription: String?
    public private(set) var currentURL: URL?
    public private(set) var duration: TimeInterval?
    public private(set) var isSeekable: Bool = false
    public let backendName: String = "AVPlayer"

    /// Extension hook allowing callers to attach an `AVContentKeySession` for future FairPlay HLS DRM.
    @ObservationIgnored
    public var onConfigureAsset: (@MainActor (AVURLAsset) -> Void)?

    @ObservationIgnored
    private var contentKeySession: AVContentKeySession?
    @ObservationIgnored
    private var contentKeyDelegate: FairPlayContentKeyDelegate?
    @ObservationIgnored
    private var timeObserverToken: Any?
    @ObservationIgnored
    private var timeControlObservation: NSKeyValueObservation?
    @ObservationIgnored
    private var itemStatusObservation: NSKeyValueObservation?
    @ObservationIgnored
    private var itemDurationObservation: NSKeyValueObservation?
    @ObservationIgnored
    private var failedToEndObserver: NSObjectProtocol?
    @ObservationIgnored
    private var didPlayToEndObserver: NSObjectProtocol?
    @ObservationIgnored
    private var observerCleanupBox: ObserverCleanupBox?

    public init(
        initialMuted: Bool = false,
        onConfigureAsset: (@MainActor (AVURLAsset) -> Void)? = nil
    ) {
        let avPlayer = AVPlayer()
        avPlayer.isMuted = initialMuted
        avPlayer.actionAtItemEnd = .pause
        avPlayer.automaticallyWaitsToMinimizeStalling = true

        self.player = avPlayer
        self.isMuted = initialMuted
        self.onConfigureAsset = onConfigureAsset

        let cleanupBox = ObserverCleanupBox(player: avPlayer)
        self.observerCleanupBox = cleanupBox

        installPlayerObservers(cleanupBox: cleanupBox)
    }

    deinit {
        observerCleanupBox?.cleanup()
    }

    /// Loads a direct HLS/MP4 URL, optionally attaching HTTP headers/cookies and FairPlay DRM metadata.
    public func load(
        url: URL,
        httpHeaders: [String: String]? = nil,
        cookies: [HTTPCookie]? = nil,
        fairPlayLAURL: URL? = nil,
        drmToken: String? = nil,
        certificateURL: URL? = nil
    ) {
        currentURL = url
        errorDescription = nil
        isLoading = true
        currentPlaybackTime = 0
        currentWallClockTimestamp = nil
        duration = nil
        isSeekable = false

        removeCurrentItemObservers()

        if observerCleanupBox == nil {
            let cleanupBox = ObserverCleanupBox(player: player)
            observerCleanupBox = cleanupBox
            installPlayerObservers(cleanupBox: cleanupBox)
        } else if timeObserverToken == nil, let cleanupBox = observerCleanupBox {
            installPlayerObservers(cleanupBox: cleanupBox)
        }

        var assetOptions: [String: Any] = [:]
        if let httpHeaders, !httpHeaders.isEmpty {
            assetOptions["AVURLAssetHTTPHeaderFieldsKey"] = httpHeaders
        }
        if let cookies, !cookies.isEmpty {
            assetOptions[AVURLAssetHTTPCookiesKey] = cookies
        }
        let asset = AVURLAsset(url: url, options: assetOptions.isEmpty ? nil : assetOptions)
        if let fairPlayLAURL {
            let delegate = FairPlayContentKeyDelegate(
                laURL: fairPlayLAURL,
                drmToken: drmToken,
                certificateURL: certificateURL
            )
            let keySession = AVContentKeySession(keySystem: .fairPlayStreaming)
            keySession.setDelegate(delegate, queue: DispatchQueue(label: "com.pitwallspatial.fairplay"))
            keySession.addContentKeyRecipient(asset)
            self.contentKeyDelegate = delegate
            self.contentKeySession = keySession
        } else {
            self.contentKeySession = nil
            self.contentKeyDelegate = nil
        }

        onConfigureAsset?(asset)

        let item = AVPlayerItem(asset: asset)
        installItemObservers(for: item)

        player.replaceCurrentItem(with: item)
        player.isMuted = isMuted
        player.play()
    }

    public func load(url: URL) {
        load(url: url, fairPlayLAURL: nil, drmToken: nil, certificateURL: nil)
    }

    public func play() {
        errorDescription = nil
        player.play()
    }

    public func pause() {
        player.pause()
    }

    public func skip(by seconds: TimeInterval) -> Bool {
        guard let item = player.currentItem, isSeekable else { return false }
        let ranges = item.seekableTimeRanges
        let lower = ranges.first?.timeRangeValue.start.seconds ?? 0
        let upper = ranges.last?.timeRangeValue.end.seconds ?? duration ?? .infinity
        let current = player.currentTime().seconds
        guard current.isFinite, seconds.isFinite else { return false }
        let target = min(upper, max(lower, current + seconds))
        guard target != current else { return false }
        seek(to: target)
        return true
    }

    public func seek(to seconds: TimeInterval) {
        guard seconds.isFinite else { return }
        let clampedUpper = duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? seconds
        let targetSeconds = max(0, min(seconds, clampedUpper))
        let targetTime = CMTime(seconds: targetSeconds, preferredTimescale: 600)
        player.seek(to: targetTime, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshClockSnapshot()
            }
        }
    }

    public func reload() {
        guard let currentURL else { return }
        load(url: currentURL)
    }

    /// Explicitly pauses playback and detaches KVO, periodic time, and notification observers.
    public func tearDown() {
        player.pause()
        removeCurrentItemObservers()
        timeControlObservation?.invalidate()
        timeControlObservation = nil

        if let token = timeObserverToken {
            player.removeTimeObserver(token)
            timeObserverToken = nil
            observerCleanupBox?.timeObserverToken = nil
        }

        observerCleanupBox?.cleanup()
    }

    // MARK: - Observers

    private func installPlayerObservers(cleanupBox: ObserverCleanupBox) {
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        let token = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshClockSnapshot()
            }
        }
        timeObserverToken = token
        cleanupBox.timeObserverToken = token

        timeControlObservation = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] observedPlayer, _ in
            let status = observedPlayer.timeControlStatus
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch status {
                case .playing:
                    self.isPlaying = true
                    self.isLoading = false
                case .waitingToPlayAtSpecifiedRate:
                    self.isPlaying = false
                    self.isLoading = (self.currentURL != nil && self.errorDescription == nil)
                case .paused:
                    self.isPlaying = false
                    if self.player.currentItem?.status == .readyToPlay {
                        self.isLoading = false
                    }
                @unknown default:
                    break
                }
            }
        }
    }

    private func installItemObservers(for item: AVPlayerItem) {
        itemStatusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] observedItem, _ in
            let status = observedItem.status
            let itemError = observedItem.error?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self, self.player.currentItem === observedItem else { return }
                switch status {
                case .unknown:
                    self.isLoading = true
                case .readyToPlay:
                    self.isLoading = false
                    self.errorDescription = nil
                    self.refreshClockSnapshot()
                case .failed:
                    self.isLoading = false
                    self.isPlaying = false
                    let nsErr = observedItem.error as NSError?
                    let underlying = nsErr?.userInfo[NSUnderlyingErrorKey] as? NSError
                    let lastLog = observedItem.errorLog()?.events.last
                    avPlayerLogger.error(
                        "AVPlayerItem failed | host=\(self.currentURL?.host ?? "nil", privacy: .public) ext=\(self.currentURL?.pathExtension ?? "nil", privacy: .public) domain=\(nsErr?.domain ?? "nil", privacy: .public) code=\(nsErr?.code ?? 0) underlying=\(underlying?.domain ?? "nil", privacy: .public):\(underlying?.code ?? 0) statusCode=\(lastLog?.errorStatusCode ?? 0) comment=\(lastLog?.errorComment ?? "nil", privacy: .public)"
                    )
                    self.errorDescription = itemError ?? "Unable to play this media stream."
                @unknown default:
                    break
                }
            }
        }

        itemDurationObservation = item.observe(\.duration, options: [.initial, .new]) { [weak self] observedItem, _ in
            let rawDuration = observedItem.duration.seconds
            Task { @MainActor [weak self] in
                guard let self, self.player.currentItem === observedItem else { return }
                if rawDuration.isFinite && rawDuration > 0 {
                    self.duration = rawDuration
                    self.isSeekable = true
                } else {
                    self.duration = nil
                    self.isSeekable = !observedItem.seekableTimeRanges.isEmpty
                }
            }
        }

        failedToEndObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] notification in
            let err = (notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError)?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isLoading = false
                self.isPlaying = false
                self.errorDescription = err ?? "Stream playback interrupted."
            }
        }

        didPlayToEndObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isPlaying = false
            }
        }
    }

    private func removeCurrentItemObservers() {
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        itemDurationObservation?.invalidate()
        itemDurationObservation = nil

        if let failedToEndObserver {
            NotificationCenter.default.removeObserver(failedToEndObserver)
            self.failedToEndObserver = nil
        }
        if let didPlayToEndObserver {
            NotificationCenter.default.removeObserver(didPlayToEndObserver)
            self.didPlayToEndObserver = nil
        }
    }

    private func refreshClockSnapshot() {
        let seconds = player.currentTime().seconds
        if seconds.isFinite && seconds >= 0 {
            currentPlaybackTime = seconds
        }
        // Uses EXT-X-PROGRAM-DATE-TIME for live HLS feeds when published by the stream manifest.
        currentWallClockTimestamp = player.currentItem?.currentDate()
        isPlaying = (player.timeControlStatus == .playing)
    }
}

/// Standard Apple FairPlay Streaming (`AVContentKeySession`) delegate for authorized HLS streams.
private final class FairPlayContentKeyDelegate: NSObject, AVContentKeySessionDelegate, @unchecked Sendable {
    private let laURL: URL
    private let drmToken: String?
    private let certificateURL: URL?

    init(laURL: URL, drmToken: String?, certificateURL: URL?) {
        self.laURL = laURL
        self.drmToken = drmToken
        self.certificateURL = certificateURL
    }

    func contentKeySession(
        _ session: AVContentKeySession,
        didProvide keyRequest: AVContentKeyRequest
    ) {
        Task {
            do {
                guard let certURL = certificateURL else {
                    throw NSError(
                        domain: "PitWallFairPlay",
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: "Missing FairPlay application certificate URL."]
                    )
                }
                let (certData, _) = try await URLSession.shared.data(from: certURL)
                let assetID = (keyRequest.identifier as? String)?
                    .replacingOccurrences(of: "skd://", with: "")
                    .data(using: .utf8) ?? Data()

                let spcData = try await keyRequest.makeStreamingContentKeyRequestData(
                    forApp: certData,
                    contentIdentifier: assetID
                )

                var request = URLRequest(url: laURL)
                request.httpMethod = "POST"
                request.httpBody = spcData
                request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                if let drmToken, !drmToken.isEmpty {
                    request.setValue(drmToken, forHTTPHeaderField: "customdata")
                    request.setValue("Bearer \(drmToken)", forHTTPHeaderField: "Authorization")
                }

                let (ckcData, response) = try await URLSession.shared.data(for: request)
                if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    throw NSError(
                        domain: "PitWallFairPlay",
                        code: http.statusCode,
                        userInfo: [NSLocalizedDescriptionKey: "FairPlay license request returned HTTP \(http.statusCode)."]
                    )
                }
                keyRequest.processContentKeyResponse(AVContentKeyResponse(fairPlayStreamingKeyResponseData: ckcData))
            } catch {
                keyRequest.processContentKeyResponseError(error)
            }
        }
    }
}

/// Thread-safe holder ensuring `AVPlayer` time observer teardown works cleanly inside Swift 6 nonisolated `deinit`.
private final class ObserverCleanupBox: @unchecked Sendable {
    private let lock = NSLock()
    private weak var player: AVPlayer?
    private var _timeObserverToken: Any?

    var timeObserverToken: Any? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _timeObserverToken
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _timeObserverToken = newValue
        }
    }

    init(player: AVPlayer) {
        self.player = player
    }

    func cleanup() {
        lock.lock()
        let token = _timeObserverToken
        _timeObserverToken = nil
        let targetPlayer = player
        lock.unlock()

        if let token, let targetPlayer {
            targetPlayer.removeTimeObserver(token)
        }
    }
}

/// visionOS-native `AVPlayerViewController` wrapper suitable for SwiftUI spatial windows.
public struct AVPlayerContainerView: UIViewControllerRepresentable {
    public let player: AVPlayer
    public let showsPlaybackControls: Bool

    public init(player: AVPlayer, showsPlaybackControls: Bool = false) {
        self.player = player
        self.showsPlaybackControls = showsPlaybackControls
    }

    public func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.showsPlaybackControls = showsPlaybackControls
        controller.videoGravity = .resizeAspect
        controller.view.backgroundColor = .clear
        return controller
    }

    public func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {
        if uiViewController.player !== player {
            uiViewController.player = player
        }
        if uiViewController.showsPlaybackControls != showsPlaybackControls {
            uiViewController.showsPlaybackControls = showsPlaybackControls
        }
    }

    public static func dismantleUIViewController(_ uiViewController: AVPlayerViewController, coordinator: ()) {
        uiViewController.player = nil
    }
}
