import Testing
@testable import PitWallDataEngine
import PitWallShared

@Test func sharedModuleSmokeCheck() {
    #expect(PitWallDataEngineModule.version == "1.0.0")
}

@Test func elapsedClockFormatting() {
    #expect(TimingFormatter.formatElapsed(59.99) == "00:59")
    #expect(TimingFormatter.formatElapsed(60) == "01:00")
    #expect(TimingFormatter.formatElapsed(3599) == "59:59")
    #expect(TimingFormatter.formatElapsed(3600) == "1:00:00")
    #expect(TimingFormatter.formatElapsed(65, alwaysShowHours: true) == "0:01:05")
    #expect(TimingFormatter.formatElapsed(-1) == "00:00")
    #expect(TimingFormatter.formatElapsed(.nan) == "00:00")
    #expect(TimingFormatter.formatElapsed(.infinity) == "00:00")
}
