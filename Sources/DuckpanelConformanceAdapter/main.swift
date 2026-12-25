import Duckpanel
import Foundation

#if os(macOS)
  import class AppKit.NSApplication
#endif

let hello: [String: Any] = [
  "sdk": SDK.name,
  "version": SDK.version,
  "contract": "1.3",
  "capabilities": [
    "storage", "sync_storage", "gzip", "exceptions", "instances", "await_flush", "dev_environment",
    "device_info", "lifecycle", "screen_load", "app_start", "frames", "hangs", "network",
    "session_start", "groups", "rage_click",
    "release_on_events",
    "screen_on_events",
    "screenshot", "masking", "logs", "hang_errors", "native_frames", "exit_reasons", "previous_run",
  ],
  "skips": [
    "C-PLAT-5": "The adapter has no host app bundle version.",
    "C-PLAT-9": "Native apps have no page lifecycle.",
    "C-PLAT-11":
      "Uncaught exception hooks require native tests. The adapter can only request manual capture.",
  ],
]
typealias Object = [String: Any]

func send(_ object: Object) {
  var line = try! JSONSerialization.data(withJSONObject: object)
  line.append(0x0A)
  FileHandle.standardOutput.write(line)
}

func warning(_ message: String) {
  send(["warning": message])
}

final class ManualClock: @unchecked Sendable {
  private let lock = NSLock()
  private var now = 0.0
  func read() -> Double { lock.withLock { now } }
  func advance(_ ms: Double) { lock.withLock { now += ms } }
}

final class AttachmentSource: ScreenshotSource, @unchecked Sendable {
  private let lock = NSLock()
  private var picture: Picture?
  private var unavailable = false
  private var lines: [String] = []
  private var noCapture = false

  func update(_ args: Object) {
    lock.withLock {
      lines = args["log"] as? [String] ?? []
      unavailable = args["masking"] as? String == "unavailable"
      picture = nil
      guard let shot = args["screenshot"] as? Object, let format = shot["format"] as? String,
        let bytes = shot["bytes"] as? Int
      else { return }
      let smaller = shot["reencoded_bytes"] as? Int ?? bytes
      picture = Picture(contentType: "image/\(format)") { attempt in
        let size = attempt == 0 ? bytes : smaller
        return size >= 0 ? Data(count: size) : nil
      }
    }
  }

  func mark(_ on: Bool) { lock.withLock { noCapture = on } }
  func blocked(deadline: DispatchTime) -> Bool { lock.withLock { noCapture } }
  func capture(mask: Bool, deadline: DispatchTime) -> Picture? {
    lock.withLock { mask && unavailable ? nil : picture }
  }
  func log() -> [String] { lock.withLock { lines } }
}

func boolean(_ value: Any?) -> Bool? {
  guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
  return n.boolValue
}

let source = AttachmentSource()
let clock = ManualClock()

let stateDirectory = URL(
  fileURLWithPath: ProcessInfo.processInfo.environment["DUCKPANEL_CONFORMANCE_STATE_DIR"]!,
  isDirectory: true)
let exitFile = stateDirectory.appendingPathComponent("last_exit")

func sampleHang(_ client: DuckpanelClient) {
  precondition(Thread.isMainThread)
  let done = DispatchSemaphore(value: 0)
  Task.detached {
    client.sampleMainHang()
    await client.saved()
    done.signal()
  }
  done.wait()
}

@inline(never) func crash(_ pointer: UnsafeMutablePointer<Int>) {
  pointer.pointee = 1
  abort()
}

