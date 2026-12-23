import Foundation
import Testing
@testable import PitWallDataEngine
import PitWallShared

@Suite("F1TVCatalogClient")
struct F1TVCatalogClientTests {
    @Test("Extracts season and archive URIs from MENU and ARCHIVE payloads")
    func extractsMenuAndArchiveLinks() {
        let menuJSON = """
        {
          "resultObj": {
            "containers": [
              { "metadata": { "label": "2026 Season" }, "actions": [{ "uri": "/2.0/R/ENG/WEB_HLS/ALL/PAGE/12343/F1_TV_Pro_Annual/2" }] },
              { "metadata": { "label": "Archive" }, "actions": [{ "uri": "/2.0/R/ENG/WEB_HLS/ALL/PAGE/493/F1_TV_Pro_Annual/2" }] }
            ]
          }
        }
        """.data(using: .utf8)!

        let parsed = F1TVCatalogClient.extractSeasonAndArchiveLinks(from: menuJSON)
        #expect(parsed.seasons[2026] == "/2.0/R/ENG/WEB_HLS/ALL/PAGE/12343/F1_TV_Pro_Annual/2")
        #expect(parsed.archiveURI == "/2.0/R/ENG/WEB_HLS/ALL/PAGE/493/F1_TV_Pro_Annual/2")
    }

    @Test("Matches Belgian Grand Prix meeting and exact 2025 race replay skipping F2/F3/older years")
    func matchesMeetingAndRaceReplay() throws {
        let seasonJSON = """
        {
          "resultObj": {
            "containers": [
              {
                "metadata": { "contentSubtype": "MEETING", "title": "FORMULA 1 PIRELLI GRAND PRIX DU CANADA 2025" },
                "actions": [{ "uri": "/2.0/R/ENG/WEB_HLS/ALL/PAGE/10522/F1_TV_Pro_Annual/2", "href": "/page/10522/canada-2025" }]
              },
              {
                "metadata": { "contentSubtype": "MEETING", "title": "FORMULA 1 MOËT & CHANDON BELGIAN GRAND PRIX 2025" },
                "actions": [{ "uri": "/2.0/R/ENG/WEB_HLS/ALL/PAGE/10516/F1_TV_Pro_Annual/2", "href": "/page/10516/belgian-2025" }]
              }
            ]
          }
        }
        """.data(using: .utf8)!

        let spaMeetingJSON = """
        {
          "resultObj": {
            "containers": [
              {
                "metadata": { "contentSubtype": "REPLAY", "title": "2024 Belgian Grand Prix" },
                "actions": [{ "href": "/detail/1000007906/2024-belgian-grand-prix?action=play", "uri": "" }]
              },
              {
                "metadata": { "contentSubtype": "REPLAY", "title": "2025 Belgian GP - F2 Feature Race" },
                "actions": [{ "href": "/detail/1000009666/2025-belgian-gp-f2-feature-race?action=play", "uri": "" }]
              },
              {
                "metadata": { "contentSubtype": "REPLAY", "title": "2025 Belgian GP - Qualifying" },
                "actions": [{ "href": "/detail/1000009075/2025-belgian-gp-qualifying?action=play", "uri": "" }]
              },
              {
                "metadata": { "contentSubtype": "REPLAY", "title": "2025 Belgian Grand Prix" },
                "actions": [{ "href": "/detail/1000009078/2025-belgian-grand-prix?action=play", "uri": "" }]
              }
            ]
          }
        }
        """.data(using: .utf8)!

        let summary = SessionSummary(
            sessionKey: 999901,
            meetingKey: 1265,
            sessionName: "Race (Demo Replay)",
            sessionType: "Race",
            circuitKey: 7,
            circuitShortName: "Spa-Francorchamps",
            countryName: "Belgium",
            location: "Spa-Francorchamps",
            year: 2025,
            dateStart: Date(),
            dateEnd: Date().addingTimeInterval(120),
            isDemo: true
        )

        let meetings = F1TVCatalogClient.extractMeetingLinks(from: seasonJSON)
        let matchedMeeting = try #require(F1TVCatalogClient.bestMeetingLink(in: meetings, for: summary))
        #expect(matchedMeeting.uri.contains("/PAGE/10516/"))

        let details = F1TVCatalogClient.extractDetailLinks(from: spaMeetingJSON)
        let matchedDetail = try #require(F1TVCatalogClient.bestDetailMatch(in: details, for: summary))
        #expect(matchedDetail.contentId == "1000009078")
        #expect(matchedDetail.url.absoluteString == "https://f1tv.formula1.com/detail/1000009078/2025-belgian-grand-prix?action=play")
    }
}
