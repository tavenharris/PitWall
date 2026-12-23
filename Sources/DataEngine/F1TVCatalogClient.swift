import Foundation
import PitWallShared

/// Resolves exact F1 TV replay page URLs (`https://f1tv.formula1.com/detail/{contentId}/{slug}?action=play`)
/// from F1 TV's public unauthenticated catalog JSON hierarchy:
/// 1. `/2.0/R/ENG/WEB_HLS/ALL/MENU/F1_TV_Pro_Annual/2` → current season page + Archive page (`493`)
/// 2. Season page → list of Grand Prix `MEETING` bundle pages
/// 3. Meeting page → exact F1 `REPLAY` video URLs (Race, Sprint, Qualifying, Sprint Qualifying, Practice)
///
/// Strictly uses unauthenticated public catalog metadata (no auth or DRM bypass). Caches season and
/// meeting indexes in memory so each year/weekend is fetched only once.
public actor F1TVCatalogClient {
    public struct CatalogMatch: Hashable, Sendable {
        public let contentId: String
        public let title: String
        public let url: URL
        public let score: Int

        public init(contentId: String, title: String, url: URL, score: Int) {
            self.contentId = contentId
            self.title = title
            self.url = url
            self.score = score
        }
    }

    public struct CatalogPageLink: Hashable, Sendable {
        public let title: String
        public let uri: String
        public let href: String
    }

    public struct ChannelStream: Codable, Hashable, Sendable, Identifiable {
        public var id: Int { channelId }
        public let channelId: Int
        public let title: String
        public let type: String // "additional" or "obc"
        public let driverNumber: Int?
        public let driverName: String?
        public let playbackPath: String

        public init(
            channelId: Int,
            title: String,
            type: String,
            driverNumber: Int? = nil,
            driverName: String? = nil,
            playbackPath: String
        ) {
            self.channelId = channelId
            self.title = title
            self.type = type
            self.driverNumber = driverNumber
            self.driverName = driverName
            self.playbackPath = playbackPath
        }
    }

    public struct PlayableStream: Hashable, Sendable {
        public let streamURL: URL
        public let streamType: String
        public let drmType: String?
        public let laURL: URL?
        public let drmToken: String?
        public let certificateURL: URL?

        public init(
            streamURL: URL,
            streamType: String,
            drmType: String? = nil,
            laURL: URL? = nil,
            drmToken: String? = nil,
            certificateURL: URL? = nil
        ) {
            self.streamURL = streamURL
            self.streamType = streamType
            self.drmType = drmType
            self.laURL = laURL
            self.drmToken = drmToken
            self.certificateURL = certificateURL
        }
    }

    public enum PlaybackError: Error, LocalizedError, Sendable {
        case unauthorized
        case invalidURL
        case serverError(statusCode: Int, message: String?)
        case webPlaybackRequired
        case missingStreamURL

        public var errorDescription: String? {
            switch self {
            case .unauthorized:
                "F1 TV session expired or unauthorized. Please sign in again."
            case .invalidURL:
                "Invalid F1 TV playback URL."
            case .serverError(let code, let message):
                if let message, !message.isEmpty {
                    "F1 TV returned HTTP \(code): \(message)"
                } else {
                    "F1 TV returned HTTP \(code)."
                }
            case .webPlaybackRequired:
                "This feed requires the F1 TV web player."
            case .missingStreamURL:
                "F1 TV did not return a playable HLS stream URL."
            }
        }
    }

    private let baseURL = URL(string: "https://f1tv.formula1.com")!
    private let menuURI = "/2.0/R/ENG/WEB_HLS/ALL/MENU/F1_TV_Pro_Annual/2"
    private let fallbackArchiveURI = "/2.0/R/ENG/WEB_HLS/ALL/PAGE/493/F1_TV_Pro_Annual/2"
    private let desktopUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Safari/605.1.15"

    private let session: URLSession
    private var seasonURIsByYear: [Int: String] = [:]
    private var meetingsByYear: [Int: [CatalogPageLink]] = [:]
    private var detailMatchesByMeetingURI: [String: [CatalogPageLink]] = [:]
    private var channelsByContentID: [String: (isEncrypted: Bool, streams: [ChannelStream])] = [:]
    private var dashOnlyContentIDs: Set<String> = []
    private var resolvedCacheBySessionKey: [Int: CatalogMatch] = [:]

    public init(session: URLSession = .shared) {
        self.session = session
    }

    /// Resolves the exact F1 TV replay `/detail/{id}/{slug}?action=play` URL for an OpenF1 session.
    public func resolveRaceURL(for summary: SessionSummary) async -> CatalogMatch? {
        if let cached = resolvedCacheBySessionKey[summary.sessionKey] {
            return cached
        }

        guard let seasonURI = await findSeasonURI(for: summary.year) else {
            return nil
        }

        let meetings: [CatalogPageLink]
        if let cachedMeetings = meetingsByYear[summary.year] {
            meetings = cachedMeetings
        } else {
            guard let data = await fetchJSONData(pathOrURL: seasonURI) else { return nil }
            let parsed = Self.extractMeetingLinks(from: data)
            meetingsByYear[summary.year] = parsed
            meetings = parsed
        }

        guard let meeting = Self.bestMeetingLink(in: meetings, for: summary) else {
            return nil
        }

        let detailLinks: [CatalogPageLink]
        if let cachedDetails = detailMatchesByMeetingURI[meeting.uri] {
            detailLinks = cachedDetails
        } else {
            guard let data = await fetchJSONData(pathOrURL: meeting.uri) else { return nil }
            let parsed = Self.extractDetailLinks(from: data)
            detailMatchesByMeetingURI[meeting.uri] = parsed
            detailLinks = parsed
        }

        guard let match = Self.bestDetailMatch(in: detailLinks, for: summary) else {
            return nil
        }

        resolvedCacheBySessionKey[summary.sessionKey] = match
        return match
    }

    /// Fallback F1 TV archive page URL when a specific race replay cannot be matched.
    public static func archiveFallbackURL(for summary: SessionSummary) -> URL {
        URL(string: "https://f1tv.formula1.com/page/493/archive") ?? PitWallConstants.defaultF1TVURL
    }

    /// Extracts the numeric F1 TV `contentId` from a `/detail/{contentId}/...` URL.
    public static func extractContentID(from url: URL) -> String? {
        extractContentID(from: url.path)
    }

    // MARK: - Direct HLS Channel & Playback Resolution (Native AVPlayer)

    /// Fetches all broadcast and driver onboard `channelId`s for a given F1 TV `contentId`.
    public func fetchChannels(contentId: String) async -> (isEncrypted: Bool, streams: [ChannelStream]) {
        if let cached = channelsByContentID[contentId] {
            return cached
        }
        let path = "/2.0/R/ENG/WEB_HLS/ALL/CONTENT/VIDEO/\(contentId)/F1_TV_Pro_Annual/2"
        guard let data = await fetchJSONData(pathOrURL: path) else {
            return (false, [])
        }
        let parsed = Self.extractChannels(from: data)
        channelsByContentID[contentId] = parsed
        return parsed
    }

    /// Resolves a direct HLS `.m3u8` URL (and optional FairPlay license metadata) using the user's
    /// legitimate F1 TV subscriber `ascendontoken`.
    ///
    /// Iterates HLS-preferring delivery profiles (`BIG_SCREEN_HLS`, `MOBILE_HLS`, `TABLET_HLS`,
    /// `WEB_HLS`) and only accepts an HLS (`.m3u8`) manifest because Apple's `AVPlayer` cannot open
    /// MPEG-DASH (`.mpd`) playlists.
    public func resolvePlayableStream(
        playbackPath: String,
        ascendonToken: String
    ) async throws -> PlayableStream {
        let streams = try await resolveStreams(playbackPath: playbackPath, ascendonToken: ascendonToken, mode: .hlsOnly)
        guard let first = streams.first else { throw PlaybackError.missingStreamURL }
        return first
    }

    #if DEBUG
    /// Keep diagnostic discovery independent of the normal HLS-only cache.
    public func replayProbeStreams(playbackPath: String, ascendonToken: String) async throws -> [PlayableStream] {
        try await resolveStreams(playbackPath: playbackPath, ascendonToken: ascendonToken, mode: .diagnostic)
    }
    #endif

    private enum Resolution { case hlsOnly, automatic, diagnostic }

    public enum ReplaySource: Equatable, Sendable {
        case hls(URL)
        case dash(URL)
    }

    /// Only clear streams are eligible for the app-owned player. Protected streams
    /// continue through the provider's player and normal account flow.
    public static func replaySource(for stream: PlayableStream) -> ReplaySource? {
        guard stream.streamURL.scheme?.lowercased() == "https", stream.streamURL.host != nil,
              stream.laURL == nil, stream.drmToken == nil, stream.certificateURL == nil,
              ["", "clear", "none"].contains(stream.drmType?.lowercased() ?? "") else { return nil }
        let ext = stream.streamURL.pathExtension.lowercased()
        if ext == "mpd" { return .dash(stream.streamURL) }
        if ext == "m3u8" { return .hls(stream.streamURL) }
        if stream.streamType.uppercased().contains("DASH") { return .dash(stream.streamURL) }
        if stream.streamType.uppercased().contains("HLS") { return .hls(stream.streamURL) }
        return nil
    }

    public func resolveReplay(contentId: String, feed: VideoFeedType, token: String) async throws -> ReplaySource? {
        let meta = await fetchChannels(contentId: contentId)
        guard !meta.isEncrypted else { return nil }
        let channel = Self.selectChannel(for: feed, in: meta.streams, contentId: contentId)
        if case .driverOnboard = feed, channel.channelId == 0 { return nil }
        let streams = try await resolveStreams(playbackPath: channel.playbackPath, ascendonToken: token, mode: .automatic)
        return streams.first.flatMap(Self.replaySource)
    }

    private func resolveStreams(playbackPath: String, ascendonToken: String, mode: Resolution) async throws -> [PlayableStream] {
        var candidates: [PlayableStream] = []
        let trimmed = playbackPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let normalizedPath: String
        if let range = trimmed.range(of: "CONTENT/") {
            normalizedPath = String(trimmed[range.lowerBound...])
        } else {
            normalizedPath = trimmed
        }

        // Fail fast if this contentId already proved DASH-only (avoids ~5s probe delay on every onboard window).
        let cacheKey = normalizedPath
        if mode == .hlsOnly && dashOnlyContentIDs.contains(cacheKey) {
            throw PlaybackError.webPlaybackRequired
        }

        // Avoid waiting through four network timeouts before showing the website.
        let profiles = ["BIG_SCREEN_HLS", "MOBILE_HLS", "TABLET_HLS", "WEB_HLS"]
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        var lastError: Error?
        var receivedWebStream = false

        for profile in profiles {
            try Task.checkCancellation()
            let fullPath = "/2.0/R/ENG/\(profile)/ALL/\(normalizedPath)"
            guard let url = URL(string: fullPath, relativeTo: baseURL)?.absoluteURL else {
                lastError = PlaybackError.invalidURL
                continue
            }

            var request = URLRequest(url: url)
            if mode == .automatic {
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                guard remaining > 0 else { break }
                request.timeoutInterval = remaining
            } else {
                request.timeoutInterval = 10
            }
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue(desktopUserAgent, forHTTPHeaderField: "User-Agent")
            request.setValue(ascendonToken, forHTTPHeaderField: "ascendontoken")

            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    lastError = PlaybackError.serverError(statusCode: 0, message: "Invalid HTTP response.")
                    continue
                }
                if http.statusCode == 401 || http.statusCode == 403 {
                    throw PlaybackError.unauthorized
                }
                guard (200...299).contains(http.statusCode) else {
                    let msg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["message"] as? String
                    lastError = PlaybackError.serverError(statusCode: http.statusCode, message: msg)
                    continue
                }
                guard let playable = Self.extractPlayableStream(from: data) else {
                    let msg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["message"] as? String
                    if let msg, msg.localizedCaseInsensitiveContains("entitle") || msg.localizedCaseInsensitiveContains("auth") {
                        throw PlaybackError.unauthorized
                    }
                    lastError = PlaybackError.missingStreamURL
                    continue
                }

                let ext = playable.streamURL.pathExtension.lowercased()
                let pathLower = playable.streamURL.path.lowercased()
                let typeUpper = playable.streamType.uppercased()
                if mode == .automatic {
                    if Self.replaySource(for: playable) != nil { return [playable] }
                    continue
                }
                if mode == .diagnostic {
                    if !candidates.contains(where: { $0.streamType == playable.streamType && $0.drmType == playable.drmType && $0.streamURL.pathExtension == ext }) {
                        candidates.append(playable)
                    }
                    continue
                }
                if ext == "m3u8" || pathLower.contains(".m3u8") || (typeUpper.contains("HLS") && ext != "mpd") {
                    return [playable]
                }
                receivedWebStream = true
            } catch let authErr as PlaybackError {
                if case .unauthorized = authErr { throw authErr }
                lastError = authErr
            } catch {
                lastError = error
            }
        }

        if !candidates.isEmpty { return candidates }
        if receivedWebStream {
            dashOnlyContentIDs.insert(cacheKey)
            throw PlaybackError.webPlaybackRequired
        }
        throw lastError ?? PlaybackError.missingStreamURL
    }

    public static func extractChannels(from data: Data) -> (isEncrypted: Bool, streams: [ChannelStream]) {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let resultObj = root["resultObj"] as? [String: Any],
              let containers = resultObj["containers"] as? [[String: Any]],
              let metadata = containers.first?["metadata"] as? [String: Any] else {
            return (false, [])
        }
        let isEncrypted = (metadata["isEncrypted"] as? Bool) ?? false
        let rawStreams = (metadata["additionalStreams"] as? [[String: Any]]) ?? []
        var streams: [ChannelStream] = []
        streams.reserveCapacity(rawStreams.count)

        for entry in rawStreams {
            guard let channelId = entry["channelId"] as? Int,
                  let playbackPath = entry["playbackUrl"] as? String, !playbackPath.isEmpty else {
                continue
            }
            let title = (entry["title"] as? String) ?? "Channel \(channelId)"
            let type = (entry["type"] as? String) ?? "additional"
            let rawNum = entry["racingNumber"] as? Int ?? (entry["racingNumber"] as? String).flatMap(Int.init)
            let driverNumber = (rawNum ?? 0) > 0 ? rawNum : nil
            let first = (entry["driverFirstName"] as? String) ?? ""
            let last = (entry["driverLastName"] as? String) ?? ""
            let fullName = [first, last].filter { !$0.isEmpty }.joined(separator: " ")
            streams.append(
                ChannelStream(
                    channelId: channelId,
                    title: title,
                    type: type,
                    driverNumber: driverNumber,
                    driverName: fullName.isEmpty ? nil : fullName,
                    playbackPath: playbackPath
                )
            )
        }
        return (isEncrypted, streams)
    }

    public static func extractPlayableStream(from data: Data) -> PlayableStream? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let resultObj = root["resultObj"] as? [String: Any],
              let urlString = resultObj["url"] as? String,
              let streamURL = URL(string: urlString) else {
            return nil
        }
        let streamType = (resultObj["streamType"] as? String) ?? "unknown"
        let drmType = resultObj["drmType"] as? String
        let laURL = (resultObj["laURL"] as? String).flatMap(URL.init(string:))
        let drmToken = resultObj["drmToken"] as? String
        let certURL = (resultObj["certificateURL"] as? String).flatMap(URL.init(string:))
            ?? (resultObj["certUrl"] as? String).flatMap(URL.init(string:))
        return PlayableStream(
            streamURL: streamURL,
            streamType: streamType,
            drmType: drmType,
            laURL: laURL,
            drmToken: drmToken,
            certificateURL: certURL
        )
    }

    /// Selects the exact `ChannelStream` matching a `VideoFeedType` (World Feed or Driver Onboard).
    public static func selectChannel(
        for feedType: VideoFeedType,
        in streams: [ChannelStream],
        contentId: String
    ) -> ChannelStream {
        switch feedType {
        case .mainBroadcast:
            if let intl = streams.first(where: { $0.title.localizedCaseInsensitiveCompare("INTERNATIONAL") == .orderedSame }) {
                return intl
            }
            if let live = streams.first(where: { $0.title.localizedCaseInsensitiveCompare("F1 LIVE") == .orderedSame }) {
                return live
            }
        case .driverOnboard(let driverNumber, let acronym):
            if let exactNum = streams.first(where: { $0.driverNumber == driverNumber }) {
                return exactNum
            }
            if let exactTitle = streams.first(where: { $0.title.localizedCaseInsensitiveCompare(acronym) == .orderedSame }) {
                return exactTitle
            }
        case .timingChannel:
            if let tracker = streams.first(where: { $0.title.localizedCaseInsensitiveCompare("TRACKER") == .orderedSame }) {
                return tracker
            }
        case .customURL:
            break
        }
        return ChannelStream(
            channelId: 0,
            title: "MAIN",
            type: "additional",
            playbackPath: "CONTENT/PLAY?contentId=\(contentId)"
        )
    }

    // MARK: - Season Discovery

    private func findSeasonURI(for year: Int) async -> String? {
        if let cached = seasonURIsByYear[year] {
            return cached
        }

        // 1. Check the live top menu (lists the current season e.g. "2026 Season" and "Archive").
        var archiveURI = fallbackArchiveURI
        if let menuData = await fetchJSONData(pathOrURL: menuURI) {
            let menuLinks = Self.extractSeasonAndArchiveLinks(from: menuData)
            for (y, uri) in menuLinks.seasons {
                seasonURIsByYear[y] = uri
            }
            if let discoveredArchive = menuLinks.archiveURI {
                archiveURI = discoveredArchive
            }
        }

        if let found = seasonURIsByYear[year] {
            return found
        }

        // 2. Check the Archive page (lists 2025, 2024, 2023, 2022, ...).
        if let archiveData = await fetchJSONData(pathOrURL: archiveURI) {
            let archiveLinks = Self.extractSeasonAndArchiveLinks(from: archiveData)
            for (y, uri) in archiveLinks.seasons {
                seasonURIsByYear[y] = uri
            }
        }

        return seasonURIsByYear[year]
    }

    private func fetchJSONData(pathOrURL: String) async -> Data? {
        let url: URL?
        if pathOrURL.hasPrefix("http://") || pathOrURL.hasPrefix("https://") {
            url = URL(string: pathOrURL)
        } else {
            url = URL(string: pathOrURL, relativeTo: baseURL)?.absoluteURL
        }
        guard let url else { return nil }

        var request = URLRequest(url: url)
        request.timeoutInterval = 8.0
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(desktopUserAgent, forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            return data
        } catch {
            return nil
        }
    }

    // MARK: - Pure JSON Parsers (Unit-Testable)

    public static func extractSeasonAndArchiveLinks(from data: Data) -> (seasons: [Int: String], archiveURI: String?) {
        guard let root = try? JSONSerialization.jsonObject(with: data) else {
            return ([:], nil)
        }
        var seasons: [Int: String] = [:]
        var archiveURI: String?

        walkObjects(root) { dict in
            let metadata = dict["metadata"] as? [String: Any]
            let title = ((metadata?["label"] as? String)
                ?? (metadata?["title"] as? String)
                ?? (dict["title"] as? String)
                ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let actions = (dict["actions"] as? [[String: Any]]) ?? []
            guard let uri = actions.compactMap({ $0["uri"] as? String }).first(where: { $0.contains("/PAGE/") }) else {
                return
            }

            if title.localizedCaseInsensitiveCompare("Archive") == .orderedSame {
                archiveURI = uri
            }

            if let year = extractYear(from: title), title.lowercased().contains("season") {
                if seasons[year] == nil {
                    seasons[year] = uri
                }
            }
        }
        return (seasons, archiveURI)
    }

    public static func extractMeetingLinks(from data: Data) -> [CatalogPageLink] {
        guard let root = try? JSONSerialization.jsonObject(with: data) else {
            return []
        }
        var links: [CatalogPageLink] = []
        var seenURIs: Set<String> = []

        walkObjects(root) { dict in
            guard let metadata = dict["metadata"] as? [String: Any] else { return }
            let subtype = ((metadata["contentSubtype"] as? String) ?? "").uppercased()
            guard subtype == "MEETING" else { return }
            let title = ((metadata["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, !title.lowercased().contains("pre-season testing") else { return }
            let actions = (dict["actions"] as? [[String: Any]]) ?? []
            guard let action = actions.first(where: { ($0["uri"] as? String)?.contains("/PAGE/") == true }),
                  let uri = action["uri"] as? String else {
                return
            }
            let href = (action["href"] as? String) ?? ""
            if seenURIs.insert(uri).inserted {
                links.append(CatalogPageLink(title: title, uri: uri, href: href))
            }
        }
        return links
    }

    public static func extractDetailLinks(from data: Data) -> [CatalogPageLink] {
        guard let root = try? JSONSerialization.jsonObject(with: data) else {
            return []
        }
        var links: [CatalogPageLink] = []
        var seenHrefs: Set<String> = []

        walkObjects(root) { dict in
            guard let metadata = dict["metadata"] as? [String: Any] else { return }
            let subtype = ((metadata["contentSubtype"] as? String) ?? "").uppercased()
            // Keep full session replays & live streams (skip highlights, press conferences, shows).
            guard subtype == "REPLAY" || subtype == "LIVE" else { return }
            let title = ((metadata["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return }

            let actions = (dict["actions"] as? [[String: Any]]) ?? []
            let href = actions.compactMap({ $0["href"] as? String }).first(where: { $0.contains("/detail/") })
                ?? ""
            guard !href.isEmpty else { return }

            let uri = (actions.compactMap({ $0["uri"] as? String }).first) ?? ""
            if seenHrefs.insert(href).inserted {
                links.append(CatalogPageLink(title: title, uri: uri, href: href))
            }
        }
        return links
    }

    public static func bestMeetingLink(in meetings: [CatalogPageLink], for summary: SessionSummary) -> CatalogPageLink? {
        let keywords = meetingKeywords(for: summary)
        guard !keywords.isEmpty else { return nil }

        var best: (CatalogPageLink, Int)?
        for meeting in meetings {
            let haystack = normalizeASCII(meeting.title + " " + meeting.href)
            var score = 0
            for kw in keywords {
                if haystack.contains(kw) {
                    score += 3
                }
            }
            if haystack.contains("\(summary.year)") {
                score += 1
            }
            guard score >= 3 else { continue }
            if best == nil || score > best!.1 {
                best = (meeting, score)
            }
        }
        return best?.0
    }

    public static func bestDetailMatch(in details: [CatalogPageLink], for summary: SessionSummary) -> CatalogMatch? {
        let targetName = summary.sessionName.lowercased()
        let targetType = summary.sessionType.lowercased()
        let isSprintQuali = targetName.contains("sprint") && targetName.contains("qual")
        let isSprint = targetName.contains("sprint") && !isSprintQuali
        let isQuali = (targetType.contains("qual") || targetName.contains("qual")) && !isSprintQuali
        let isPractice1 = targetName.contains("practice 1")
        let isPractice2 = targetName.contains("practice 2")
        let isPractice3 = targetName.contains("practice 3")
        let isMainRace = !isSprintQuali && !isSprint && !isQuali && !isPractice1 && !isPractice2 && !isPractice3

        let yearStr = "\(summary.year)"
        var best: CatalogMatch?

        for item in details {
            let lower = normalizeASCII(item.title)
            // Exclude support series (F2, F3, Porsche Supercup, F1 Academy).
            if lower.contains(" f2") || lower.contains("f2 ") || lower.contains("f2:")
                || lower.contains(" f3") || lower.contains("f3 ") || lower.contains("f3:")
                || lower.contains("psc") || lower.contains("supercup") || lower.contains("academy") {
                continue
            }

            var score = 0
            if lower.contains(yearStr) {
                score += 6
            } else {
                // Meeting pages also show past years' replays at the bottom; penalize wrong year heavily!
                score -= 8
            }

            if isSprintQuali {
                if lower.contains("sprint qualifying") || lower.contains("sprint shootout") { score += 10 } else { score -= 6 }
            } else if isSprint {
                if lower.contains("sprint") && !lower.contains("qualifying") && !lower.contains("shootout") { score += 10 } else { score -= 6 }
            } else if isQuali {
                if lower.contains("qualifying") && !lower.contains("sprint") { score += 10 } else { score -= 6 }
            } else if isPractice1 {
                if lower.contains("practice 1") { score += 10 } else { score -= 6 }
            } else if isPractice2 {
                if lower.contains("practice 2") { score += 10 } else { score -= 6 }
            } else if isPractice3 {
                if lower.contains("practice 3") { score += 10 } else { score -= 6 }
            } else if isMainRace {
                if lower.contains("grand prix") && !lower.contains("qualifying") && !lower.contains("sprint") && !lower.contains("practice") {
                    score += 10
                } else {
                    score -= 6
                }
            }

            guard score >= 10, let url = makeAbsoluteDetailURL(from: item.href), let contentId = extractContentID(from: item.href) else {
                continue
            }
            let match = CatalogMatch(contentId: contentId, title: item.title, url: url, score: score)
            if best == nil || match.score > best!.score {
                best = match
            }
        }
        return best
    }

    // MARK: - Helpers

    private static func meetingKeywords(for summary: SessionSummary) -> [String] {
        let country = normalizeASCII(summary.countryName)
        let location = normalizeASCII(summary.location)
        let circuit = normalizeASCII(summary.circuitShortName)

        let aliases: [String: [String]] = [
            "australia": ["australian", "australia", "melbourne"],
            "china": ["chinese", "china", "shanghai"],
            "japan": ["japanese", "japan", "suzuka"],
            "bahrain": ["bahrain", "sakhir"],
            "saudi arabia": ["saudi", "jeddah"],
            "united states": location.contains("miami") ? ["miami"] : (location.contains("vegas") ? ["las vegas", "vegas"] : ["united states", "austin"]),
            "italy": (location.contains("imola") || circuit.contains("imola")) ? ["emilia-romagna", "emilia romagna", "made in italy", "imola"] : ["italiano", "italia", "italian", "monza"],
            "monaco": ["monaco"],
            "spain": ["espana", "spanish", "spain", "barcelona", "madrid"],
            "canada": ["canada", "canadian", "montreal"],
            "austria": ["austrian", "austria", "spielberg"],
            "united kingdom": ["british", "great britain", "silverstone"],
            "great britain": ["british", "great britain", "silverstone"],
            "belgium": ["belgian", "belgium", "spa"],
            "hungary": ["hungarian", "hungary", "budapest"],
            "netherlands": ["dutch", "netherlands", "zandvoort"],
            "azerbaijan": ["azerbaijan", "baku"],
            "singapore": ["singapore"],
            "mexico": ["mexico", "ciudad de mexico"],
            "brazil": ["sao paulo", "brazil"],
            "qatar": ["qatar", "lusail"],
            "united arab emirates": ["abu dhabi", "yas"]
        ]

        if let mapped = aliases[country] {
            return mapped
        }

        var result: [String] = []
        if !country.isEmpty { result.append(country) }
        if !location.isEmpty && location != country { result.append(location) }
        if !circuit.isEmpty && circuit != location { result.append(circuit) }
        return result
    }

    private static func normalizeASCII(_ string: String) -> String {
        string
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()
    }

    private static func extractYear(from text: String) -> Int? {
        let digits = text.split(whereSeparator: { !$0.isNumber })
        return digits.compactMap { Int($0) }.first(where: { (1950...2100).contains($0) })
    }

    private static func extractContentID(from href: String) -> String? {
        let parts = href.split(separator: "/")
        guard let detailIndex = parts.firstIndex(of: "detail"), detailIndex + 1 < parts.count else {
            return nil
        }
        let id = String(parts[detailIndex + 1])
        return id.allSatisfy(\.isNumber) ? id : nil
    }

    private static func makeAbsoluteDetailURL(from href: String) -> URL? {
        if href.hasPrefix("http://") || href.hasPrefix("https://") {
            return URL(string: href)
        }
        return URL(string: href, relativeTo: URL(string: "https://f1tv.formula1.com"))?.absoluteURL
    }

    private static func walkObjects(_ node: Any, visitor: ([String: Any]) -> Void) {
        if let dict = node as? [String: Any] {
            visitor(dict)
            for value in dict.values {
                walkObjects(value, visitor: visitor)
            }
        } else if let array = node as? [Any] {
            for item in array {
                walkObjects(item, visitor: visitor)
            }
        }
    }
}
