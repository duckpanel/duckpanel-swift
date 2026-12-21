#if BURST_BENCHMARK
  import Foundation
  import Testing

  @testable import Duckpanel

  // swift test -c release -Xswiftc -DBURST_BENCHMARK --filter benchmarkBurst
  @Test func benchmarkBurst() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    var options = DuckpanelOptions(endpoint: URL(string: "http://127.0.0.1:0")!)
    options.storageDirectory = directory
    options.flushAt = 500
    options.captureErrors = false
    let client = Duckpanel.initialize(projectKey: "burst", options: options)
    defer { client.close() }
    let before = client.saveCounts
    let start = DispatchTime.now()
    for _ in 0..<5000 { client.track("burst") }
    let submitted = DispatchTime.now()
    await client.saved()
    let end = DispatchTime.now()
    let after = client.saveCounts
    func milliseconds(_ time: DispatchTime) -> Double {
      Double(time.uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
    }
    print(
      "5000 tracks: submitted in \(milliseconds(submitted)) ms, drained in \(milliseconds(end)) ms")
    print(
      "Storage saves: \(after.calls - before.calls), full writes: \(after.writes - before.writes)")
  }
#endif
