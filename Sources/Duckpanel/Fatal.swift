import ExceptionHook
import Foundation

final class FatalWriter {
  let capture: CrashCapture?
  private let writer: OpaquePointer
  private let descriptor: Int32
  private let sessionOffset: off_t

  // Reuse the outbox's lowercase SHA-256 hex digest of the UTF-8 project key.
  static func path(_ file: URL) -> URL {
    file.deletingPathExtension().appendingPathExtension("fatal")
  }

  init?(_ file: URL, metadata: Report, capture: CrashCapture? = nil) {
    self.capture = capture
    guard var header = try? JSONSerialization.data(withJSONObject: metadata, options: .sortedKeys),
      let session = metadata["$session_id"] as? String,
      let range = header.range(of: Data(session.utf8))
    else { return nil }
    sessionOffset = off_t(range.lowerBound)
    header.append(10)
    let fd = open(
      Self.path(file).path, O_CREAT | O_TRUNC | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { return nil }
    guard header.withUnsafeBytes({ write(fd, $0.baseAddress, $0.count) }) == header.count,
      let handle = DPInstall(
        fd, capture == nil ? nil : afterCrash,
        capture.map { Unmanaged.passUnretained($0).toOpaque() })
    else {
      close(fd)
      return nil
    }
    descriptor = fd
    writer = handle
  }

  deinit { DPRemove(writer) }

  // Session IDs are fixed-width UUIDs. Leave the handler's write offset untouched.
  func updateSession(_ session: String) {
    session.withCString { _ = pwrite(descriptor, $0, 36, sessionOffset) }
  }

  func clear() { DPClear(writer) }

  func append(_ crumb: Report) {
    guard
      let data = try? JSONSerialization.data(
        withJSONObject: crumb, options: .withoutEscapingSlashes)
    else { return }
    data.withUnsafeBytes { DPAppend(writer, $0.baseAddress, $0.count) }
  }

  static func recover(_ file: URL) -> Report? {
    guard let data = try? Data(contentsOf: path(file)), let end = data.firstIndex(of: 10),
      var report = try? JSONSerialization.jsonObject(with: data.prefix(upTo: end)) as? Report
    else { return nil }
    var fields = data.dropFirst(end + 1).split(separator: 0, omittingEmptySubsequences: false)
    // Files from older versions start with the name, never with 0xff.
    if let stamp = fields.first, stamp.starts(with: [0xff, UInt8(ascii: "T")]) {
      report["time"] = Int64(String(decoding: stamp.dropFirst(2), as: UTF8.self))
      fields.removeFirst()
    }
    guard fields.count >= 3, let crumbs = fields.last else { return nil }
    let signal = fields[0] == Data([0xff]) + Data("SIG".utf8)
    let offset = signal ? 1 : 0
    guard fields.contains(where: { !$0.isEmpty }) else { return nil }
    report["$error_type"] = String(decoding: fields[offset], as: UTF8.self)
    report["$error_message"] = String(decoding: fields[offset + 1], as: UTF8.self)
    report["$mechanism"] = signal ? "signal" : "exception"
    report["$fatal"] = true
    report["$handled"] = false
    let trail: [Report] = crumbs.split(separator: 10).compactMap {
      try? JSONSerialization.jsonObject(with: $0) as? Report
    }
    report["$trail"] = trail
    report["$screen_name"] = trail.last { $0["kind"] as? String == "screen" }?["message"]
    if signal {
      recoverStack(fields.dropFirst(3).dropLast(), into: &report)
      return report
    }
    let frames = fields.dropFirst(2).dropLast().compactMap {
      frame(String(decoding: $0, as: UTF8.self))
    }
    report["$frames"] = Array(frames.drop { $0["in_app"] as? Bool != true })
    return report
  }

  private static func recoverStack(_ fields: ArraySlice<Data>, into report: inout Report) {
    DPImagesStart()
    var modules: [Report] = []
    var frames: [Report] = []
    var locations: [(base: UInt, app: Bool, loaded: DPImage?)] = []
    for field in fields where field.first == UInt8(ascii: "M") {
      let parts = String(decoding: field.dropFirst(), as: UTF8.self).split(
        separator: ":", maxSplits: 4)
      guard parts.count == 5, let base = UInt(parts[0], radix: 16), parts[1].count == 32 else {
        break
      }
      var id = String(parts[1])
      for offset in [20, 16, 12, 8] {
        id.insert("-", at: id.index(id.startIndex, offsetBy: offset))
      }
      guard let uuid = UUID(uuidString: id) else { break }
      let app = parts[3] == "1"
      let loaded =
        app
        ? nil
        : (0..<DPImageCount()).lazy.compactMap { DPImageAt($0)?.pointee }.first {
          UUID(uuid: $0.uuid) == uuid
        }
      locations.append((base, app, loaded))
      modules.append([
        "name": String(parts[4]), "arch": String(parts[2]), "debug_id": id,
        "base": "0x" + String(base, radix: 16),
      ])
    }
    for field in fields where field.first == UInt8(ascii: "F") {
      let parts = String(decoding: field.dropFirst(), as: UTF8.self).split(separator: ":")
      guard parts.count == 2, let addr = UInt(parts[0], radix: 16),
        let index = Int(parts[1], radix: 16), locations.indices.contains(index)
      else { continue }
      let location = locations[index]
      var frame: Report = [
        "kind": "native", "addr": "0x" + String(addr, radix: 16), "module": index,
        "in_app": location.app,
      ]
      if let image = location.loaded, image.textEnd > image.base, addr >= location.base,
        addr - location.base < image.textEnd - image.base
      {
        frame["function"] = NativeStack.function(at: image.base + (addr - location.base))
      }
      frames.append(frame)
    }
    report["$frames"] = frames
    report["$modules"] = modules
  }

  private static func frame(_ symbol: String) -> Report? {
    let pieces = symbol.components(separatedBy: " 0x")
    guard pieces.count >= 2 else { return nil }
    let image =
      pieces[0].split(maxSplits: 1, whereSeparator: { $0.isWhitespace }).last.map(String.init)?
      .trimmingCharacters(in: .whitespaces) ?? ""
    let function =
      pieces[1].split(maxSplits: 1, whereSeparator: { $0.isWhitespace }).dropFirst().first.map(
        String.init)?.components(separatedBy: " + ").first ?? "unknown"
    let system = [
      "CoreFoundation", "Foundation", "UIKitCore", "AppKit", "SwiftUI", "lib", "dyld",
      "CoreGraphics",
    ].contains { image.hasPrefix($0) }
    let sdk =
      image == "Duckpanel" || function.contains("9Duckpanel") || function.hasPrefix("Duckpanel.")
    return ["function": function, "file": image, "in_app": !system && !sdk]
  }
}

private func afterCrash(_ context: UnsafeMutableRawPointer?, _ name: UnsafePointer<CChar>?) {
  guard let context, let name else { return }
  Unmanaged<CrashCapture>.fromOpaque(context).takeUnretainedValue().run(String(cString: name))
}

// The report is already synced. Only uncaught exceptions run here, never signals.
// A lock held by the throwing thread can stall the worker but not the handler.
final class CrashCapture: @unchecked Sendable {
  private let key: DispatchSpecificKey<Bool>
  private let sources: Attachments
  private let file: URL
  private let lock = NSLock()
  private typealias Plan = (screen: String?, count: Int, bytes: Int, generation: Int)
  private var plan: Plan?
  init(_ sources: Attachments, file: URL, key: DispatchSpecificKey<Bool>) {
    self.sources = sources
    self.file = file
    self.key = key
  }
  func publish(screen: String?, count: Int, bytes: Int, generation: Int, enabled: Bool) {
    lock.withLock { plan = enabled ? (screen, count, bytes, generation) : nil }
  }
  static func clear(_ file: URL) {
    try? FileManager.default.removeItem(at: file.appendingPathExtension("attachments"))
    try? FileManager.default.removeItem(at: file.appendingPathExtension("attachments.tmp"))
  }

