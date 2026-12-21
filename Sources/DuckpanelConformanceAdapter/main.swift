import Duckpanel
import Foundation

let hello: [String: Any] = [
  "sdk": SDK.name,
  "version": SDK.version,
  "contract": "1.2",
  "capabilities": [
    "storage", "sync_storage", "gzip", "exceptions", "instances", "await_flush", "dev_environment",
    "device_info", "lifecycle",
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

func options(_ input: Object) -> DuckpanelOptions {
  let env = ProcessInfo.processInfo.environment
  var o = DuckpanelOptions()
  o.rawEndpoint = input["endpoint"]
  o.storageDirectory = URL(
    fileURLWithPath: env["DUCKPANEL_CONFORMANCE_STATE_DIR"]!, isDirectory: true)
  o.logger = warning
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
let client = DuckpanelClient(logger: warning)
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
  case "init": client.initialize(projectKey: args["key"] as? String ?? "", options: options(input))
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
  case "capture_error":
    client.captureError(args["message"] as? String ?? "", context: args["context"] as? Object)
  case "flush", "background", "close": await client.flush()
  case "ttl_days":
    if let time = args["time_ms"] as? Int64, let ttl = TTL(parts: args["ttl"]) {
      value = ttl.days(at: time)
    }
  default:
    send(["id": id, "ok": false, "error": "Unknown command: " + cmd])
    continue
  }
  await client.saved()
  send(["id": id, "ok": true, "value": value])
  if cmd == "close" { break }
}
