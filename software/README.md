# Revive Display audio link, prototype v0.1

Makes the iMac's speakers and microphones appear on a Mac as one audio device, **"iMac (Revive Display)"**.

| Part | Runs on | What |
|---|---|---|
| `mac-driver/` → `ReviveAudio.driver` | the Mac | Core Audio HAL plug-in (built on libASPL, MIT) |
| `revive-audiod/` → `revive-audiod` | the iMac (Revive Display), or any Mac / Linux box for testing | plays the Mac's audio, sends the mics back (miniaudio) |
| `common/` | both | packet format, ring buffer |

UDP, 48 kHz stereo 16-bit, 5 ms packets. The iMac announces itself every second, so nothing has to be configured.

## Build

```
cd software
cmake -S . -B build -G Ninja
cmake --build build
```
Results: `build/mac-driver/ReviveAudio.driver` and `build/revive-audiod/revive-audiod`.

## Test on one Mac (no iMac needed)

`revive-audiod` plays as "the iMac" on the same Mac's speakers and sends its mic back.

1. Install the driver and restart Core Audio (asks for your password):
   ```
   sudo cp -R build/mac-driver/ReviveAudio.driver /Library/Audio/Plug-Ins/HAL/
   sudo killall coreaudiod
   ```
2. Start the iMac side, pointing at this Mac, using the MacBook's own speakers and mic:
   ```
   build/revive-audiod/revive-audiod --to 127.0.0.1 --playback "MacBook" --capture "MacBook"
   ```
   (Allow microphone access for Terminal when macOS asks.)
3. System Settings → Sound → Output: **iMac (Revive Display)**. Play music: it should come out of the MacBook speakers,
   ~20–30 ms later. The status line shows `speaker packets` counting up.
4. System Settings → Sound → Input: **iMac (Revive Display)**. Speak: the input level should move. `mic packets` counts up.
5. Ctrl-C stops `revive-audiod`.

## Test with two machines

Same as above, but run `revive-audiod` on the second Mac (or a Linux box) without `--to 127.0.0.1`: it broadcasts
its beacon on the local network and the driver on the first Mac finds it. If broadcasts don't get through (e.g. over
a Thunderbolt Bridge), use `--to <first Mac's IP>`.

## Uninstall

```
sudo rm -rf /Library/Audio/Plug-Ins/HAL/ReviveAudio.driver
sudo killall coreaudiod
```

## Known limits of v0.1

- **Possible blocker:** Core Audio runs third-party drivers in a sandboxed helper. Sending UDP works (libASPL's own
  network example does it); receiving the mic audio may be blocked. If the input stays silent while `mic packets`
  counts up, the networking moves into a small helper process that talks to the driver (planned for v0.2 anyway).
- No clock-drift compensation yet: a very rare click when the jitter buffer realigns.
- One iMac per network (the newest beacon wins).
- Ad-hoc signed. For other Macs: `-DCODESIGN_ID="Developer ID Application: Your Name (TEAMID)"`, then
  notarize inside the .pkg.
