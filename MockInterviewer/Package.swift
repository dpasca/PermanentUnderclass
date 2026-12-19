// swift-tools-version: 5.10

// Standalone Mock Interviewer. This package deliberately has no dependencies
// and does not reference the parent PermanentUnderclass package, so it builds
// and tests without the PU dependency graph.

import PackageDescription

let package = Package(
    name: "MockInterviewer",
    platforms: [
        .macOS("14.2")
    ],
    products: [
        .executable(name: "mock-interviewer", targets: ["MockInterviewer"]),
        .library(name: "MockInterviewerCore", targets: ["MockInterviewerCore"])
    ],
    targets: [
        .target(
            name: "MockInterviewerCore",
            linkerSettings: [
                .linkedFramework("Security")
            ]
        ),
        .executableTarget(
            name: "MockInterviewer",
            dependencies: ["MockInterviewerCore"],
            linkerSettings: [
                .linkedFramework("AVFAudio"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("SwiftUI")
            ]
        ),
        .testTarget(
            name: "MockInterviewerCoreTests",
            dependencies: ["MockInterviewerCore"],
            resources: [
                .copy("Fixtures")
            ]
        )
    ]
)
