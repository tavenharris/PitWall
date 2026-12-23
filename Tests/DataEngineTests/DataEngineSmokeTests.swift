import Testing
@testable import PitWallDataEngine
import PitWallShared

@Test func sharedModuleSmokeCheck() {
    #expect(PitWallDataEngineModule.version == "1.0.0")
}
