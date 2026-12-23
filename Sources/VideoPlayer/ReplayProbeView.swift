#if DEBUG
import AVKit
import os
import PitWallDataEngine
import PitWallShared
import SwiftUI
import WebKit

/// Launch-only experiment. No player here publishes to PlaybackSyncCoordinator.
struct ReplayProbeView: View {
    @State private var probe = ReplayProbe()

    var body: some View {
        VStack {
            Text("Las Vegas 2026 • Replay compatibility").font(.title)
            switch probe.mode {
            case .embedded:
                F1WebViewWrapper(url: probe.url, backend: probe.web)
            case .dash:
                ProbeBrowser(browser: probe.browser)
            case .hls:
                VideoPlayer(player: probe.av)
            case .idle:
                Spacer()
            }
            Text(probe.lines.suffix(7).joined(separator: "\n"))
                .font(.system(.caption, design: .monospaced))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding()
        .task { await probe.run() }
        .onDisappear { probe.stop() }
    }
}

private struct ProbeBrowser: UIViewRepresentable {
    let browser: WKWebView
    func makeUIView(context: Context) -> WKWebView { browser }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

@MainActor @Observable
private final class ReplayProbe {
    enum Mode: String { case embedded, dash, hls, idle }
    typealias Catalog = F1TVCatalogClient
    let url = URL(string: "https://f1tv.formula1.com/detail/1000010442/2026-las-vegas-grand-prix?action=play")!
    let web = WebViewVideoBackend(initialMuted: false, feedLabel: "Probe")
    let av = AVPlayer()
    let browser: WKWebView
    var mode = Mode.embedded
    var lines: [String] = []
    private let log = Logger(subsystem: "com.pitwallspatial.app", category: "ReplayProbe")
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsInlineMediaPlayback = true
        config.allowsAirPlayForMediaPlayback = false
        browser = WKWebView(frame: .zero, configuration: config)
    }

    private func report(_ text: String) {
        let line = "\(mode.rawValue) \(text)"
        lines.append(line)
        log.notice("\(line, privacy: .public)")
    }

    func stop() {
        web.pause()
        av.pause()
        av.replaceCurrentItem(with: nil)
        browser.stopLoading()
        browser.loadHTMLString("", baseURL: nil)
    }

    func run() async {
        #if targetEnvironment(simulator)
        report("Simulator • visionOS \(UIDevice.current.systemVersion)")
        #else
        report("\(UIDevice.current.model) • visionOS \(UIDevice.current.systemVersion)")
        #endif
        defer { stop() }
        do {
            if !ProcessInfo.processInfo.arguments.contains("-DirectOnly") {
                try await measure()
                if ProcessInfo.processInfo.arguments.contains("-EmbeddedOnly") { return }
            }
            web.pause()
            mode = .idle
            try await Task.sleep(for: .milliseconds(500))
            let auth = F1TVSessionAuth.shared
            guard await auth.refreshFromWebCookies(), let token = auth.subscriptionToken else {
                report("No signed-in session. Sign in via normal F1 TV playback and retry.")
                return
            }
            let client = Catalog()
            let id = Catalog.extractContentID(from: url)!
            let meta = await client.fetchChannels(contentId: id)
            let channel = Catalog.selectChannel(for: .mainBroadcast, in: meta.streams, contentId: id)
            report("Channels=\(meta.streams.count) encrypted flag=\(meta.isEncrypted) international=\(channel.title.uppercased() == "INTERNATIONAL")")
            let streams = try await client.replayProbeStreams(playbackPath: channel.playbackPath, ascendonToken: token)
            for stream in streams {
                try Task.checkCancellation()
                guard stream.streamURL.scheme == "https" else { report("Unsupported URL scheme"); continue }
                let ext = stream.streamURL.pathExtension.lowercased()
                let type = stream.streamType.uppercased()
                if ext == "mpd" || type.contains("DASH") { mode = .dash }
                else if ext == "m3u8" || type.contains("HLS") { mode = .hls }
                else { report("Unknown stream type"); continue }
                let metadata = await inspect(stream)
                try Task.checkCancellation()
                let loadStart = now
                if mode == .dash {
                    guard try await prepareShaka(stream, metadata: metadata) else { continue }
                } else {
                    guard !metadata.protected else {
                        report("Protected HLS needs a supported provider key configuration")
                        continue
                    }
                    av.replaceCurrentItem(with: AVPlayerItem(url: stream.streamURL))
                    av.play()
                }
                try await measure(start: loadStart)
                stop()
            }
            mode = .idle
            report("Finished. Picture and sound require human confirmation.")
        } catch Catalog.PlaybackError.unauthorized {
            report("Session or entitlement rejected")
        } catch let Catalog.PlaybackError.serverError(code, _) {
            report("Playback service HTTP \(code)")
        } catch is CancellationError {
            return
        } catch {
            report("Probe incomplete. Error code \((error as NSError).code)")
        }
    }

