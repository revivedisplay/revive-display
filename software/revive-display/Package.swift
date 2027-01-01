// swift-tools-version:5.9
// Revive Display: use an iMac running Revive Display (or macOS + Revive Display Receiver) as a display for a Mac,
// over the Thunderbolt cable or the network. No capture stick, no Apple Target Display Mode needed.
//
//   revive-display            on the Mac you work on: adds a display "iMac (Revive Display)" and streams it.
//   revive-display-receiver   on an iMac still running macOS: shows the stream full screen.
//
// Stream: H.264 (Annex B) over TCP port 47810, every frame followed by an access unit delimiter.
// Found with Bonjour as _revivedisplay._tcp.
import PackageDescription

let package = Package(
    name: "ReviveDisplay",
    platforms: [.macOS("12.3")],
    targets: [
        // macOS's virtual-display classes (private, in CoreGraphics; the same ones Sidecar-style apps use).
        .target(name: "CGVirtualDisplayPrivate",
                linkerSettings: [.linkedFramework("CoreGraphics")]),
        .target(name: "ReviveStream"),
        .executableTarget(name: "revive-display",
                          dependencies: ["CGVirtualDisplayPrivate", "ReviveStream"],
                          linkerSettings: [.linkedFramework("ScreenCaptureKit"),
                                           .linkedFramework("VideoToolbox"),
                                           .linkedFramework("AppKit"),
                                           .linkedFramework("NetFS"),
                                           .linkedFramework("SystemExtensions")]),
        // Offline test of the encryption (reviveos/test-tls.sh): the Mac side against the iMac's revive-tls on loopback.
        // Not part of the app.
        .executableTarget(name: "revive-tls-selftest", dependencies: ["ReviveStream"]),
        .executableTarget(name: "revive-display-receiver",
                          dependencies: ["ReviveStream"],
                          linkerSettings: [.linkedFramework("AVFoundation"),
                                           .linkedFramework("AppKit")]),
    ]
)
