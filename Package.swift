// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "AgentStrip",
    platforms: [.macOS(.v14)],
    targets: [
        // Kept in the tree but not built: Stats/StatsStore (an unfinished second M1). SafeStorage/GrokQuotaProvider (Grok Bot prepaid balance) are built — keep them.
        .target(name: "AgentStripCore", exclude: ["Stats.swift", "StatsStore.swift"]),
        .executableTarget(name: "AgentStrip", dependencies: ["AgentStripCore"]),
        // Small, Foundation-only program the agents run as their hook; it starts fast and never blocks an agent for long.
        .executableTarget(name: "AgentStripHook", dependencies: ["AgentStripCore"]),
        .testTarget(name: "AgentStripCoreTests", dependencies: ["AgentStripCore"]),
    ]
)
