import Foundation
import Testing
import PitWallShared

@Suite("Race window routing")
struct WindowRoutingTests {
    let vegas = URL(string: "https://f1tv.formula1.com/detail/1000010442/vegas")!
    let miami = URL(string: "https://f1tv.formula1.com/detail/1234567890/miami")!

    func driver(_ number: Int, _ code: String) -> DriverInfo {
        DriverInfo(driverNumber: number, acronym: code, fullName: code, teamColorHex: "FFFFFF")
    }

    @Test func onboardFollowsDriverAcrossRaces() throws {
        let ver = driver(3, "VER")
        let pia = driver(81, "PIA")
        let oldVer = driver(1, "VER")
        let first = try #require(FollowerWindow(.driverOnboard(driver: ver, url: vegas)))
        let second = try #require(FollowerWindow(.driverOnboard(driver: oldVer, url: miami)))
        let other = try #require(FollowerWindow(.driverOnboard(driver: pia, url: miami)))
        #expect(Set([first, second, other]).count == 2)
        #expect(first.resolve(drivers: [pia, oldVer], raceURL: miami) == .driverOnboard(driver: oldVer, url: miami))
        #expect(first.resolve(drivers: [pia], raceURL: miami) == nil)
        #expect(FollowerWindow(.mainBroadcast(url: vegas)) == nil)
    }

    @Test func customStreamsStayIndependentOfRace() {
        let a = VideoFeedConfig(title: "Stream", feedType: .customURL(vegas), url: vegas)
        let b = VideoFeedConfig(title: "Popup", feedType: .customURL(vegas), url: vegas)
        #expect(FollowerWindow(a) == FollowerWindow(b))
        #expect(FollowerWindow(a)?.resolve(drivers: [], raceURL: miami) == a)
    }

    @MainActor @Test func onlyResumeAnAlreadyLoadedRace() {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let sync = PlaybackSyncCoordinator(defaults: defaults)
        let race = SessionSummary(sessionKey: 11420, meetingKey: 1300, sessionName: "Race",
                                  circuitKey: 152, circuitShortName: "Vegas", countryName: "USA",
                                  location: "Las Vegas", year: 2026, dateStart: Date(), dateEnd: Date())
        sync.activeSession = race
        #expect(!sync.canResumeRace(11420, loadedSessionKey: 11420))
        sync.activateRace(race, videoURL: vegas, isDirectVideoURL: true)
        #expect(sync.canResumeRace(11420, loadedSessionKey: 11420))
        #expect(!sync.canResumeRace(11420, loadedSessionKey: 11111))
        #expect(!sync.canResumeRace(11111, loadedSessionKey: 11420))
    }
}
