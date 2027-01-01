# Revive Display

Revive Display turns an Intel iMac from 2012 to 2020 into a display for a Mac or a PC. It is free and it is never sold.

Website and downloads: https://revivedisplay.com

Known problems and what was fixed: https://revivedisplay.com/issues/

## What is in here

| Folder | What it is |
|---|---|
| `reviveos/` | The system that runs on the iMac. It is built on Debian. Build scripts, the files added to the system, kernel patches and tests. |
| `software/revive-display/` | The Mac app. |
| `software/revive-display-windows/` | The Windows app. |
| `software/revive-os-installer/` | The installer for the iMac, and the menu it adds to macOS on the iMac. |
| `software/mac-driver/`, `software/revive-audiod/` | The iMac's speakers and microphones on the Mac. |
| `software/revive-camera/` | The iMac's camera on the Mac. |
| `software/revive-kms-present/` | Puts the picture on the iMac's panel. |
| `software/revive-input/` | Sends a keyboard and mouse plugged into the iMac to the Mac. |
| `software/revive-thunderbolt-display/` | Work in progress. The iMac as a plain Thunderbolt screen. It is not in the released system yet. |
| `branding/` | Logo, icons and the boot screen. |

## Building

Each build script says at its top what it needs and what it makes. Good places to start are `reviveos/build.sh`,
`software/revive-display/build-app.sh` and `software/revive-os-installer/build-installer.sh`. The two README files in
`reviveos/` and `software/` are older than the code in places.

The Mac builds sign with an Apple Developer ID. Set these before you run them:

- `REVIVE_SIGN_APP` to your Developer ID Application identity
- `REVIVE_SIGN_PKG` to your Developer ID Installer identity
- `REVIVE_NOTARY_PROFILE` to your notarytool keychain profile

The keys that sign the official downloads and updates are not in this repository.

## Found a bug or have a fix?

Open an issue or a pull request here, or write to info@revivedisplay.com. In the apps, Send Logs To Dev sends the logs
that help to find a problem.

## Licence

Free to use, share and change, with credit. Businesses may use it. Not for sale or resale. The full text is in
[LICENSE.md](LICENSE.md): the PolyForm Noncommercial License 1.0.0 with extra permissions.

Parts that come from other projects keep their own licences. The kernel patches in `reviveos/kernel/` are GPL-2.0.

Designed and built by Mike Wolf in Berlin.
