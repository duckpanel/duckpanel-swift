import Foundation
import Network
import Testing
import zlib

@testable import Duckpanel

final class Server: @unchecked Sendable {
  let queue = DispatchQueue(label: "test")
  let listener: NWListener
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  private var bodies = [Data]()
  private var warnings = [String]()
  var requests: [Data] { queue.sync { bodies } }
  var messages: [String] { queue.sync { warnings } }
  let statuses: [Int]
  let prefix: String
  let stopped = AsyncStream.makeStream(of: Void.self)
  struct Put {
    let header: String
    let body: Data
    let time = ContinuousClock.now
  }
  private var uploads = [Put]()
  var puts: [Put] { queue.sync { uploads } }
  let uploadStatuses: [Int]
  let answer: (Data) -> String
  typealias Route = (String, Data?) -> (Int, String)?
  let route: Route?
  let echo: Bool
  init(
    _ statuses: [Int] = [], prefix: String = "", echo: Bool = false, uploadStatuses: [Int] = [],
    answer: @escaping (Data) -> String = { _ in "" }, route: Route? = nil
  ) throws {
    self.uploadStatuses = uploadStatuses
    self.answer = answer
    self.route = route
    self.echo = echo
    self.statuses = statuses
    self.prefix = prefix
    // Simulator IPv4 requests can receive a foreign HTTP 500 without reaching this listener.
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(
      host: echo ? .ipv4(.loopback) : .ipv6(.loopback), port: .any)
    listener = try NWListener(using: parameters)
    let ready = DispatchSemaphore(value: 0)
    listener.stateUpdateHandler = { [stopped] in
      if case .ready = $0 { ready.signal() }
      if case .cancelled = $0 { stopped.continuation.finish() }
    }
    listener.newConnectionHandler = { [weak self] c in
      guard let self else { return }
      c.start(queue: self.queue)
      self.read(c, Data())
    }
    listener.start(queue: queue)
    guard ready.wait(timeout: .now() + 3) == .success else { throw URLError(.timedOut) }
  }
  func waitForRequests(_ count: Int, within timeout: DispatchTimeInterval) async throws {
    let deadline = DispatchTime.now() + timeout
    while requests.count < count && DispatchTime.now() < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
  }
  func stop() {
    listener.cancel()
    try? FileManager.default.removeItem(at: directory)
  }
  var options: DuckpanelOptions {
    var o = DuckpanelOptions(endpoint: URL(string: "http://[::1]:\(listener.port!.rawValue)")!)
    o.storageDirectory = directory
    o.logger = { [weak self] message in self?.queue.sync { self?.warnings.append(message) } }
    return o
  }
  private func serve(
    _ c: NWConnection, _ header: String, _ bytes: Data, _ length: Int, _ route: @escaping Route
  ) {
    if let (status, reply) = route(header, nil)
      ?? (bytes.count >= length ? route(header, bytes) : nil)
    {
      let response =
        "HTTP/1.1 \(status) Result\r\nRetry-After: 0\r\nContent-Length: \(reply.utf8.count)\r\nConnection: close\r\n\r\n\(reply)"
      c.send(content: Data(response.utf8), completion: .contentProcessed { _ in c.cancel() })
    } else {
      c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
        guard let data else { return }
        self?.serve(c, header, bytes + data, length, route)
      }
    }
  }
  func read(_ c: NWConnection, _ partial: Data) {
    c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
      guard let self, let data else { return }
      let bytes = partial + data
      guard let split = bytes.range(of: Data("\r\n\r\n".utf8)) else { return self.read(c, bytes) }
      let header = String(decoding: bytes[..<split.lowerBound], as: UTF8.self)
      if let route {
        let length = header.lowercased().components(separatedBy: "content-length: ").dropFirst()
          .first?.prefix { $0.isNumber }
        serve(c, header, Data(bytes[split.upperBound...]), Int(length ?? "0") ?? 0, route)
        return
      }
      let put = !echo && header.hasPrefix("PUT ")
      if !echo && !put { #expect(header.hasPrefix("POST \(self.prefix)/v1/batch?key=a%2Bb ")) }
      let length = header.lowercased().components(separatedBy: "content-length: ").dropFirst().last?
        .prefix(
          while: { $0.isNumber })
      let body = Data(bytes[split.upperBound...])
      guard body.count == Int(String(length ?? (echo ? "0" : ""))) else {
        return self.read(c, bytes)
      }
      let status: Int
      if put {
        status = uploads.count < uploadStatuses.count ? uploadStatuses[uploads.count] : 200
        uploads.append(Put(header: header, body: body))
      } else {
        status = self.bodies.count < self.statuses.count ? self.statuses[self.bodies.count] : 200
        self.bodies.append(echo ? bytes : body)
      }
      if status == 0 {
        self.queue.asyncAfter(deadline: .now() + 3) { c.cancel() }
        return
      }
      var extra = ""
      if echo && status == 401 { extra = "WWW-Authenticate: Basic realm=\"test\"\r\n" }
      if (echo || put) && status == 302 { extra = "Location: /next\r\n" }
      let reply = echo ? "answer" : (put ? "" : answer(body))
      c.send(
        content: Data(
          "HTTP/1.1 \(status) Result\r\n\(extra)Content-Length: \(reply.utf8.count)\r\nConnection: close\r\n\r\n\(reply)"
            .utf8),
        completion: .contentProcessed { _ in c.cancel() })
    }
  }
}

