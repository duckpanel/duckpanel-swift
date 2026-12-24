import Foundation
import Testing

@testable import Duckpanel

private final class Window: @unchecked Sendable {
  let lock = NSLock()
  var now = 0.0
  let sink: Server
  let client: DuckpanelClient

  init(_ mode: String = "") throws {
    sink = try Server()
    client = DuckpanelClient()
    var options = sink.options
    options.monotonicClock = { [weak self] in self?.lock.withLock { self?.now ?? 0 } ?? 0 }
    if mode == "off" { options.performance = .init(network: false) }
    if mode == "zero" { options.performanceSampleRate = 0 }
    client.initialize(projectKey: "a+b", options: options)
    if mode == "out" { client.optOut() }
  }
  deinit {
    client.close()
    sink.stop()
  }

  func check(_ endpoint: String? = nil, method: String = "GET", failed: Int = 0) async throws {
    client.checkDue()
    lock.withLock { now += 60001 }
    client.checkDue()
    await client.flush()
    let events = try sink.events()
    let json = String(decoding: try JSONSerialization.data(withJSONObject: events), as: UTF8.self)
    for secret in ["s3cret", "secret-body", "u:p", "x=1", "#f", "token=s"] {
      #expect(!json.contains(secret))
    }
    let stats = events.filter { $0["event"] as? String == "$network_stats" }
    guard let endpoint else {
      #expect(stats.isEmpty)
      return
    }
    try #require(stats.count == 1)
    let props = try #require(stats.first?["props"] as? [String: Any])
    #expect(props["$endpoint"] as? String == endpoint)
    #expect(props["$method"] as? String == method)
    #expect(props["$failed"] as? Int == failed)
    let buckets = try #require(props["$buckets"] as? [Int])
    #expect(buckets.count == 16)
    #expect(buckets.reduce(0, +) == 1)
  }
}

extension Server {
  fileprivate var address: String { "127.0.0.1:\(listener.port!.rawValue)" }
}

private func session(_ delegate: URLSessionDelegate? = nil) -> URLSession {
  let config = URLSessionConfiguration.ephemeral
  config.connectionProxyDictionary = [:]
  return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
}

@Test(arguments: [201, 503]) func networkStatus(_ status: Int) async throws {
  let w = try Window()
  let server = try Server([status, status], echo: true)
  defer { server.stop() }
  let s = session()
  defer { s.finishTasksAndInvalidate() }
  let request = URLRequest(url: URL(string: "http://\(server.address)/orders/42?token=s#f")!)
  for delegate in [nil, w.client.networkDelegate] {
    let (body, response) = try await s.data(for: request, delegate: delegate)
    #expect(body == Data("answer".utf8))
    #expect((response as? HTTPURLResponse)?.statusCode == status)
  }
  try await w.check(server.address + "/orders/*", failed: status == 503 ? 1 : 0)
}

@Test func networkPrivacy() async throws {
  let w = try Window()
  let server = try Server(echo: true)
  defer { server.stop() }
  let s = session()
  defer { s.finishTasksAndInvalidate() }
  var request = URLRequest(url: URL(string: "http://u:p@\(server.address)/a/8841?x=1#f")!)
  request.httpMethod = "POST"
  request.httpBody = Data("secret-body".utf8)
  request.setValue("Bearer s3cret", forHTTPHeaderField: "Authorization")
  for delegate in [nil, w.client.networkDelegate] {
    let (body, response) = try await withCheckedThrowingContinuation {
      (continuation: CheckedContinuation<(Data, URLResponse), Error>) in
      let task = s.dataTask(with: request) { data, response, error in
        if let data, let response {
          continuation.resume(returning: (data, response))
        } else {
          continuation.resume(throwing: error ?? URLError(.badServerResponse))
        }
      }
      task.delegate = delegate
      task.resume()
    }
    #expect(body == Data("answer".utf8))
    #expect((response as? HTTPURLResponse)?.statusCode == 200)
  }
  let requests = server.requests
  try #require(requests.count == 2)
  #expect(requests[0] == requests[1])
  try await w.check(server.address + "/a/*", method: "POST")
}

