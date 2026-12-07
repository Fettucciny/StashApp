# Playback engine

A self-contained video player core for iOS (and macOS) apps: it plays files Apple's player
can't open (Matroska and others) straight from a path or an http(s) address, with no server
transcoding. Written for StashApp, kept free of anything specific to it so it can be embedded
in another project.

    file / http(s) -- FFmpeg (demux.c) --> video packets -- VideoToolbox --> frames --> Metal
                                       |-> audio, decoded by FFmpeg to PCM --> system audio renderer
                                       \-> text subtitles --> cues

## What it does

- Containers: Matroska/WebM, MP4/MOV, AVI, FLV, ASF/WMV, MPEG-TS/PS.
- Video: H.264 and HEVC (8- and 10-bit) through the device's hardware decoder. The file has to
  carry its codec setup as an avcC/hvcC record (Matroska and MP4 do); other video codecs are
  reported as a failure so the host can fall back to something else.
- HDR: PQ (HDR10) and HLG are decoded to 10-bit frames and tone-mapped to ordinary video by
  `HDRConverter` (shader `hdr_to_sdr`). Dolby Vision profile 5 is not handled.
- Audio: AAC, AC3, E-AC3, DTS, TrueHD/MLP, FLAC, Opus, Vorbis, MP3/MP2, ALAC, PCM, WMA; first
  (best) track, mixed down to 48 kHz stereo.
- Subtitles: text tracks in the file (SRT, ASS/SSA as plain text, WebVTT, MP4 timed text), and
  a parser for separate SRT / WebVTT files. Picture subtitles (PGS, VobSub) are not handled.
- Clock, pause, exact seeking, buffering on a slow network, end of file.

## Files

| File | Role |
|---|---|
| `demux.h`, `demux.c` | C layer over FFmpeg: open, stream info, packets, audio decoding, subtitles |
| `StashApp-Bridging-Header.h` | exposes `demux.h` to Swift (use your project's own bridging header) |
| `VideoDecoder.swift` | VideoToolbox decoder; also the `FrameSource` protocol |
| `DirectEngine.swift` | the engine: reader thread, frame queue, clock, audio, subtitles |
| `HDRConverter.swift`, `EngineShaders.metal` | HDR to SDR pass; plain letterboxed display shader |
| `Subtitles.swift` | cue types, text clean-up, SRT/WebVTT parser, lookup by time |
| `tools/kit/EngineVideoView.swift` | a minimal SwiftUI view that shows the engine's frames |
| `tools/build_ffmpeg.sh` | builds the FFmpeg static libraries for iOS arm64 from ffmpeg.org source |
| `tools/engine_test`, `tools/hdr_test`, `.github/workflows/engine-test.yml` | tests that run on a Mac |

## Embedding it

1. Copy this folder, `tools/kit/EngineVideoView.swift` and `tools/build_ffmpeg.sh`.
2. Run `tools/build_ffmpeg.sh` on a Mac (or in CI, cached): it puts headers and `.a` files in
   `vendor/ffmpeg`. FFmpeg is LGPL here (no GPL parts are enabled).
3. Build settings: bridging header that includes `demux.h`; header search path
   `vendor/ffmpeg/include`; library search path `vendor/ffmpeg/lib`; other linker flags
   `-lavformat -lavcodec -lswresample -lavutil -lz -framework Security -framework CoreFoundation`.
   iOS 17 or later (lower should work back to iOS 15; untested).
4. Plain http needs `NSAllowsArbitraryLoads` (or an exception) in Info.plist; set the audio
   session category to `.playback`.
5. Use it:

```swift
let engine = DirectEngine(url: "https://server/video.mkv", start: 0)   // starts playing

EngineVideoView(source: { engine })          // or pull frames yourself: engine.nextFrame()

engine.setPlaying(false)                     // pause / resume
engine.seek(to: 120)                         // seconds
let state = engine.state                     // time, duration, playing, waiting, ended, failure, detail
let tracks = engine.subtitleTracks           // text tracks in the file
let line = engine.subtitle(track: 0, at: state.time)
engine.close()                               // always, when done
```

`state` is a snapshot: poll it (StashApp does, ten times a second). `failure` is set when the
file can't be played by this engine; nothing is thrown. `nextFrame()` returns BGRA frames for
8-bit video and 10-bit two-plane YCbCr frames for 10-bit video, HDR or not
(`HDRConverter.handles`), which `HDRConverter.convert` turns into BGRA (tone-mapped if HDR).

## Limits worth knowing

- Frames wait decoded in memory (10, or 6 above 2.5 megapixels): about 200 MB for 4K.
- Pause the engine when the app goes to the background (the decoder and Metal stop there).
- One audio track, stereo output, no playback speed control yet.
- Never run on a device as of 2026-12-06: verified by the Mac tests only.
