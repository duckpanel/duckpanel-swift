import Foundation
import Testing

@testable import Duckpanel

@Test func batchAttachmentIDs() {
  let id = UUID()
  var box = Outbox()
  box.rows = [
    WireEvent(snapshot: ["props": ["$attachments": [["id": id.uuidString.lowercased()]]]])
  ]
  box.build(size: 1)
  #expect(box.batches.first?.attachments == [id])
}

private func ids(_ body: Data) throws -> [String] {
  let events = try #require(unpack(body)["events"] as? [Report])
  return events.flatMap {
    (($0["props"] as? Report)?["$attachments"] as? [Report] ?? []).compactMap {
      $0["id"] as? String
    }
  }
}

private func wanted(_ body: Data) -> String {
  let entries = (try? ids(body))?.map { ["id": $0, "token": "ticket"] } ?? []
  return String(
    decoding: try! JSONSerialization.data(withJSONObject: ["attachments": entries]), as: UTF8.self)
}

private func startUploads(
  _ server: Server, count: Int = 1, configure: (inout DuckpanelOptions) -> Void = { _ in }
) -> DuckpanelClient {
  var o = server.options
  o.captureErrors = false
  o.attachOn = .all
  o.attachLogs = true
  o.logSource = { ["sample"] }
  o.flushInterval = 600
  configure(&o)
  let client = Duckpanel.initialize(projectKey: "a+b", options: o)
  for index in 0..<count { client.captureError("example \(index)") }
  #expect(client.heldCount == count)
  return client
}

private func waitUntil(_ seconds: Int = 4, _ condition: () -> Bool) async throws {
  let deadline = ContinuousClock.now + .seconds(seconds)
  while !condition() && ContinuousClock.now < deadline {
    try await Task.sleep(for: .milliseconds(10))
  }
  #expect(condition())
}

@Test(arguments: [[200], [409], [400], [503, 200], [503, 503, 503, 503, 503]])
func uploadResponse(statuses: [Int]) async throws {
  let s = try Server(uploadStatuses: statuses, answer: wanted)
  defer { s.stop() }
  let c = startUploads(s)
  defer { c.close() }
  await c.flush()
  try await waitUntil(23) { c.heldCount == 0 }
  let batch = try #require(s.requests.first)
  let id = try #require(ids(batch).first)
  let puts = s.puts
  #expect(puts.count == statuses.count)
  for put in puts {
    #expect(put.header.hasPrefix("PUT /v1/attachments/\(id)?key=a%2Bb "))
    #expect(put.header.lowercased().contains("authorization: bearer ticket"))
    #expect(put.header.lowercased().contains("content-type: text/plain"))
    #expect(put.body == Attachments.logData(["sample"]))
  }
  if puts.count > 1 { #expect(puts[0].time.duration(to: puts[1].time) >= .milliseconds(800)) }
}

@Test(arguments: ["missing", "unnamed", "empty", "number", "drop", "expired", "malformed"])
func discardedUpload(reason: String) async throws {
  let s = try Server([reason == "drop" ? 400 : 200]) { body in
    switch reason {
    case "missing": return "{}"
    case "unnamed": return #"{"attachments":[]}"#
    case "empty": return wanted(body).replacingOccurrences(of: "ticket", with: "")
    case "number": return wanted(body).replacingOccurrences(of: "\"ticket\"", with: "1")
    case "malformed": return #"{"attachments":false}"#
    default: return wanted(body)
    }
  }
  defer { s.stop() }
  let clock = UploadClock()
  let c = startUploads(s) { $0.clock = { clock.now } }
  defer { c.close() }
  if reason == "expired" { clock.advance() }
  await c.flush()
  #expect(c.heldCount == 0)
  #expect(s.puts.isEmpty)
}

private final class UploadClock: @unchecked Sendable {
  private let lock = NSLock()
  private var ms: Int64 = 0
  var now: Int64 { lock.withLock { ms } }
  func advance() { lock.withLock { ms += 86_400_001 } }
}

@Test func evictedUpload() async throws {
  let s = try Server([0], answer: wanted)
  defer { s.stop() }
  let c = startUploads(s) {
    $0.flushAt = 1
    $0.maxQueuedEvents = 100
  }
  defer { c.close() }
  try await waitUntil { s.requests.count == 1 }
  for _ in 0..<100 { c.track("next") }
  #expect(c.heldCount == 0)
  #expect(s.puts.isEmpty)
}

private func expectOnePendingPut(_ server: Server, within interval: Duration) async throws {
  let deadline = ContinuousClock.now + interval
  while server.puts.count == 1 && ContinuousClock.now < deadline {
    try await Task.sleep(for: .milliseconds(10))
  }
  #expect(server.puts.count == 1)
}

@Test(arguments: [true, false]) func cancelOfflineUpload(reset: Bool) async throws {
  let s = try Server(uploadStatuses: [0], answer: wanted)
  defer { s.stop() }
  let c = startUploads(s, count: 2) { $0.requestTimeout = 0.5 }
  defer { c.close() }
  await c.flush()
  try await waitUntil { !s.puts.isEmpty }
  #expect(c.heldCount == 2)
  if reset { c.reset() } else { c.optOut() }
  #expect(c.heldCount == 0)
  try await expectOnePendingPut(s, within: .seconds(2))
}

@Test func serialUploadsAndIndependentFlush() async throws {
  let s = try Server(uploadStatuses: [0, 200, 200], answer: wanted)
  defer { s.stop() }
  let c = startUploads(s, count: 2) { $0.requestTimeout = 1 }
  defer { c.close() }
  await c.flush()
  try await waitUntil { !s.puts.isEmpty }
  #expect(c.heldCount == 2)
  try await expectOnePendingPut(s, within: .milliseconds(200))
  try await waitUntil(6) { c.heldCount == 0 }
  let puts = s.puts
  try #require(puts.count == 3)
  #expect(puts[0].header.split(separator: " ")[1] == puts[2].header.split(separator: " ")[1])
}