    private struct Metadata {
        var protected = false
        var widevine = false
        var fairPlay = false
    }

    // Only report known labels. Never log response bodies, URLs, player errors or tokens.
    private func inspect(_ stream: Catalog.PlayableStream) async -> Metadata {
        var text = (stream.drmType ?? "").lowercased()
        var info = Metadata()
        info.protected = stream.laURL != nil || stream.drmToken != nil ||
            !["", "none", "clear"].contains(text)
        do {
            let (data, response) = try await URLSession.shared.data(for: URLRequest(url: stream.streamURL, timeoutInterval: 12))
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            report("Manifest HTTP \(code)")
            if code == 200 { text += String(decoding: data.prefix(2_000_000), as: UTF8.self).lowercased() }
        } catch { report("Manifest unavailable, error \((error as NSError).code)") }
        info.widevine = text.contains("widevine") || text.contains("edef8ba9")
        info.fairPlay = text.contains("fairplay") || text.contains("com.apple.streamingkeydelivery")
        let playReady = text.contains("playready") || text.contains("9a04f079")
        info.protected = info.protected || info.widevine || info.fairPlay || playReady ||
            text.contains("contentprotection") || text.contains("method=sample-aes")
        let codecs = ["avc1","avc3","hvc1","hev1","av01","vp09","mp4a","ac-3","ec-3"].filter { text.contains($0) }
        report("Codecs=\(codecs.joined(separator: ",")) protection signaled=\(info.protected) Widevine=\(info.widevine) FairPlay=\(info.fairPlay) PlayReady=\(playReady)")
        return info
    }

