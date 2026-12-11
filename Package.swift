// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "MacMonitor", platforms: [.macOS(.v14)], products: [.library(name: "MonitorCore", targets: ["MonitorCore"]), .executable(name: "MacMonitor", targets: ["MacMonitor"])], targets: [.target(name: "MonitorCore"), .executableTarget(name: "MacMonitor", dependencies: ["MonitorCore"]), .testTarget(name: "MonitorCoreTests", dependencies: ["MonitorCore"])])