@Test(arguments: ["off", "zero", "out"]) func networkDisabled(_ mode: String) async throws {
  let w = try Window(mode)
  let server = try Server(echo: true)
  defer { server.stop() }
  let s = session()
  defer { s.finishTasksAndInvalidate() }
  let (body, response) = try await s.data(
    for: URLRequest(url: URL(string: "http://\(server.address)/")!),
    delegate: w.client.networkDelegate)
  #expect(body == Data("answer".utf8))
  #expect((response as? HTTPURLResponse)?.statusCode == 200)
  if mode == "out" { w.client.optIn() }
  try await w.check()
}

@Test func networkOwnDelivery() async throws {
  let w = try Window()
  w.client.track("sample")
  await w.client.flush()
  #expect(w.sink.requests.count == 1)
  try await w.check()
}

@Test(arguments: [true, false]) func networkFailure(cancel: Bool) async throws {
  let w = try Window()
  let server = try Server([0, 0], echo: true)
  defer { server.stop() }
  let address = server.address
  if !cancel {
    server.listener.cancel()
    for await _ in server.stopped.stream {}
  }
  let s = session()
  defer { s.finishTasksAndInvalidate() }
  for delegate in [nil, w.client.networkDelegate] {
    let result = AsyncStream.makeStream(of: NSError?.self)
    let task = s.dataTask(with: URL(string: "http://\(address)/failure")!) { _, _, error in
      result.continuation.yield(error as NSError?)
      result.continuation.finish()
    }
    task.delegate = delegate
    task.resume()
    if cancel {
      let count = delegate == nil ? 1 : 2
      try await server.waitForRequests(count, within: .seconds(5))
      task.cancel()
      #expect(server.requests.count == count)
    }
    for await error in result.stream {
      #expect(error?.domain == NSURLErrorDomain)
      #expect(error?.code == (cancel ? NSURLErrorCancelled : NSURLErrorCannotConnectToHost))
    }
  }
  try await w.check(address + "/failure", failed: 1)
}

private final class Callbacks: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  // Accessed only on the session's serial delegate queue.
  private var calls = [String]()
  let result = AsyncStream.makeStream(of: [String].self)

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics
  ) {
    calls.append("metrics")
  }
  func urlSession(
    _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
    completionHandler:
      @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    calls.append("challenge")
    completionHandler(.performDefaultHandling, nil)
  }
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    calls.append("redirect")
    completionHandler(request)
  }
  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    calls.append("data")
  }
  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    result.continuation.yield(calls)
    result.continuation.finish()
  }
}

@Test(arguments: [401, 302]) func networkCallbacks(_ status: Int) async throws {
  let w = try Window()
  func run(_ delegate: URLSessionTaskDelegate?) async throws -> [String] {
    let server = try Server([status], echo: true)
    defer { server.stop() }
    let callbacks = Callbacks()
    let s = session(callbacks)
    defer { s.finishTasksAndInvalidate() }
    let task = s.dataTask(with: URL(string: "http://\(server.address)/start")!)
    task.delegate = delegate
    task.resume()
    for await list in callbacks.result.stream { return list }
    return []
  }
  let baseline = try await run(nil)
  #expect(baseline.contains(status == 401 ? "challenge" : "redirect"))
  #expect(baseline.contains("data"))
  #expect(baseline.filter { $0 == "metrics" }.count == 1)
  let measured = try await run(w.client.networkDelegate)
  #expect(measured == baseline)
}

@Test func networkLifetime() async throws {
  let server = try Server(echo: true)
  defer { server.stop() }
  // Foundation can retain sessions after successful HTTP requests even without a delegate.
  let address = server.address
  server.listener.cancel()
  for await _ in server.stopped.stream {}
  weak var client: DuckpanelClient?
  weak var used: URLSession?
  func run() async throws -> URLSessionTaskDelegate {
    let w = try Window()
    client = w.client
    let s = session()
    used = s
    defer { s.finishTasksAndInvalidate() }
    let delegate = w.client.networkDelegate
    #expect(delegate === w.client.networkDelegate)
    do {
      _ = try await s.data(
        for: URLRequest(url: URL(string: "http://\(address)/")!), delegate: delegate)
      Issue.record("Expected a refused connection")
    } catch let error as URLError {
      #expect(error.code == .cannotConnectToHost)
    }
    try await w.check(address + "/", failed: 1)
    return delegate
  }
  let retained = try await run()
  for _ in 0..<500 {
    if client == nil && used == nil { break }
    try await Task.sleep(for: .milliseconds(10))
  }
  withExtendedLifetime(retained) {
    #expect(client == nil)
    #expect(used == nil)
  }
}
