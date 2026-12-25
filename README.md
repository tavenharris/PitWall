<p align="center">
  <img src="docs/app-icon.png" width="128" height="128" alt="PitWall App Icon" />
</p>

# PitWall (PitWallSpatial)

A visionOS spatial racing telemetry, timing, and multi-stream broadcast companion built with SwiftUI, RealityKit, and Swift 6.

PitWall uses F1 TV sign-in to access live timing and archived sessions directly from Formula 1. MultiViewer provides circuit geometry. The F1 TV World Feed drives playback across driver onboards and telemetry windows.

> **Disclaimer:** PitWall is an unofficial, fan-built open-source project and is not affiliated with, endorsed by, or connected to Formula One Group, Formula One Management (FOM), or the FIA. It is intended for personal use and requires your own active F1 TV subscription to stream broadcasts.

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
├── DataEngine/     # PitWallDataEngine: F1Archive, F1TimingConnection, F1LiveTiming, F1TVCatalogClient, MultiViewerCircuitClient, LiveTelemetryStore, TelemetryRingBuffer, RaceGraphBuilder
├── SpatialTrack/   # RealityKit tabletop circuit mesh, car marker entities, and telemetry system
├── UI/             # SwiftUI views (RaceHubView, TimingTowerView, RaceGraphsView, DriverTelemetryInspectorView, SettingsView, etc.)
├── VideoPlayer/    # F1 TV WebView wrapper, Shaka Player replay backend, AVPlayer fallback, and session auth
└── App/            # PitWallSpatialApp entry point, Info.plist, and bundled Resources (Chakra Petch fonts, Shaka Player)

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

### Sideloading on Apple Vision Pro

You can build and install PitWall onto your own Apple Vision Pro wirelessly over Wi-Fi (no Developer Strap required):

1. **Pair Vision Pro over Wi-Fi:** On your Vision Pro, go to **Settings > General > Remote Devices**. In Xcode, open **Window > Devices and Simulators**, select your Vision Pro, and enter the pairing code.
2. **Enable Developer Mode:** On your Vision Pro, go to **Settings > Privacy & Security > Developer Mode**, toggle it on, and restart the headset.
3. **Configure Signing in Xcode:**
   - `project.yml` disables code signing by default (`CODE_SIGNING_ALLOWED: "NO"`) and uses `com.pitwallspatial.app` as the bundle identifier.
   - Select the **PitWallSpatial** target in Xcode, open **Signing & Capabilities**, enable **Automatically manage signing**, choose your **Team**, and change the **Bundle Identifier** to a unique value (e.g., `com.<yourname>.pitwallspatial`).
4. **Build & Run (`Cmd + R`)** targeting your paired Apple Vision Pro.

> **Signing expiration limits:**
> - **Free Apple ID (Personal Team):** Builds expire after **7 days** (and are limited to 3 active sideloaded apps per device); rebuild from Xcode to re-sign.
> - **Paid Apple Developer Program ($99/year):** Development-signed builds remain valid for **1 year** without needing to re-sign.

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
