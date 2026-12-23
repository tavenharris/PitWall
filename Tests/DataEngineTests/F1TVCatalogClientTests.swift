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

    @Test("Extracts per-driver onboard channel streams and HLS play result")
    func extractsChannelsAndPlayResult() throws {
        let videoJSON = """
        {
          "resultObj": {
            "containers": [
              {
                "metadata": {
                  "isEncrypted": false,
                  "additionalStreams": [
                    { "type": "additional", "title": "INTERNATIONAL", "channelId": 1025, "racingNumber": 0, "playbackUrl": "CONTENT/PLAY?contentId=1000009078" },
                    { "type": "obc", "title": "HAM", "driverFirstName": "Lewis", "driverLastName": "Hamilton", "channelId": 1012, "racingNumber": 44, "playbackUrl": "CONTENT/PLAY?channelId=1012&contentId=1000009078" }
                  ]
                }
              }
            ]
          }
        }
        """.data(using: .utf8)!

        let parsed = F1TVCatalogClient.extractChannels(from: videoJSON)
        #expect(!parsed.isEncrypted)
        #expect(parsed.streams.count == 2)

        let main = F1TVCatalogClient.selectChannel(for: .mainBroadcast, in: parsed.streams, contentId: "1000009078")
        #expect(main.channelId == 1025)

        let ham = F1TVCatalogClient.selectChannel(for: .driverOnboard(driverNumber: 44, acronym: "HAM"), in: parsed.streams, contentId: "1000009078")
        #expect(ham.channelId == 1012)
        #expect(ham.playbackPath == "CONTENT/PLAY?channelId=1012&contentId=1000009078")

        let playJSON = """
        {
          "resultObj": {
            "url": "https://example.invalid/live/master.m3u8",
            "streamType": "HLS",
            "drmType": "fairplay",
            "laURL": "https://example.invalid/drm/la",
            "drmToken": "tok_123"
          }
        }
        """.data(using: .utf8)!
        let play = try #require(F1TVCatalogClient.extractPlayableStream(from: playJSON))
        #expect(play.streamURL.absoluteString == "https://example.invalid/live/master.m3u8")
        #expect(play.drmType == "fairplay")
        #expect(play.drmToken == "tok_123")
    }

    @Test("DASH is a web playback choice, not a fabricated HTTP error")
    func dashUsesWebPlayback() async throws {
        let (session, cleanup) = MockURLProtocol.makeSession { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let body = #"{"resultObj":{"url":"https://example.com/race.mpd","streamType":"SDR_HD_DASH"}}"#
            return (response, Data(body.utf8))
        }
        defer { cleanup() }
        let client = F1TVCatalogClient(session: session)
        for _ in 0..<2 {
            do {
                _ = try await client.resolvePlayableStream(playbackPath: "CONTENT/123/PLAY", ascendonToken: "test")
                Issue.record("DASH was routed to AVPlayer")
            } catch F1TVCatalogClient.PlaybackError.webPlaybackRequired {
                continue
            }
        }
    }
}