func unpack(_ data: Data) throws -> [String: Any] {
  try #require(JSONSerialization.jsonObject(with: gunzip(data)) as? [String: Any])
}

func gunzip(_ data: Data) throws -> Data {
  var stream = z_stream()
  guard inflateInit2_(&stream, 31, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
    throw URLError(.cannotDecodeContentData)
  }
  defer { inflateEnd(&stream) }
  var output = Data(count: 1024 * 1024)
  try data.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
    try output.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
      stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress)
      stream.avail_in = UInt32(input.count)
      stream.next_out = buffer.bindMemory(to: UInt8.self).baseAddress
      stream.avail_out = UInt32(buffer.count)
      guard inflate(&stream, Z_FINISH) == Z_STREAM_END else {
        throw URLError(.cannotDecodeContentData)
      }
    }
  }
  return output.prefix(Int(stream.total_out))
}

@Test func concurrentDelivery() async throws {
  let s = try Server()
  defer { s.stop() }
  let client = Duckpanel.initialize(projectKey: "a+b", options: s.options)
  DispatchQueue.concurrentPerform(iterations: 8) { worker in
    for i in 0..<500 { client.track("\(worker)-\(i)") }
  }
  await client.flush()
  let events = try s.requests.flatMap { try #require(unpack($0)["events"] as? [[String: Any]]) }
  #expect(s.requests.count == 80)
  #expect(events.count == 4000)
  #expect(Set(events.compactMap { $0["event"] as? String }).count == 4000)
}

@Test(arguments: [429, 503, 0, 400]) func retryDelivery(status: Int) async throws {
  let s = try Server([status])
  defer { s.stop() }
  var o = s.options
  o.requestTimeout = 0.25
  let client = Duckpanel.initialize(projectKey: "a+b", options: o)
  client.track("first")
  await client.flush()
  // For 400, observe the entire retry window for an unexpected second request.
  try await s.waitForRequests(2, within: .milliseconds(1500))
  await client.flush()
  #expect(s.requests.count == (status == 400 ? 1 : 2))
  #expect(s.requests.first == s.requests.last)
}

@Test func intervalAndCorruption() async throws {
  let s = try Server()
  defer { s.stop() }
  var o = s.options
  o.flushInterval = 0
  o.flushAt = 501
  o.maxQueuedEvents = 1
  var first: DuckpanelClient? = Duckpanel.initialize(projectKey: "a+b", options: o)
  first?.track("old")
  await first?.flush()
  first = nil
  let file = Outbox.file(directory: s.directory, key: "a+b")
  try Data("{".utf8).write(to: file)
  var clean = s.options
  clean.flushInterval = 1
  let client = Duckpanel.initialize(projectKey: "a+b", options: clean)
  client.track("new")
  try await s.waitForRequests(2, within: .milliseconds(1400))
  #expect(s.requests.count == 2)
  #expect(s.messages.count == 4)
  await client.flush()
}

@Test func restartAndDrops() async throws {
  let s = try Server([503])
  defer { s.stop() }
  var o = s.options
  o.flushAt = 500
  o.maxQueuedEvents = 100
  var client: DuckpanelClient? = Duckpanel.initialize(projectKey: "a+b", options: o)
  for i in 0..<105 { client?.track(String(i)) }
  await client?.flush()
  client = nil
  let next = Duckpanel.initialize(projectKey: "a+b", options: o)
  await next.flush()
  #expect(s.requests.count == 2)
  #expect(s.requests.first == s.requests.last)
  let body = try unpack(#require(s.requests.first))
  #expect((body["sdk"] as? [String: Any])?["dropped"] as? Int == 5)
  #expect((body["events"] as? [[String: Any]])?.first?["event"] as? String == "5")
}

@Test func builtBatchEvictionAndSingleFlight() async throws {
  let s = try Server([0])
  defer { s.stop() }
  var o = s.options
  o.flushAt = 50
  o.maxQueuedEvents = 100
  o.requestTimeout = 0.7
  let client = Duckpanel.initialize(projectKey: "a+b", options: o)
  for i in 0..<150 { client.track(String(i)) }
  await client.saved()
  try await s.waitForRequests(2, within: .milliseconds(150))
  #expect(s.requests.count == 1)
  await client.flush()
  client.track("last")
  await client.flush()
  let counts = try s.requests.prefix(4).map {
    (try unpack($0)["sdk"] as? [String: Any])?["dropped"] as? Int
  }
  #expect(counts == [nil, nil, 50, nil])
}

@Test func recoverUnbuiltRows() async throws {
  let s = try Server()
  defer { s.stop() }
  var o = s.options
  o.ttl = ["days": 10]
  var client: DuckpanelClient? = Duckpanel.initialize(projectKey: "a+b", options: o)
  client?.track("saved", ttl: ["days": 3])
  await client?.saved()
  client = nil
  let restarted = Duckpanel.initialize(projectKey: "a+b", options: s.options)
  await restarted.flush()
  let body = try unpack(#require(s.requests.first))
  #expect((body["events"] as? [[String: Any]])?.first?["ttl_days"] as? Int == 3)
}

private let invalidEndpointWarning =
  "duckpanel: invalid endpoint; expected an http(s) base URL without query or fragment"

@Test func endpointRecovery() async throws {
  let s = try Server(prefix: "/prefix")
  defer { s.stop() }
  var options = s.options
  let base = try #require(options.endpoint?.absoluteString)
  options.endpoint = URL(string: base + "?invalid")!
  let client = Duckpanel.initialize(projectKey: "a+b", options: options)
  client.track("ignored")
  await client.flush()
  #expect(s.requests.isEmpty)
  #expect(s.messages.first == invalidEndpointWarning)
  options.endpoint = URL(string: base + "/prefix///")!
  client.initialize(projectKey: "a+b", options: options)
  client.track("sent")
  await client.flush()
  let events = try s.requests.flatMap { try #require(unpack($0)["events"] as? [[String: Any]]) }
  #expect(events.compactMap { $0["event"] as? String } == ["sent"])
}

@Test func endpointResolution() {
  #expect(Duckpanel.defaultEndpoint == "https://ingest.duckpanel.io")
  var warnings = [String]()
  func resolve(_ input: Any?) -> String? {
    Duckpanel.resolveEndpoint(input) { warnings.append($0) }
  }
  for input: Any? in [nil, NSNull(), "", "   "] {
    #expect(resolve(input) == Duckpanel.defaultEndpoint)
  }
  #expect(resolve("https://ingest.acme.dev") == "https://ingest.acme.dev")
  #expect(resolve("https://ingest.acme.dev///") == "https://ingest.acme.dev")
  #expect(resolve("http://localhost:8090/duckpanel/") == "http://localhost:8090/duckpanel")
  #expect(resolve("https://x.example/a/b///") == "https://x.example/a/b")
  #expect(warnings.isEmpty)
  for input: Any in [
    "ftp://x.example", "x.example", "https://x.example/?a=1", "https://x.example/#f", 42,
    "https:///path",
  ] {
    warnings.removeAll()
    #expect(resolve(input) == nil)
    #expect(warnings == [invalidEndpointWarning])
  }
}
