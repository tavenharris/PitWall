import Foundation
import simd
import Testing
@testable import PitWallDataEngine
import PitWallShared

@Suite("MultiViewer circuit client")
struct MultiViewerCircuitTests {
    @Test("MultiViewer decodes index dictionary and array formats")
    func multiViewerIndexFormats() throws {
        let dictJSON = """
        {
          "7": {"circuitName": "Spa-Francorchamps", "countryName": "Belgium", "location": "Spa", "years": [2024, 2025]},
          "63": {"name": "Circuit de Monaco", "country": "Monaco", "city": "Monte Carlo"}
        }
        """
        let fromDict = try MultiViewerCircuitIndexEntry.decodeIndex(from: Data(dictJSON.utf8))
        #expect(fromDict.count == 2)
        #expect(fromDict[0].circuitKey == 7)
        #expect(fromDict[0].name == "Spa-Francorchamps")
        #expect(fromDict[0].years == [2024, 2025])
        #expect(fromDict[1].circuitKey == 63)
        #expect(fromDict[1].location == "Monte Carlo")

        let arrayJSON = """
        [
          {"circuitKey": 4, "circuitName": "Silverstone", "countryName": "United Kingdom", "location": "Silverstone"}
        ]
        """
        let fromArray = try MultiViewerCircuitIndexEntry.decodeIndex(from: Data(arrayJSON.utf8))
        #expect(fromArray.count == 1)
        #expect(fromArray[0].circuitKey == 4)
        #expect(fromArray[0].name == "Silverstone")
    }

    @Test("MultiViewer caches raw circuit JSON to disk and avoids second network call")
    func multiViewerDiskCache() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PitWallCircuitCacheTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let networkHits = LockedCounter()
        // Closed square loop with 8 points, corners using nested & flat styles, 3 marshal sectors wrapping across 0.
        let circuitJSON = """
        {
          "circuitKey": 7,
          "circuitName": "Spa-Francorchamps",
          "countryName": "Belgium",
          "location": "Spa",
          "rotation": 195.0,
          "x": [0, 100, 200, 200, 200, 100, 0, 0],
          "y": [0, 0, 0, 100, 200, 200, 200, 100],
          "z": [400, 410, 430, 460, 470, 450, 420, 405],
          "corners": [
            {"number": 1, "letter": "A", "trackPosition": {"x": 0, "y": 0}, "angle": 90, "length": 150},
            {"number": 2, "X": 200, "Y": 100, "angle": 180, "length": 200}
          ],
          "marshalSectors": [
            {"number": 1, "trackPosition": {"x": 100, "y": 0}},
            {"number": 2, "X": 200, "Y": 200},
            {"number": 3, "x": 0, "y": 200}
          ]
        }
        """

        let (session, cleanup) = MockURLProtocol.makeSession { request in
            _ = networkHits.increment()
            let res = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (res, Data(circuitJSON.utf8))
        }
        defer { cleanup() }

        let client = MultiViewerCircuitClient(session: session, cacheDirectory: tempDir)
        let first = try await client.fetchCircuit(circuitKey: 7, year: 2025)
        let second = try await client.fetchCircuit(circuitKey: 7, year: 2025)

        #expect(networkHits.value == 1)
        #expect(first == second)
        #expect(first.trackPoints.count == 8)
        #expect(first.rotation == 195.0)
        #expect(first.corners.count == 2)
        #expect(first.corners[0].label == "1A")
        #expect(abs(first.corners[0].position.z - 400) < 1e-4) // inherits track elevation
        #expect(abs(first.corners[1].position.z - 460) < 1e-4)
        #expect(first.marshalSectors.count == 3)

        // Sector 1 starts at idx 1, ends at idx 3 (before sector 2 at idx 4).
        #expect(first.marshalSectors[0].trackStartIndex == 1)
        #expect(first.marshalSectors[0].trackEndIndex == 3)
        // Sector 2 starts at idx 4, ends at idx 5 (before sector 3 at idx 6).
        #expect(first.marshalSectors[1].trackStartIndex == 4)
        #expect(first.marshalSectors[1].trackEndIndex == 5)
        // Sector 3 starts at idx 6 and wraps cleanly around index 0 to end at idx 0!
        #expect(first.marshalSectors[2].trackStartIndex == 6)
        #expect(first.marshalSectors[2].trackEndIndex == 0)
        #expect(first.marshalSectors[2].trackFractionStart > first.marshalSectors[2].trackFractionEnd)

        let cacheURL = await client.cachedCircuitURL(circuitKey: 7, year: 2025)
        #expect(FileManager.default.fileExists(atPath: cacheURL.path))
    }
}
