// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "agent-transcripts",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "AgentTranscripts", targets: ["AgentTranscripts"]),
    ],
    targets: [
        .target(name: "AgentTranscripts"),
        .testTarget(name: "AgentTranscriptsTests", dependencies: ["AgentTranscripts"]),
    ]
)
