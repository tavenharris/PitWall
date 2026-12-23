import Foundation
import Testing
import PitWallShared
@testable import PitWallDataEngine

@Suite("F1 TV race identity")
struct ReplayIdentityTests {
    let qatar = SessionSummary(sessionKey: 11428, meetingKey: 1, sessionName: "Race",
                               circuitKey: 150, circuitShortName: "Lusail", countryName: "Qatar",
                               location: "Lusail", year: 2026, dateStart: Date(), dateEnd: Date())
    let melbourne = URL(string: "https://f1tv.formula1.com/detail/1000010185/2026-australian-grand-prix?action=play")!
    let lusail = URL(string: "https://f1tv.formula1.com/detail/1000010453/2026-qatar-grand-prix?action=play")!

    @Test func sponsorIsNotTheVenue() {
        let events = ["Australian", "Azerbaijan", "Qatar"].map { venue in
            F1TVCatalogClient.CatalogPageLink(title: "FORMULA 1 QATAR AIRWAYS \(venue) GRAND PRIX 2026",
                uri: venue, href: "/page/123/formula-1-qatar-airways-\(venue)-grand-prix-2026")
        }
        #expect(F1TVCatalogClient.bestMeetingLink(in: events, for: qatar)?.uri == "Qatar")
        #expect(F1TVCatalogClient.bestMeetingLink(in: Array(events.dropLast()), for: qatar) == nil)
        let replays = [
            F1TVCatalogClient.CatalogPageLink(title: "2026 Australian Grand Prix", uri: "", href: melbourne.path),
            F1TVCatalogClient.CatalogPageLink(title: "2026 Qatar Grand Prix", uri: "", href: melbourne.path),
            F1TVCatalogClient.CatalogPageLink(title: "2026 Qatar Grand Prix", uri: "", href: lusail.path)
        ]
        #expect(F1TVCatalogClient.bestDetailMatch(in: replays, for: qatar)?.contentId == "1000010453")
        #expect(!ReplayIdentity(qatar).matchesReplay("2025 Qatar Grand Prix"))
        #expect(!ReplayIdentity(qatar).matchesReplay("2026 Qatar GP - Qualifying"))
    }

    @MainActor @Test func staleBookmarkAndLatePlayerUpdate() {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let sync = PlaybackSyncCoordinator(defaults: defaults)
        sync.rememberVideoURL(melbourne, for: qatar.sessionKey)
        #expect(sync.savedVideoURL(for: qatar) == nil)
        sync.activateRace(qatar, videoURL: lusail, isDirectVideoURL: true)
        sync.publishMasterState(elapsedSeconds: 99, isPlaying: true, wallClockTimestamp: nil,
                                currentURL: melbourne, hasActiveVideo: true)
        #expect(!sync.hasMasterSignal)
        #expect(sync.onboardLaunchURL(fallback: melbourne) == lusail)
        #expect(PlaybackSyncCoordinator(defaults: defaults).savedVideoURL(for: qatar) == lusail)
    }
}
