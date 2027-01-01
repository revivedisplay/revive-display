# Revive Display v0.1 (test build)

A display-only Linux for Intel iMacs: boots straight from a USB stick into monitor mode. Nothing on the iMac's own
drive is touched.

| | v0.1 |
|---|---|
| Base | Debian 13 "trixie", amd64 |
| Boot | the Mac's own boot picker (Option key) → systemd-boot → Revive Display |
| Boot screen | the Revive Display animation (eyes blink, laser draws OS), holds the lit logo until the system is up |
| Screen | "Ready" until an HDMI capture stick is plugged in, then its picture full screen (with its sound) |
| AirPlay | always on: Mac / iPhone / iPad → Screen Mirroring → **iMac (Revive Display)**, incl. "Use as separate display" |
| Audio link | `revive-audiod` runs, for the Mac driver (`software/`) |
| Fan | `mbpfan` |
| Power button | shuts down |
| Test console | **Ctrl+Alt+F2** (USB keyboard): root shell, run `revive-diag`. **Ctrl+Alt+F1** goes back. Test builds only |

## Build (on the Mac)

Needs Docker Desktop running, Python 3 with Pillow, `rsvg-convert` (Homebrew librsvg).
```
cd reviveos
./build.sh
```
Result: `out/revive-os-<version>.img`. Log: `out/build.log` if started that way.

## Put it on a USB stick

1. Open **balenaEtcher**, choose `out/revive-os-<version>.img` (the plain image: Etcher calls its first step "Decompressing" anyway), choose the USB stick or SSD (8 GB or more), Flash.
   (Everything on the stick is erased.)

## Boot it on the iMac

1. Plug the stick into a **rear USB port**, plug in Ethernet (for AirPlay), and a USB keyboard.
2. Power on while holding **Option (⌥)**. Pick **EFI Boot**.
3. The revive animation plays, then the "Ready" screen.
   - Black screen or a garbled picture instead? Power off, boot again holding Option, pick EFI Boot, and
     **hold Space** right after: pick **"Revive Display 0.1 (amdgpu for older Radeon)"**. (Late 2015 27" with R9 M380/M390.)
4. Ctrl+Alt+F2 → `revive-diag`. Take a photo of the screen: it shows the panel mode (we want `5120x2880`), the
   graphics driver, audio devices and the capture stick.
5. Plug the Cam Link / capture stick into a rear USB port with an HDMI source: the picture should replace "Ready".
6. On a Mac on the same network: Control Centre → Screen Mirroring → **iMac (Revive Display)**.
7. To get back to macOS: power off, unplug the stick, power on.

## What to report back

- Did the animation show? Did "Ready" show? At what resolution (`revive-diag`)?
- Capture stick: picture? sound? how laggy?
- AirPlay: found? picture? "Use as separate display" offered?
- Fan: quiet or loud?

## Files

| Path | What |
|---|---|
| `build.sh` | runs on the Mac: boot frames + Ready screen, builder container, image |
| `inside.sh` | runs in the container: `revive-audiod`, root file system (mmdebstrap), boot partition, disk image |
| `builder/Dockerfile` | the build environment (Debian trixie amd64) |
| `packages.txt` | everything installed in the image |
| `plymouth/` | the boot screen theme (frames come from `branding/make_boot_animation.py --plymouth`) |
| `overlay/` | files copied into the image: display session, services, test console, network |