func options(_ input: Object) -> DuckpanelOptions {
  var o = DuckpanelOptions()
  o.screenshotSource = source
  o.logSource = source.log
  o.attachScreenshot = boolean(input["attach_screenshot"]) == true
  o.attachLogs = boolean(input["attach_logs"]) == true
  o.mask = boolean(input["mask"]) != false
  if input["attach_on"] as? String == "all" { o.attachOn = .all }
  o.noScreenshotOn = input["no_screenshot_on"] as? [String] ?? []
  if input["before_attachment"] as? String == "test" {
    o.beforeAttachment = { info in
      guard info.kind == .log else { return false }
      let fields: Object = [
        "kind": info.kind.rawValue, "screen_name": info.screenName as Any,
        "error_type": info.errorType, "handled": info.handled, "fatal": info.fatal,
        "count": info.lines.count,
      ]
      info.lines = [
        String(decoding: try JSONSerialization.data(withJSONObject: fields), as: UTF8.self)
      ]
      return true
    }
  }
  o.rawEndpoint = input["endpoint"]
  o.storageDirectory = stateDirectory
  o.exitRecordSource = { _, _ in
    guard let record = try? String(contentsOf: exitFile, encoding: .utf8) else { return nil }
    let fields = record.components(separatedBy: "\n")
    let reason = fields[0]
    let time = fields.dropFirst().first.flatMap { Int64($0) }
    switch reason {
    case "anr": return (.anr, time)
    case "oom": return (.oom, time)
    case "oom_probable": return (.oomProbable, time)
    case "exit": return (.exit(reason), time)
    default: return nil
    }
  }
  o.logger = warning
  o.monotonicClock = clock.read
  o.frustration = input["frustration"] as? Bool ?? true
  if let flags = input["performance"] as? Object {
    o.performance = .init(
      appStart: flags["app_start"] as? Bool ?? true,
      screenLoad: flags["screen_load"] as? Bool ?? true,
      hangs: flags["hangs"] as? Bool ?? true,
      frames: flags["frames"] as? Bool ?? true,
      network: flags["network"] as? Bool ?? true)
  }
  if input["network_name"] as? String == "test" {
    o.networkName = { url, _, name in
      if url.contains("/drop/") { return nil }
      return url.contains("/rename/") ? "renamed" : name
    }
  }
  if let n = input["hang_threshold_ms"] as? Int { o.hangThresholdMs = n }
  if let n = input["hang_error_ms"] as? Int { o.hangErrorMs = n }
  if let rate = input["performance_sample_rate"] {
    if let number = rate as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
      o.performanceSampleRate = number.doubleValue
    } else {
      o.performanceSampleRate = .nan
    }
  }
  if let n = input["flush_at"] as? Int { o.flushAt = n }
  if let ms = input["flush_interval_ms"] as? Double { o.flushInterval = ms / 1000 }
  if let n = input["max_queued_events"] as? Int { o.maxQueuedEvents = n }
  if let flag = input["opt_out_by_default"] as? Bool { o.optOutByDefault = flag }
  if let flag = input["capture_errors"] as? Bool { o.captureErrors = flag }
  if let environment = input["environment"] as? String { o.environment = environment }
  o.appVersion = input["app_version"] as? String
  o.release = input["release"] as? String
  o.debugID = input["debug_id"] as? String
  o.updateID = input["update_id"] as? String
  o.ttl = input["ttl"]
  return o
}

