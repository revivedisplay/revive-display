# Revive Display

Use an iMac as a display for your Mac with software only: no capture stick, no Target Display Mode.

- **`revive-display`** (on the Mac you work on) adds a display called "iMac (Revive Display)" to
  System Settings ▸ Displays. It captures it with ScreenCaptureKit, encodes it with the Mac's hardware
  H.264 encoder (low-latency mode) and sends it to the iMac.
- **Receivers**
  - Revive Display: `revive-display-rx.socket` (port 47810), decoded with GStreamer and shown full screen.
  - An iMac still running macOS: `revive-display-receiver`, which decodes in hardware and shows full screen
    (Esc or ⌘Q quits).

The Mac finds the iMac by Bonjour (`_revivedisplay._tcp`). If there is a Thunderbolt cable, it uses that;
otherwise wired Ethernet; otherwise Wi-Fi. Over the cable, Revive Display is `10.47.0.1` and gives the Mac an
address, so the traffic really goes through the cable.

## Build

```
cd software/revive-display
swift build -c release
```

## Use

1. Boot the iMac with Revive Display 0.2 or newer, or run `revive-display-receiver` on an iMac with macOS.
2. On your Mac:
   ```
   .build/release/revive-display                       # finds the iMac by itself
   .build/release/revive-display --host 10.47.0.1      # straight over the Thunderbolt cable
   .build/release/revive-display --size 3840x2160 --hidpi --mbps 60
   .build/release/revive-display --main                # mirror this Mac's screen instead
   ```
   The first time, allow Screen Recording when macOS asks (System Settings ▸ Privacy & Security).
3. Ctrl-C stops it, and the display disappears.

## Stream format

- H.264 Annex B over TCP port 47810. An iMac with encryption also listens with TLS 1.3 on 47811 (the same stream inside);
  the app uses that one when the iMac offers it and the plain one when it does not (docs/plan-encryption.md).
- SPS/PPS go in front of every key frame, and an access unit delimiter follows every frame. The delimiter
  lets the receiver decode each frame the moment it has arrived.
- A new connection always starts with a key frame. On a still screen, the last frame is repeated every
  second.
- When the link can't keep up, frames are skipped before they are encoded, so nothing piles up.

## Tested

2026-12-12, MacBook Air M2, macOS 15.8, sender and receiver on the same Mac:

- The virtual display appears.
- 2560×1440 and 2940×1912 at 55–57 fps, picture correct.

Not yet tested on the iMac.
