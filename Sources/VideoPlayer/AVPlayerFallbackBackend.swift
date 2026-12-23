import AVFoundation
import AVKit
import Foundation
import Observation
import PitWallShared
import SwiftUI
import UIKit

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

    public func load(url: URL) {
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

        let asset = AVURLAsset(url: url)
        onConfigureAsset?(asset)

        let item = AVPlayerItem(asset: asset)
        installItemObservers(for: item)

        player.replaceCurrentItem(with: item)
        player.isMuted = isMuted
        player.play()
    }

    public func play() {
        errorDescription = nil
        player.play()
    }

    public func pause() {
        player.pause()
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
