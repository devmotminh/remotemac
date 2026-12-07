// swift-tools-version:6.0
import PackageDescription

// FreeRDP is built as static libraries by scripts/build-freerdp.sh into third_party/freerdp.
let freerdpPrefix = Context.environment["FREERDP_PREFIX"] ?? (Context.packageDirectory + "/third_party/freerdp")
// OpenSSL is built from source as static libraries for macOS 14 by the same script into third_party/openssl.
let opensslPrefix = Context.environment["OPENSSL_ROOT"] ?? (Context.packageDirectory + "/third_party/openssl")
// Swift targets that (transitively) import CFreeRDP need the FreeRDP header paths for the clang importer.
let freerdpSwiftHeaders: [SwiftSetting] = [
    .unsafeFlags([
        "-Xcc", "-I", "-Xcc", freerdpPrefix + "/include/freerdp3",
        "-Xcc", "-I", "-Xcc", freerdpPrefix + "/include/winpr3",
    ]),
]

let package = Package(
    name: "RemoteMac",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "RemoteMac", targets: ["RemoteMac"]),
    ],
    targets: [
        // Pure Swift: Mac -> Windows key mapping and the hybrid scancode/Unicode input decision.
        .target(name: "InputEngine"),

        // Connection model, folder tree with inheritance, Keychain, mRemoteNG/.rdp import, encrypted export.
        .target(name: "ConnectionKit"),

        // C shim exposing FreeRDP headers to Swift.
        .target(
            name: "CFreeRDP",
            cSettings: [
                .unsafeFlags([
                    "-I", freerdpPrefix + "/include/freerdp3",
                    "-I", freerdpPrefix + "/include/winpr3",
                ]),
            ],
            linkerSettings: [
                .unsafeFlags([
                    "-L", freerdpPrefix + "/lib",
                    "-L", freerdpPrefix + "/lib/freerdp3",
                    "-L", opensslPrefix + "/lib",
                ]),
                .linkedLibrary("freerdp-client3"),
                .linkedLibrary("freerdp3"),
                .linkedLibrary("winpr3"),
                .linkedLibrary("rdpsnd-common"),
                .linkedLibrary("remdesk-common"),
                .linkedLibrary("ssl"),
                .linkedLibrary("crypto"),
                .linkedLibrary("z"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("Security"),
                .linkedFramework("SystemConfiguration"),
                .linkedFramework("IOKit"),
                .linkedFramework("Foundation"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("AVFAudio"),
                .linkedFramework("Carbon"),
            ]
        ),

        // Swift wrapper around one FreeRDP client instance per session.
        .target(name: "RDPSession", dependencies: ["CFreeRDP", "InputEngine"], swiftSettings: freerdpSwiftHeaders),

        // AppKit application: sidebar tree, session tabs, Metal session view, sheets and settings.
        .executableTarget(
            name: "RemoteMac",
            dependencies: ["InputEngine", "ConnectionKit", "RDPSession"],
            swiftSettings: freerdpSwiftHeaders
        ),

        // End-to-end harness driving the real app and Windows App (CGEvent, ScreenCaptureKit, TIS input sources).
        .executableTarget(
            name: "RemoteMacE2E",
            dependencies: ["ConnectionKit", "RDPSession"],
            swiftSettings: freerdpSwiftHeaders,
            linkerSettings: [.linkedFramework("ScreenCaptureKit"), .linkedFramework("Carbon")]
        ),

        .testTarget(name: "InputEngineTests", dependencies: ["InputEngine"]),
        .testTarget(name: "ConnectionKitTests", dependencies: ["ConnectionKit"], resources: [.copy("Fixtures")]),
        .testTarget(name: "RemoteMacTests", dependencies: ["RemoteMac"], swiftSettings: freerdpSwiftHeaders),
        .testTarget(name: "RDPSessionTests", dependencies: ["RDPSession", "ConnectionKit"], swiftSettings: freerdpSwiftHeaders),
    ],
    swiftLanguageModes: [.v5]
)