send(["hello": hello])
var key = ""
var configuration = DuckpanelOptions()
var client = DuckpanelClient(logger: warning)
while let line = readLine() {
  guard let args = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? Object,
    let id = args["id"], let cmd = args["cmd"] as? String
  else {
    send(["id": NSNull(), "ok": false, "error": "Malformed command"])
    continue
  }
  let props = args["props"] as? Object ?? [:]
  let input = args["options"] as? Object ?? [:]
  var value: Any = NSNull()
  switch cmd {
  case "endpoint":
    if let base = Duckpanel.resolveEndpoint(args["endpoint"], warn: warning) { value = base }
  case "init":
    key = args["key"] as? String ?? ""
    configuration = options(input)
    client.initialize(projectKey: key, options: configuration)
  case "page":
    send(["id": id, "ok": false, "error": "unsupported"])
    continue
  case "click":
    let target = args["target"] as? Object ?? [:]
    let kind = target["kind"] as? String
    let identifier = target["id"] as? String ?? target["test_id"] as? String
    let name = kind == "canvas" ? "UIView" : "UIButton"
    let ignored = kind == "text_field" || args["no_frustration"] as? Bool == true
    client.recordClick(
      x: args["x"] as? Double ?? 0, y: args["y"] as? Double ?? 0,
      viewport: CGSize(width: 2000, height: 1000),
      target: ignored ? nil : name + (identifier.map { "#" + $0 } ?? ""))
  case "clock":
    clock.advance(args["advance_ms"] as? Double ?? 0)
    client.checkDue()
  case "perf_start":
    client.recordAppStart(
      ms: args["duration_ms"] as? Double ?? .nan, kind: args["kind"] as? String ?? "")
  case "perf_screen": client.recordScreenLoad(args["duration_ms"] as? Double ?? .nan)
  case "perf_hang":
    let duration = args["duration_ms"] as? Double ?? .nan
    if configuration.captureErrors && configuration.performance.hangs
      && configuration.hangErrorMs > 0 && duration >= Double(configuration.hangErrorMs)
    {
      sampleHang(client)
    }
    if boolean(args["recovers"]) != false { client.recordHang(duration) }
  case "last_exit":
    do {
      let time = Int64(Date().timeIntervalSince1970 * 1000)
      let reason = args["reason"] as? String ?? ""
      try "\(reason)\n\(time)".write(to: exitFile, atomically: true, encoding: .utf8)
    } catch {
      send(["id": id, "ok": false, "error": error.localizedDescription])
      continue
    }
  case "crash": break
  case "endpoint_name":
    if let name = Duckpanel.endpointName(args["url"] as? String ?? "") { value = name }
  case "perf_calls":
    for call in args["calls"] as? [Object] ?? [] {
      client.recordRequest(
        url: call["url"] as? String ?? "", method: call["method"] as? String ?? "",
        ms: call["duration_ms"] as? Double ?? .nan, status: call["status"] as? Int)
    }
  case "perf_frames":
    for ms in args["durations_ms"] as? [Double] ?? [] { client.recordFrame(ms) }
  case "screen": client.screen(args["name"] as? String ?? "")
  case "route": client.screen(path: args["path"] as? String ?? "")
  case "route_name": value = Duckpanel.routeName(args["route"] as? String ?? "")
  case "time": client.time(args["name"] as? String ?? "")
  case "time_end": client.timeEnd(args["name"] as? String ?? "", properties: props)
  case "group":
    client.group(
      args["type"] as? String ?? "", id: args["group_id"] as? String, rawProperties: args["props"])
  case "track": client.track(args["event"] as? String ?? "", properties: props, ttl: input["ttl"])
  case "identify": client.identify(args["user_id"] as? String ?? "")
  case "set": client.setUserProperties(props)
  case "set_once": client.setOnce(props)
  case "add":
    guard let amounts = props as? [String: Double] else {
      send(["id": id, "ok": false, "error": "Expected numeric increments"])
      continue
    }
    for (key, amount) in amounts { client.increment(key, by: amount) }
  case "register": client.register(props)
  case "reset": client.reset()
  case "opt_out": client.optOut()
  case "opt_in": client.optIn()
  case "has_opted_out": value = await client.hasOptedOut
  case "attachment_source": source.update(args)
  case "mark_no_capture": source.mark(args["on"] as? Bool == true)
  case "capture_error":
    let message = args["message"] as? String ?? ""
    if args["unhandled"] as? Bool == true {
      let exception = NSException(name: .genericException, reason: message)
      NSGetUncaughtExceptionHandler()?(exception)
      client.close()
      client = Duckpanel.initialize(projectKey: key, options: configuration)
    } else {
      client.captureError(message, context: args["context"] as? Object)
    }
  case "background":
    #if os(macOS)
      NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: nil)
    #endif
    await client.flush()
  case "flush", "close": await client.flush()
  case "ttl_days":
    if let time = args["time_ms"] as? Int64, let ttl = TTL(parts: args["ttl"]) {
      value = ttl.days(at: time)
    }
  default:
    send(["id": id, "ok": false, "error": "Unknown command: " + cmd])
    continue
  }
  await client.saved()
  // Expire the previous run's record even when a crash took precedence.
  if cmd == "init" { try? FileManager.default.removeItem(at: exitFile) }
  send(["id": id, "ok": true, "value": value])
  if cmd == "crash" {
    fflush(nil)
    crash(UnsafeMutablePointer(bitPattern: 8)!)
  }
  if cmd == "close" { break }
}
