import Foundation

/// Match the venue separately from the season and session type. Both saved URLs
/// and catalog results must identify the selected event.
public struct ReplayIdentity: Sendable {
    private let session: SessionSummary
    private let venues: [String]

    public init(_ session: SessionSummary) {
        self.session = session
        let country = Self.words(session.countryName)
        let location = Self.words(session.location)
        let circuit = Self.words(session.circuitShortName)
        let place = location + " " + circuit
        if country == "united states" || country == "usa" {
            if place.contains("miami") { venues = ["miami"]; return }
            if place.contains("vegas") { venues = ["vegas"]; return }
        }
        if country == "spain", session.year >= 2026,
           place.contains("barcelona") || place.contains("catalunya") {
            venues = ["barcelona", "catalunya"]
            return
        }

        let aliases: [String: [String]] = [
            "australia": ["australian", "australia", "melbourne"],
            "china": ["chinese", "china", "shanghai"],
            "japan": ["japanese", "japan", "suzuka"],
            "bahrain": ["bahrain", "sakhir"],
            "saudi arabia": ["saudi", "jeddah"],
            "united states": ["united states", "austin"],
            "italy": (location.contains("imola") || circuit.contains("imola")) ? ["emilia romagna", "made in italy", "imola"] : ["italiano", "italia", "italian", "monza"],
            "monaco": ["monaco"],
            "spain": ["espana", "spanish", "spain", "madrid"],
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
            "brazil": ["sao paulo", "brazil", "brazilian"],
            "qatar": ["qatar", "lusail", "losail"],
            "united arab emirates": ["abu dhabi", "yas"]
        ]

        venues = aliases[country] ?? [country, location, circuit].filter { !$0.isEmpty }
    }

    private static func words(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .joined(separator: " ")
    }

    public func matchesVenue(_ text: String) -> Bool {
        // Qatar Airways sponsors several other Grands Prix, including Australia.
        let words = " " + Self.words(text).replacingOccurrences(of: "qatar airways", with: "") + " "
        return venues.contains { words.contains(" " + $0 + " ") }
    }

    public func matchesReplay(_ title: String) -> Bool {
        let text = Self.words(title)
        let tokens = Set(text.split(separator: " ").map(String.init))
        guard tokens.contains(String(session.year)), matchesVenue(text),
              tokens.isDisjoint(with: ["f2", "f3", "psc", "supercup", "academy", "highlights", "show", "kids"]) else {
            return false
        }
        let name = session.sessionName.lowercased()
        let sprint = tokens.contains("sprint")
        let qualifying = tokens.contains("qualifying") || tokens.contains("shootout")
        if name.contains("sprint") {
            return sprint && qualifying == (name.contains("qual") || name.contains("shootout"))
        }
        if name.contains("qual") || session.sessionType.lowercased().contains("qual") {
            return qualifying && !sprint
        }
        if name.contains("practice") { return text.contains(name) }
        return text.contains("grand prix") && !sprint && !qualifying && !tokens.contains("practice")
    }

    public func matchesReplayURL(_ url: URL) -> Bool {
        let path = url.pathComponents
        guard url.host?.lowercased() == "f1tv.formula1.com", path.count >= 4,
              path[1] == "detail", Int(path[2]) != nil else { return false }
        return matchesReplay(path[3])
    }
}
