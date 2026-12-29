---
id: lineage/evidence/native-screencapturekit-recording
schema: okf/schemas/v1/lineage.json
type: Lineage
title: WKWebView getDisplayMedia 1x capture and VideoToolbox re-encoding vs native ScreenCaptureKit
description: Measured causes of blurry, distorted screen recordings on Retina/ultrawide displays and the native ScreenCaptureKit + AVAssetWriter + stream-copy MP4 fix, 2026-12-29.
domain: architecture
tags:
  - lineage
  - evidence
  - recording
  - screencapturekit
  - macos
freshness: "2026-12-29T19:45:00Z"
version: 1.0.0
status: stable
kcc_action: condense
source_file_count: 5
source_root: src-tauri/
trial_matrix:
  wkwebview_window_capture_retina: captured 1354x856 / 1410x856 / 1526x942 (1x logical points instead of 2x Retina) at 1.09-2.22 Mbps VFR (47/1), then re-encoded by h264_videotoolbox with ignored -preset fast and no -q:v
  h264_videotoolbox_6720x1890: failed to open encoder (Apple hardware H.264 caps at 4096px width); 4096x1152 succeeded
  hevc_videotoolbox_6720x1890: succeeded at full 6720x1890 native ultrawide resolution
  native_screencapturekit_mp4: 1920x1080 H.264 High @ 60fps + 48kHz 196kbps AAC, 3.7 MB for 20.1s, saved with zero video re-encoding (-c copy / -c:v copy)
key_findings:
  - WKWebView getDisplayMedia on macOS captures windows at 1x logical points (dropping 75% of pixels on 2x Retina displays), and MediaRecorder capped at 2.5 Mbps produced 1.1-2.2 Mbps VFR streams with smeared UI text.
  - ffmpeg::normalize_args and replace_audio_args passed -preset fast (ignored by h264_videotoolbox) with no -q:v/-b:v and re-encoded every recording a second time, inflating file size with pure generation loss.
  - Apple's hardware H.264 encoder caps width at 4096px (failing on 6720x1890 ultrawides); selecting H.264 High up to 4096x2304 and HEVC above 4K preserves full native pixels on ultrawide displays without encoder failure.
  - AVCaptureSession audio buffers use session.synchronizationClock (CoreAudio device clock) while ScreenCaptureKit video buffers use CMClockGetHostTimeClock(); converting audio PTS with CMSyncConvertTime keeps built-in, USB, and Bluetooth mics locked in sync.
  - RegionSelector used object-fit fill inside the 900x640 window, squashing 32:9 ultrawide screenshots ~2.5x horizontally; switching to aspect-preserving letterboxing (computeContainedImageRect) fixes selection coordinates and preview geometry.
sources:
  - id: swift-recorder
    resource: src-tauri/native/screen_recorder.swift
    type: local_doc
  - id: rust-bridge
    resource: src-tauri/src/native_recorder.rs
    type: local_doc
  - id: ffmpeg-pipeline
    resource: src-tauri/src/ffmpeg.rs
    type: local_doc
  - id: frontend-recorder
    resource: src/lib/recorder.svelte.ts
    type: local_doc
  - id: region-selector
    resource: src/lib/RegionSelector.svelte
    type: local_doc
generated:
  by: antigravity/gemini
  at: "2026-12-29T19:45:00Z"
verified: []
relations:
  depends_on: []
  relates_to:
    - architecture/voice-replacement
    - standards/release-signing-notarization
  implements: []
  supersedes: []
  superseded_by: null
  part_of: lineage/evidence
---

# WKWebView getDisplayMedia 1x capture and VideoToolbox re-encoding vs native ScreenCaptureKit

## Synthesis
Real recordings captured in VoiceOver v0.4.0 on a 6720x1890 Retina ultrawide (3360x945 logical @ 2x)
showed blurry, compressed UI text. Probing the saved MP4s and `VoiceOver.log` isolated four compounding
issues:

1. **1x logical resolution capture**: WKWebView `getDisplayMedia` recorded Chrome windows at `1354x856`,
   `1410x856`, and `1526x942` (1x logical points instead of 2x Retina backing pixels), discarding 75% of
   pixels before encoding. With webcam enabled, the canvas compositor also capped output to `1920x1080`,
   crushing a 32:9 ultrawide to `1920x540`.
2. **Low capture bitrate**: `MediaRecorder` was capped at `videoBitsPerSecond: 2_500_000` and produced
   1.09–2.22 Mbps VFR (`47/1`) streams (`1,099 KB` for 3.96 s; `4,568 KB` for 33.6 s).
3. **Second lossy re-encode**: `ffmpeg.rs` always re-encoded with `h264_videotoolbox -preset fast`
   (VideoToolbox ignores `-preset` and had no `-q:v`/`-b:v`), inflating a 1.1 MB capture to 3.0 MB MP4
   while adding generation loss.
4. **Region distortion**: `RegionSelector.svelte` stretched screenshots with `object-fit: fill` inside
   the `900x640` window, and browser region snapshots read `track.getSettings()` before `loadeddata`.

## Resolution
- Added a statically linked Swift module (`src-tauri/native/screen_recorder.swift`, compiled in
  `src-tauri/build.rs` with weak-linked `ScreenCaptureKit`) using `SCContentSharingPicker`,
  `SCStream` (`captureResolution = .best`, `pointPixelScale`), and `AVAssetWriter`.
- Encodes single-pass hardware H.264 High (10–35 Mbps, 60 fps) up to `4096x2304`, and HEVC (15–45 Mbps,
  30 fps) above 4096px width / 2304px height so 6720x1890 ultrawides succeed at native resolution.
- Tags sRGB captures with Rec.709 color properties, converts `AVCaptureSession` mic timestamps to
  `CMClockGetHostTimeClock()` via `CMSyncConvertTime`, emits keepalive frames for static screens, and
  composites the circular mirrored webcam overlay via Metal-backed `CIContext`.
- Updated `ffmpeg.rs` and `pipeline.rs` to stream-copy native `.mp4` inputs (`-c copy` for raw saves,
  `-c:v copy` for voice replacement) and pass explicit `-q:v 68` (VideoToolbox) / `-crf 18` (`libx264`)
  for legacy `.webm` transcodes.
- Fixed `RegionSelector.svelte` to letterbox previews with `computeContainedImageRect` and map selections
  to native source pixel coordinates.
