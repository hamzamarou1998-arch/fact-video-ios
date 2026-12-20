# Fact Video iOS

Head-silhouette ("ras") video maker for @stickerat.sot. Original build:
8 own-made head templates, pick a video, place it in the brain circle,
add top/bottom Arabic text (5 bundled fonts), export MP4 720x1280
(or 480x854 fast) with original audio, saved to Photos / share sheet.

- Capacitor 7, bundle `com.moro.factvideo`, v1.0.0
- Native Swift plugin (`FactVideoPlugin.swift`): PHPicker video import,
  AVFoundation frame-by-frame composition (head + circular video + text
  overlay rendered by JS canvas), H.264 + original audio passthrough.
- No ads, no analytics, everything on-device, all templates free.
- Free test: unsigned IPA via GitHub Actions + Sideloadly (7-day expiry).
