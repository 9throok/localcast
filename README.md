# LocalCast

Cast this Mac's screen and sound to a Chromecast-compatible TV or set-top box (built and
tested against a Jio set-top box, model JMSD200A). It needs no account and no licence, and
nothing leaves your home network.

It speaks the open Cast protocol Chrome uses for "Cast screen": a TLS control channel on
port 8009, then an encrypted RTP stream of H.264 video and Opus audio over UDP.

## Install (no building needed)

1. Download **LocalCast-1.0.zip** from the
   [latest release](https://github.com/9throok/localcast/releases/latest) and double-click
   it. Drag **LocalCast** into your Applications folder.
2. Open LocalCast. The first time, macOS stops it, because the app isn't registered with
   Apple. Click **Done**, then go to **System Settings › Privacy & Security**, scroll down
   to "LocalCast was blocked", click **Open Anyway** and confirm with your password or
   Touch ID. (On macOS 14, right-click the app, choose **Open**, then **Open** again.)
   You only do this once.
3. A TV icon appears in the menu bar. Click it, pick your TV and a mode, and press start.
4. macOS asks for permissions the first time they are needed: click **Allow** for the local
   network, and turn LocalCast on under Screen & System Audio Recording when asked. Then
   quit LocalCast from its menu and open it again.

You need macOS 14.2 or later, and the Mac and the TV on the same Wi-Fi. It runs on Apple
Silicon and Intel Macs. Mirror, Window and 2nd screen need nothing else; Video file also
needs [ffmpeg](https://ffmpeg.org) (`brew install ffmpeg`).

For a sharp picture, set your TV box's own **HDMI resolution** to 1080p in its display
settings; on 480p everything it shows looks soft.

## The menu-bar app

To build it yourself:

```sh
scripts/build-app.sh          # makes build/LocalCast.app (--release: both Mac types, zipped)
open build/LocalCast.app      # a TV icon appears in the menu bar
```

Pick the TV, one of four modes (Mirror, Window, 2nd screen, Video file) and the sound and
quality options, then start. While casting, the menu shows what is on the TV, live frame
rate, bitrate and round trip (or, for a video, its progress with pause and ±10 s / ±1 min
buttons), and the elapsed time. The app runs the `localcast` command inside it (as
`localcast-cli`), shows its output under Details and keeps it in ~/Library/Logs/LocalCast.log.
Drag the app to /Applications to keep it.

macOS asks LocalCast itself for Local Network, Screen Recording and System Audio Recording
the first time each is needed. Sign it with a code-signing certificate from your keychain
(named in `scripts/.sign-identity` or `SIGN_IDENTITY`) and those permissions survive
rebuilds; signed ad hoc, macOS treats every build as a new app and asks again.
`LocalCast --snapshot DIR` draws the menu in sample states to PNG files, for checking the
design.

## Build and run

Requires macOS 14.2 or later and the Xcode command-line tools (`xcode-select --install`).

```sh
swift build
swift test
.build/debug/localcast discover
.build/debug/localcast status               # is the TV idle, or is an app open?
.build/debug/localcast mirror               # show this Mac's screen on the TV; Ctrl-C stops
.build/debug/localcast windows              # list windows that can be cast on their own
.build/debug/localcast mirror --window VLC  # cast one window, with only that app's sound
.build/debug/localcast extend               # make the TV a second screen; drag windows onto it
.build/debug/localcast play ~/Downloads/film.mkv --start 30:00 --audio-lang eng --subtitles
.build/debug/localcast test-pattern         # colour bars and a clock for 60 s; Ctrl-C stops
.build/debug/localcast handshake            # or: --host 192.168.1.20 --verbose
.build/debug/localcast pattern-file --out /tmp/pattern.h264   # check the encoder without a TV
```

- `mirror` shows the main display on the TV, with the Mac's sound, until Ctrl-C. Options:
  `--display N` or `--window TEXT` (one window, chosen by app name, title or id, with only its
  app's sound), `--no-cursor`, `--duration`, `--width`/`--height` (default: the largest
  picture of the display's shape that fits 1920×1080), `--fps`, `--bitrate` (Mbps, default 8),
  `--delay` (ms), `--no-audio`, `--mute-mac` (sound only on the TV), `--audio-bitrate` (kbps),
  `--audio-source tap|screen`, and two encoder experiments, `--high-profile` and `--max-qp N`
  (no visible gain on the Jio box). It prints stats every 2 seconds.
- `extend` makes the TV a second screen, to the right of the main one by default
  (`--position left|right|above|below`), 1280×720 points by default (`--size WxH`,
  `--hidpi` for Retina-style). Drag windows onto it; when it stops, macOS moves them back.
  Same sound and quality options as `mirror`. `screen-check` creates and removes the screen
  without a TV, to check that macOS allows it.
- `play FILE` plays a video at its own quality: the TV fetches it from the Mac and decodes it
  itself, at the file's own resolution. LocalCast repackages the file once with
  ffmpeg (`brew install ffmpeg`) into a streaming MP4 (video copied untouched, sound as stereo
  AAC, text subtitles as WebVTT) and keeps it in ~/Library/Caches/LocalCast (the newest 5
  videos), then serves it to the TV from a small built-in web server. About 80 s for a 1.5-hour
  film the first time; instant after that. Keys while playing: space pauses, ← → jump 10 s,
  ↑ ↓ jump 60 s, q quits. Options: `--start TIME`, `--audio-lang LANG`, `--subtitles [LANG]`,
  `--video copy|h264|hevc` (re-encode, for codecs the TV can't decode; about 9× real time),
  `--container mp4|hls`.
- Quality options for `mirror` and `extend`: `--latency instant|balanced|smooth` (100, 200 or
  400 ms behind live), `--hide-notifications` (banners never reach the TV). The video bitrate
  adapts: it drops by a quarter when packets are lost or the TV falls behind, and climbs back
  after 6 calm seconds, up to `--bitrate`; `--fixed-bitrate` turns that off.
- `test-pattern` streams moving colour bars with a clock and frame counter, and beeps once a
  second as the box flashes white, to check that sound and picture line up; same options.
- `audio-check` captures the Mac's sound for a few seconds and prints its level, without a TV.
- Set `LOCALCAST_DEBUG=1` to log every piece of feedback the TV sends.
- `handshake` opens the TV's mirroring receiver, agrees stream settings, prints what the TV
  accepted, and closes it again.

Starting a cast replaces whatever app is open on the TV.

### Permissions

`mirror` needs Screen Recording permission. A tool run from a terminal uses the terminal's:
turn it on under System Settings › Privacy & Security › Screen & System Audio Recording, then
quit and reopen the terminal.

Sound comes from a Core Audio system audio tap (macOS 14.2+), which needs System Audio
Recording permission; macOS asks the first time. The tap sends nothing while the Mac is
quiet, so LocalCast fills those gaps with silence: the TV's player stalls if the sound it
expects stops arriving. In `mirror` and `extend` it carries everything the Mac plays; with
`--window` only that app. `--mute-mac` silences the Mac only while
the tap runs, without changing its mute setting. If the tap can't start, LocalCast falls back
to ScreenCaptureKit's sound (`--audio-source screen`), which in testing missed VLC's sound in
some launches, and mutes the output device instead.

### "Timed out" or "No route to the TV"

macOS only lets an app reach devices on your home network once you allow it. A tool you run
from a terminal is covered by that terminal's permission: allow Terminal, or Visual Studio
Code, under System Settings › Privacy & Security › Local Network. Finding the TV still works
without it, because the system does that part.

## Status

| Step | What | State |
|---|---|---|
| 1 | Find the TV, connect, launch the mirroring receiver, agree stream settings | Done, works with the Jio box |
| 2a | Stream a test pattern (H.264, AES-CTR, RTP/RTCP, resends, key-frame requests) | Done, works with the Jio box |
| 2b | Stream the Mac's screen (ScreenCaptureKit) | Done, works with the Jio box |
| 3 | Send the Mac's sound (Opus), optionally mute the Mac | Done, works with the Jio box |
| A1 | Cast one window, with only its app's sound | Done, works with the Jio box |
| A2 | TV as a second screen (a virtual display) | Done, works with the Jio box |
| A3 | Video files at full quality: the TV fetches the file from the Mac and decodes it itself | Done, works with the Jio box (10-bit HEVC copied untouched) |
| B1 | Sharper mirroring: send 1080p, not the 720×480 the box reports | Done: readable text once the box's HDMI output is 1080p |
| B2 | Adaptive bitrate | Done (on by default in every cast) |
| B3 | Latency presets (Instant / Balanced / Smooth) and hiding notifications from the TV | Done |
| C | Menu-bar app: TV list, mode, quality, start and stop, playback controls | Done, tested with the Jio box |

Known issues:

- Sound sometimes stalls for the first seconds of a cast when the TV is switching from
  another app; it has recovered on its own so far.

If a run crashes while the Mac's speakers are muted, the next run of any LocalCast command
unmutes them.

## Things the Jio box insists on

- Audio and video must come from one UDP socket: it ignores packets from a second address.
- RTP timestamps must start near zero for both streams, on one clock. With random starting
  values (as plain RTP suggests) it plays 200 ms of sound and then stalls.
- It drops a frame's first packet until it has had a Sender Report, so one goes out first.

- It reports a 720×480 screen whatever its HDMI output is, and it accepts and shows a
  1920×1080 picture anyway, so LocalCast ignores the report. The sharpness limit is the box's
  own **HDMI resolution** setting: on 480p (as it was set here) everything it shows, mirrored or
  played, is soft. Set it to 1080p in the box's display settings.
- Its media player rejects HLS with fMP4 segments (even H.264), but plays a plain MP4 over
  HTTP with byte ranges, including 10-bit HEVC.

And macOS 26, for the second screen (`CGVirtualDisplay`, an undocumented API):

- A screen declared with a TV's physical size (885×498 mm, 40") stays offline; a 27-inch
  monitor's size (600 mm wide) comes online at once.
- An identity (product and serial number) that once failed to come online stays refused,
  even after logging out. LocalCast retries with a new serial and remembers the one that works.

## Layout

- `Sources/LocalCastCore/CastMessage.swift`: the Cast message format, with a hand-written protobuf encoder
- `Sources/LocalCastCore/CastChannel.swift`: the TLS connection, heartbeat, and request/reply matching
- `Sources/LocalCastCore/CastDiscovery.swift`: finding TVs with Bonjour
- `Sources/LocalCastCore/MirrorHandshake.swift`: launch, OFFER/ANSWER, capabilities
- `Sources/LocalCastCore/H264Encoder.swift`: VideoToolbox H.264 encoding, Annex B output
- `Sources/LocalCastCore/FrameCrypto.swift`: per-frame AES-128-CTR encryption
- `Sources/LocalCastCore/CastRtp.swift`: RTP packets, Sender Reports, parsing the TV's feedback
- `Sources/LocalCastCore/CastStreamSender.swift`: the shared UDP socket, and one sender per stream (resends, flow control, stats)
- `Sources/LocalCastCore/SystemAudioTap.swift`: capturing the Mac's sound with a Core Audio process tap
- `Sources/LocalCastCore/Audio.swift`: Opus encoding, cutting sound into 10 ms frames, capture timestamps, muting the Mac
- `Sources/LocalCastCore/ScreenSource.swift`: screen capture, and the pipeline that keeps a still screen's stream alive
- `Sources/LocalCastCore/VirtualDisplay.swift` and `Sources/VirtualDisplayShim/`: the TV as a second screen
- `Sources/LocalCastCore/HLSPackager.swift`, `HTTPFileServer.swift`, `MediaSession.swift`: playing video files
- `Sources/LocalCastCore/AdaptiveBitrate.swift`: lowering and raising the bitrate with the network
- `Sources/LocalCastCore/TestPattern.swift`: the test pattern
- `Sources/localcast/main.swift`: the command-line tool
- `Sources/LocalCastApp/`: the menu-bar app; `scripts/build-app.sh` bundles it

## Licence

MIT. See [LICENSE](LICENSE).