    private func prepareShaka(_ stream: Catalog.PlayableStream, metadata: Metadata) async throws -> Bool {
        let html = """
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <style>body{margin:0;background:black}video{width:100%;height:100%}</style>
        <video playsinline disableRemotePlayback controls></video>
        """
        // A dedicated, non-routable app origin keeps media blobs in the same
        // document origin without inheriting F1 TV cookies or page scripts.
        browser.loadHTMLString(html, baseURL: URL(string: "https://pitwall.invalid/"))
        for _ in 0..<50 {
            try await Task.sleep(for: .milliseconds(100))
            if !browser.isLoading { break }
        }
        let flags = try await browser.callAsyncJavaScript("""
            const mime = 'video/mp4; codecs="avc1.42E01E"';
            async function supports(key) {
              try {
                await navigator.requestMediaKeySystemAccess(key,[{videoCapabilities:[{contentType:mime}]}]);
                return true;
              } catch { return false; }
            }
            return [!!window.MediaSource, !!window.ManagedMediaSource, isSecureContext,
              !!navigator.requestMediaKeySystemAccess, await supports('com.widevine.alpha'),
              await supports('com.apple.fps')];
            """, arguments: [:], in: nil, contentWorld: .page) as? [Bool]
        guard let flags, flags.count == 6 else { report("WebKit capability check failed"); return false }
        report("MSE=\(flags[0]) ManagedMSE=\(flags[1]) secure=\(flags[2]) EME=\(flags[3]) Widevine=\(flags[4]) FairPlay=\(flags[5])")
        guard let jsURL = Bundle.main.url(forResource: "shaka-player.compiled", withExtension: "js") else {
            report("Shaka missing. Stage the probe library first.")
            return false
        }
        let library = try String(contentsOf: jsURL, encoding: .utf8)
        _ = try await browser.evaluateJavaScript(library + "\n;void 0")
        let supported = try await browser.evaluateJavaScript("shaka.polyfill.installAll(); shaka.Player.isBrowserSupported()") as? Bool
        report("Shaka browser support=\(supported == true)")
        guard supported == true else { return false }
        if metadata.protected {
            report("No configured provider license integration for this protected manifest")
            return false
        }
        // The direct player receives only the signed media URL, never the subscription token.
        _ = try await browser.callAsyncJavaScript("""
            const video = document.querySelector('video');
            video.disableRemotePlayback = true;
            const player = window.probePlayer = new shaka.Player();
            player.configure({mediaSource:{useSourceElements:false}});
            window.stage = 1;
            window.failure = 0;
            function fail(e) { window.failure = Number(e.code) || -1; }
            player.addEventListener('error', e => fail(e.detail));
            player.getNetworkingEngine()?.registerResponseFilter((type,response) => {
              if (type === shaka.net.NetworkingEngine.RequestType.MANIFEST) window.stage = 3;
            });
            (async () => {
              await player.attach(video, false);
              window.stage = 2;
              await player.load(url, startTime);
              window.stage = 4;
              await video.play();
              window.stage = 5;
            })().catch(fail);
            return true;
            """, arguments: [
                "url": stream.streamURL.absoluteString,
                "startTime": ProcessInfo.processInfo.arguments.contains("-MidRace") ? 3360 : 0
            ], in: nil, contentWorld: .page)
        var last: [Int] = []
        for _ in 0..<70 {
            try await Task.sleep(for: .milliseconds(500))
            let state = try await browser.evaluateJavaScript("""
                (() => {
                  const v = document.querySelector('video');
                  return [window.stage,window.failure,v.readyState,v.networkState,v.error?.code||0,v.videoWidth,
                          Math.floor(v.buffered.length ? v.buffered.end(0) : 0)];
                })()
                """) as? [Int] ?? []
            guard state.count >= 7 else { report("Shaka state unavailable"); return false }
            if last != state {
                report("Shaka stage/error/ready/network/mediaError/width/buffer=\(state)")
                last = state
            }
            if state[1] != 0 || state[4] != 0 { return false }
            if state[0] == 5 { return true }
        }
        report("Shaka startup timeout")
        return false
    }

    private struct Sample {
        let time: Double
        let paused: Bool
        let ready: Bool
        let muted: Bool
    }

    private func sample() async -> Sample? {
        if mode == .hls {
            let t = av.currentTime().seconds
            guard av.currentItem?.status == .readyToPlay, t.isFinite else { return nil }
            return Sample(time: t, paused: av.timeControlStatus == .paused,
                          ready: av.timeControlStatus != .waitingToPlayAtSpecifiedRate, muted: av.isMuted)
        }
        let view = mode == .embedded ? web.webView : browser
        let script = """
        (() => {
          const v = window.__pitWallFindActiveVideo?.() ?? document.querySelector('video');
          if (!v || !v.videoWidth) return null;
          const t = window.__pitWallReadVideoState?.().currentTime ?? v.currentTime;
          return [t, v.paused, !v.seeking && v.readyState >= (v.paused ? 2 : 3), v.muted || v.volume === 0];
        })()
        """
        guard let data = try? await view?.evaluateJavaScript(script) as? [NSNumber],
              data.count == 4, data[0].doubleValue.isFinite else { return nil }
        return Sample(time: data[0].doubleValue, paused: data[1].boolValue,
                      ready: data[2].boolValue, muted: data[3].boolValue)
    }