  func run(_ name: String) {
    guard DispatchQueue.getSpecific(key: key) == nil else { return }
    let deadline = DispatchTime.now() + 3
    var inline: (Plan, Attachments.Shot)?
    if Thread.isMainThread {
      guard lock.try() else { return }
      let current = plan
      lock.unlock()
      guard let current, Attachments.hasRoom(count: current.count, bytes: current.bytes),
        DispatchTime.now() < deadline
      else { return }
      // Main cannot service a worker hop while waiting. The inline render cannot
      // be interrupted, but the layer walk is bounded by the 20,000-layer cap.
      let info = AttachmentInfo(
        kind: .screenshot, screenName: current.screen, errorType: name, handled: false, fatal: true,
        lines: [])
      DPAttempt { inline = (current, .rendered(self.sources.picture(info))) }
      guard inline != nil, DPCancelled() == 0, DispatchTime.now() < deadline else { return }
    }
    let done = DispatchSemaphore(value: 0)
    Thread.detachNewThread { [self, inline] in
      DPAttempt { self.save(name, deadline: deadline, inline: inline) }
      done.signal()
    }
    _ = done.wait(timeout: deadline)
  }

  private struct Sidecar: Codable {
    let kind: String
    let capturedAt: Int64
    let contentType: String
    var suffix: String { kind == "log" ? "log" : "jpg" }
  }

