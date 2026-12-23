# Phase 1 replay findings

**Direct playback works for the 2026 Las Vegas International replay on the visionOS 27.3 simulator.** A PitWall-owned WebKit page loaded the authorized DASH stream using Shaka Player 5.3.10. PitWall issued skips directly to the media element. The F1 TV website was absent from that player.

## What the account returned

The catalog listed 26 channels. The diagnostic selected International and found DASH across the tested delivery profiles. The manifest returned HTTP 200 and contained AVC, HEVC and AAC codec labels. No content protection was signaled for this replay. The test found no HLS candidate for AVPlayer. That leaves native playback untested.

Shaka reported browser support, but the first two page configurations failed during media attachment. The successful configuration used a dedicated HTML document with a reserved HTTPS base URL, a nonpersistent store, Managed Media Source and a direct media source URL. The player received the signed stream URL. It did not receive the F1 TV subscription token.

## Method

Use the [replay probe instructions](ReplayProbe.md) to repeat the comparison. We measured the clock each path exposes to PitWall. The embedded player uses website timing when available. The direct player reports the media element’s position. The website selects its own feed and resume point. This tests the reliability of each control path, not frame alignment between camera angles.

Each trial starts with a minute of playback. Alternate forward and backward ten seconds five times per state. A skip passes if the player stays within one second of the target for at least 0.6 seconds inside a five-second window. While playing, the target advances with wall time, so the reported error includes time lost waiting for the player. Success is independent of the player’s own callback.

## Measurements

| Test | Paused | Playing | Detected stalls during warmup | Startup |
| --- | --- | --- | --- | --- |
| F1 TV page, first attempt | 1/10 | Incomplete | 0 | 10.68 s |
| F1 TV page, playing first | 0/10 | 1/10 | 0 | 7.61 s |
| Shaka, opening minute | 10/10 | 10/10 | 0 | 2.36 s |
| Shaka, starting at 56 minutes | 10/10 | 10/10 | 0 | 2.94 s |

[Individual skip measurements](ReplaySkips.csv) cover the three complete trials. The first embedded attempt stopped when playback did not resume within the initial one-second check. The second trial allowed up to ten seconds for state changes and ran playing skips first.

Startup for Shaka excludes signed URL discovery and manifest inspection. The first direct-only launch took about six seconds from probe start through the first advancing clock sample. Startup is indicative and depends on network and cache state.

All 40 direct skips passed. Paused errors rounded to 0.00 seconds and the largest playing error was 0.66 seconds. The slowest verification took 1.26 seconds including the stability check. Simulator frames from the mid-race test showed the paused picture moving forward and returning to the same scene on rewind. No double jumps were observed.

After one minute mid-race, Shaka reported 1920 × 1080 video, 3,031 decoded frames and zero dropped. WebKit reported one audio track, unmuted. Audio byte counts were unavailable. The viewer confirmed sound during the embedded test. Direct sound output still needs a listening check.

## Recommendation

Proceed with Shaka as a candidate for compatible DASH replays. Keep the embedded player available for other feeds. The result supports testing a second replay and a single onboard before rolling it out. A physical Vision Pro, protected content, simultaneous feeds, live playback and sustained performance over a full race remain unverified. These measurements were taken with the isolated Phase 1 probe. Phase 2 integrates the player into the normal replay windows.