    private func setPaused(_ paused: Bool) async {
        switch mode {
        case .embedded: paused ? web.pause() : web.play()
        case .hls: paused ? av.pause() : av.play()
        case .dash:
            _ = try? await browser.evaluateJavaScript("document.querySelector('video').\(paused ? "pause" : "play")(); void 0")
        case .idle: break
        }
    }

    private func skip(_ delta: Double) async {
        switch mode {
        case .embedded: web.skip(by: delta) { _ in }
        case .hls:
            av.seek(to: CMTime(seconds: av.currentTime().seconds + delta, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
        case .dash:
            _ = try? await browser.evaluateJavaScript("document.querySelector('video').currentTime += \(delta)")
        case .idle: break
        }
    }

    private func measure(start: Double? = nil) async throws {
        let started = start ?? now
        var previous: Sample?
        var stalls = 0
        var playingSince: Double?
        var lastAdvance = now
        var stalled = false
        while now - started < 120 {
            try await Task.sleep(for: .milliseconds(250))
            guard let state = await sample() else { continue }
            if state.paused && previous == nil { await setPaused(false) }
            if state.ready && !state.paused && state.time > (previous?.time ?? state.time) {
                if playingSince == nil {
                    playingSince = now
                    report(String(format: "Startup %.2fs, muted=%@", now - started, String(state.muted)))
                }
                lastAdvance = now
                stalled = false
            } else if playingSince != nil && !stalled && now - lastAdvance > 1.5 {
                stalls += 1
                stalled = true
            }
            previous = state
            if let playingSince, now - playingSince >= 60, !stalled { break }
            if playingSince == nil && now - started > 35 { break }
        }
        guard let playingSince, now - playingSince >= 60, !stalled,
              let t = previous?.time, t > 15 else {
            report("Could not establish sustained playback")
            return
        }
        report("Warmup stalls=\(stalls)")
        if mode == .dash {
            let stats = try? await browser.evaluateJavaScript("""
                (() => {
                  const v = document.querySelector('video');
                  const s = window.probePlayer.getStats();
                  return [v.videoWidth, v.videoHeight, v.audioTracks?.length ?? -1,
                          v.webkitAudioDecodedByteCount ?? -1, s.decodedFrames ?? -1, s.droppedFrames ?? -1];
                })()
                """) as? [NSNumber]
            if let stats {
                report("Width/height/audio tracks/audio bytes/decoded/dropped=\(stats.map(\.intValue))")
            }
        }
        var passed = 0
        let phases = ProcessInfo.processInfo.arguments.contains("-PlayingFirst") ? [false, true] : [true, false]
        for paused in phases {
            await setPaused(paused)
            for _ in 0..<40 {
                try await Task.sleep(for: .milliseconds(250))
                if let state = await sample(), state.ready, state.paused == paused { break }
            }
            for index in 0..<10 {
                let delta = index.isMultiple(of: 2) ? 10.0 : -10.0
                guard let before = await sample(), before.ready, before.paused == paused,
                      before.time + delta > 0 else {
                    report("Unstable clock or pause state. Test incomplete after \(passed) passes")
                    return
                }
                let start = now
                await skip(delta)
                var check = ReplaySeekMeasurement(start: before.time, delta: delta, paused: paused)
                var ok = false
                repeat {
                    try await Task.sleep(for: .milliseconds(150))
                    let after = await sample()
                    ok = check.settled(time: after?.ready == true ? after?.time : nil,
                                       elapsed: now - start, paused: after?.paused ?? paused)
                } while !ok && now - start < ReplaySeekMeasurement.deadline
                if ok { passed += 1 }
                report("\(paused ? "paused" : "playing") \(Int(delta)) " +
                       String(format: "error=%.2fs elapsed=%.2fs ", check.error, now - start) + (ok ? "pass" : "fail"))
                try await Task.sleep(for: .milliseconds(500))
            }
        }
        report("Verified \(passed)/20 skips")
    }
}
#endif