  private func save(_ name: String, deadline: DispatchTime, inline: (Plan, Attachments.Shot)?) {
    func cancelled() -> Bool { DispatchTime.now() >= deadline || DPCancelled() != 0 }
    guard let snapshot = inline?.0 ?? lock.withLock({ plan }), !cancelled(),
      Attachments.hasRoom(count: snapshot.count, bytes: snapshot.bytes)
    else { return }
    var report: Report = ["$handled": false, "$fatal": true, "$error_type": name]
    report["$screen_name"] = snapshot.screen
    let items = sources.collect(
      report, count: snapshot.count, bytes: snapshot.bytes, shot: inline?.1 ?? .pending,
      cancelled: cancelled)
    guard !items.isEmpty, !cancelled() else { return }
    let fm = FileManager.default
    // Publish the entire directory together, so even a partially written pair is invisible.
    let staging = file.appendingPathExtension("attachments.tmp")
    do {
      try fm.createDirectory(at: staging, withIntermediateDirectories: false)
      defer { try? fm.removeItem(at: staging) }
      for item in items {
        let base = staging.appendingPathComponent(item.id.uuidString.lowercased())
        let meta = Sidecar(
          kind: item.kind.rawValue, capturedAt: item.capturedAt, contentType: item.contentType)
        try JSONEncoder().encode(meta).write(to: base.appendingPathExtension("json"))
        let tmp = base.appendingPathExtension("tmp")
        try item.data.write(to: tmp)
        try fm.moveItem(at: tmp, to: base.appendingPathExtension(meta.suffix))
      }
      try lock.withLock {
        guard plan?.generation == snapshot.generation, !cancelled()
        else { return }
        try fm.moveItem(at: staging, to: file.appendingPathExtension("attachments"))
      }
    } catch { return }
  }

  static func load(_ file: URL, sources: Attachments, screen: String?, now: Int64) -> [Attachment] {
    let dir = file.appendingPathExtension("attachments")
    let urls =
      (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
    var items = [Attachment]()
    for url in urls where url.pathExtension == "json" {
      let base = url.deletingPathExtension()
      guard let id = UUID(uuidString: base.lastPathComponent),
        let json = try? Data(contentsOf: url),
        let meta = try? JSONDecoder().decode(Sidecar.self, from: json),
        let kind = AttachmentKind(rawValue: meta.kind),
        !items.contains(where: { $0.kind == kind }),
        meta.capturedAt > now - 86_400_000,
        kind == .log ? sources.log != nil : sources.screenshot != nil && !sources.excludes(screen),
        let data = try? Data(contentsOf: base.appendingPathExtension(meta.suffix)), !data.isEmpty,
        data.count <= 307200
      else { continue }
      items.append(
        Attachment(
          id: id, kind: kind, contentType: meta.contentType, data: data, capturedAt: meta.capturedAt
        ))
    }
    return items
  }
}
