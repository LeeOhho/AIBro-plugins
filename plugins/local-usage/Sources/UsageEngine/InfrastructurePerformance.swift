import os

/// Static, privacy-safe stage names. Never attach paths, credentials or content.
enum InfrastructurePerformance {
    private static let signposter = OSSignposter(subsystem: "com.aibro.app", category: "DataPerformance")
    static func begin(_ name: StaticString) -> OSSignpostIntervalState {
        signposter.beginInterval(name, id: signposter.makeSignpostID())
    }
    static func end(_ name: StaticString, _ interval: OSSignpostIntervalState) {
        signposter.endInterval(name, interval)
    }
}
