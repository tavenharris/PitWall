# PitWall (PitWallSpatial)

A visionOS spatial racing telemetry, timing, and multi-stream broadcast companion built with SwiftUI, RealityKit, and Swift 6.

PitWall launches with a bundled Spa-Francorchamps demo session so the timing tower, 3D tabletop circuit, and replay telemetry are immediately available, and supports live/historical session data via OpenF1, circuit geometry via MultiViewer, and synchronized F1 TV World Feed & driver onboard video windows.

## Features

- **PitWall Race Hub**: Primary window featuring the live timing tower, race control banner, session picker, and sync controls.
- **3D Volumetric Tabletop Circuit**: Interactive RealityKit tabletop track volume (`Sources/SpatialTrack`) with real-time car markers and circuit-fitted geometry.
- **Synchronized Video Feeds**:
  - **World Feed (Master Clock)**: `WKWebView` / Shaka Player broadcast window (`Sources/VideoPlayer`) that drives telemetry synchronization across companion windows.
  - **Driver Onboards & Custom Streams**: Multi-window follower feeds synchronized to the master race clock.
- **Driver Telemetry Inspector**: Dedicated window for inspecting an individual driver's live/replayed telemetry.
- **Standalone Strategy & Telemetry Graphs**: Openable graph windows (`RaceGraphKind`) for:
  - **Circle of Doom** (pit-stop rejoin radar)
  - **Race Trace**
  - **Positions**
  - **Tyre Strategy**
  - **Telemetry**

## Architecture

The codebase is split into a cross-platform Swift Package (`PitWallSpatialCore` in `Package.swift`) and the visionOS application target (`PitWallSpatial` in `project.yml`):

```text
Sources/
├── Shared/         # PitWallShared: core models, PlaybackSyncCoordinator, TrackCoordinateNormalizer, RaceGraphModels
├── DataEngine/     # PitWallDataEngine: OpenF1 clients, F1TVCatalogClient, MultiViewerCircuitClient, LiveTelemetryStore, TelemetryRingBuffer, RaceGraphBuilder
├── SpatialTrack/   # RealityKit tabletop circuit mesh, car marker entities, and telemetry system
├── UI/             # SwiftUI views (RaceHubView, TimingTowerView, RaceGraphsView, DriverTelemetryInspectorView, SettingsView, etc.)
├── VideoPlayer/    # F1 TV WebView wrapper, Shaka Player replay backend, AVPlayer fallback, and session auth
└── App/            # PitWallSpatialApp entry point, Info.plist, and bundled Resources (SampleRaceData.json, Chakra Petch fonts, Shaka Player)

Tests/
├── DataEngineTests/   # Swift Testing / XCTest suite for data decoding, ring buffer, snapshots, graphs, and normalization
└── VideoPlayerTests/  # Node.js tests for injected WebView playback and Shaka replay scripts

Tools/
└── restore-shaka.sh   # Restores & SHA-512 verifies bundled Shaka Player 5.3.10
```

## Requirements

- **Swift**: 6.0+
- **visionOS App**: Xcode with visionOS SDK (configured for `visionOS 26.0` in `project.yml`)
- **Core Package (`PitWallSpatialCore`)**: macOS 15+ or visionOS 2+
- **Video Player JS Tests**: Node.js (uses `node:test`)
- **Optional**: [XcodeGen](https://github.com/yonaskolb/XcodeGen) if regenerating `PitWallSpatial.xcodeproj` from `project.yml`

## Getting Started

### Running the visionOS App

1. Open `PitWallSpatial.xcodeproj` in Xcode (or run `xcodegen generate` first if you modified `project.yml`).
2. Select the **PitWallSpatial** scheme and an Apple Vision Pro Simulator (or device).
3. Build and run (`Cmd + R`).

### Running Tests

**DataEngine & Shared Swift Tests (macOS):**

```bash
swift test
```

**Video Player JavaScript Tests:**

```bash
node --test Tests/VideoPlayerTests/WebPlayback.test.cjs Tests/VideoPlayerTests/ShakaReplay.test.cjs
```

### Restoring Bundled Shaka Player

If you ever need to re-download and verify the bundled Shaka Player (`5.3.10`) assets in `Sources/App/Resources/`:

```bash
./Tools/restore-shaka.sh
```

## Third-Party Assets

- **Shaka Player** (`Sources/App/Resources/shaka-player.compiled.js`): Licensed under the terms in `Sources/App/Resources/Shaka-LICENSE.txt`.
- **Chakra Petch Font** (`Sources/App/Resources/ChakraPetch-*.ttf`): Licensed under the SIL Open Font License (`Sources/App/Resources/ChakraPetch-OFL.txt`).
