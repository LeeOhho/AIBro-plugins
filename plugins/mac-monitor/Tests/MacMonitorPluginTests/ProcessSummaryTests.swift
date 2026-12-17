import Foundation
import Testing
@testable import MacMonitorCore

@Test("A fresh process revision replaces the entire summary while model state can change between revisions")
func snapshotSummaryMatchesDirectAggregation() {
    var rows: [ProcessSnapshot] = []
    for index in 1...60 {
        let name = index == 1 ? "ollama" : "worker"
        let command = index == 1 ? "/bin/ollama" : "/Applications/Editor\(index % 12).app/Contents/MacOS/worker"
        let cpu = Double(60 - index)
        let rss = UInt64(index * 200)
        rows.append(ProcessSnapshot(pid: Int32(index), name: name, command: command,
                                    cpuPercent: cpu, memoryPercent: Double(index), rssBytes: rss))
    }
    let summary = ProcessSummary(rows)
    for key in ["cpu", "memory"] {
        for limit in [0, 4, 8, 12, 700] {
            #expect(summary.top(sortBy: key, limit: limit) ==
                TelemetryAlgorithms.aggregateProcessesByApp(rows, sortBy: key, limit: limit))
        }
    }
    #expect(summary.footprint == TelemetryAlgorithms.computeAIProcessFootprint(from: rows))
    let models = [LocalAIModelSnapshot(name: "sample", sizeBytes: 10, vramBytes: 8)]
    let live = TelemetryAlgorithms.runtimeDetails(summary.runtimes, ollamaModels: models,
                                                  extraModelsByRuntimeID: [:], ollamaIdleSeconds: 72)
    #expect(live.first?.idleSeconds == 72)
    #expect(live.first?.loadedModels == models)
    #expect(summary.runtimes.first?.loadedModels.isEmpty == true)
    #expect(!ProcessSummary(Array(rows.dropFirst())).hasOllamaRunning)
}
