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

    private let baseURL = URL(string: "https://f1tv.formula1.com")!
    private let menuURI = "/2.0/R/ENG/WEB_HLS/ALL/MENU/F1_TV_Pro_Annual/2"
    private let fallbackArchiveURI = "/2.0/R/ENG/WEB_HLS/ALL/PAGE/493/F1_TV_Pro_Annual/2"
    private let desktopUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Safari/605.1.15"

    private let session: URLSession
    private var seasonURIsByYear: [Int: String] = [:]
    private var meetingsByYear: [Int: [CatalogPageLink]] = [:]
    private var detailMatchesByMeetingURI: [String: [CatalogPageLink]] = [:]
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
