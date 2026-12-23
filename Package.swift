// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "reaper-af",
    platforms: [.macOS(.v14)],
    targets: [.executableTarget(name: "reaper-af", path: "Sources/ReaperAF")]
)
