# Vegas replay compatibility test

This is a Debug-only experiment for the 2026 Las Vegas World Feed, F1 TV content 1000010442. It replaces the Race Hub only when launched with `-PitWallReplayProbe`. Launch normally to return to PitWall. The test uses the existing F1 TV sign-in and can change the replay’s resume position.

## Run in the simulator

Start the Vision Pro simulator and sign in through PitWall’s normal World Feed first. Use an isolated build folder. These commands install a development build over the simulator app while retaining its data.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
build=$(mktemp -d)
xcodebuild -project PitWallSpatial.xcodeproj -scheme PitWallSpatial \
  -configuration Debug -destination 'generic/platform=visionOS Simulator' \
  -derivedDataPath "$build" build
app="$build/Build/Products/Debug-xrsimulator/PitWallSpatial.app"
xcrun simctl install booted "$app"
xcrun simctl launch --terminate-running-process booted com.pitwallspatial.app -PitWallReplayProbe
```

Append `-DirectOnly` to skip the embedded baseline when repeating a direct test. Watch for sound, picture, skipped frames and double jumps. Leave the controls alone during the run. Read only the summary diagnostics with this command.

```sh
xcrun simctl spawn booted log show --last 10m --style compact \
  --predicate 'subsystem == "com.pitwallspatial.app" AND category == "ReplayProbe"'
```

Shaka 5.3.10 and its license ship in the app resources. The optional script `Tools/restore-shaka.sh` fetches the pinned npm distribution and verifies its SHA-512 digest before restoring these two resources. The current project disables signing by default. Use a development team and enable signing locally. Run with the same launch argument and look for ReplayProbe in the device console.

## Interpretation

- The embedded baseline runs the existing F1 TV page and PitWall’s normal skip command. The direct test selects the International channel when available. The page may default to a different broadcast. Compare control behavior rather than absolute race timestamps.
- Each run samples a minute of playback, then alternates ten-second forward and backward commands ten times paused and ten times playing. The first advancing position is a startup indicator. A gap over 1.5 seconds without clock progress counts as a suspected stall.
- A pass requires the right pause state and a ready player within one second of the target, allowing for wall time while playing. The clock must stay in range for 0.6 seconds before the five-second deadline. Buffering and whole-second page labels can affect that measurement. Check the picture and sound separately.
- The direct test uses only a signed media URL. It does not forward subscription headers to the player, acquire new DRM credentials or change browser security settings. Capability checks describe the test web view, not every Apple device. A failed test alone cannot rule out other feeds or other delivery methods.

## Repeat a comparison

Use `-PlayingFirst -MidRace` after `-PitWallReplayProbe` to run the playing tests before pausing, and start the direct DASH player at 56 minutes. The F1 TV website controls its own resume point. Use `-EmbeddedOnly` to test just the website.

The startup measurement starts at page presentation for the embedded player and after authenticated stream discovery and inspection for direct playback. Include the earlier discovery time when evaluating total time to first picture. The Shaka stage numbers represent attach (1), load (2), manifest response (3), manifest loaded (4) and playback (5). A local file and a blank page failed to attach the media source in early experiments. The working version uses an app-owned HTML document with a reserved HTTPS base URL and an isolated, nonpersistent web store. No server runs at that address.
