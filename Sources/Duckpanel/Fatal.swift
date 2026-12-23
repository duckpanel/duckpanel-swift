import ExceptionHook
import Foundation

final class FatalWriter {
  private let writer: OpaquePointer
  private let descriptor: Int32
  private let sessionOffset: off_t

  // Reuse the outbox's lowercase SHA-256 hex digest of the UTF-8 project key.
  static func path(_ file: URL) -> URL {
    file.deletingPathExtension().appendingPathExtension("fatal")
  }

  init?(_ file: URL, metadata: Report) {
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
      let handle = DPInstall(fd)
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
    let fields = data.dropFirst(end + 1).split(separator: 0, omittingEmptySubsequences: false)
    guard fields.count >= 3, let crumbs = fields.last else { return nil }
    report["$error_type"] = String(decoding: fields[0], as: UTF8.self)
    report["$error_message"] = String(decoding: fields[1], as: UTF8.self)
    report["$mechanism"] = "exception"
    report["$fatal"] = true
    report["$handled"] = false
    let trail: [Report] = crumbs.split(separator: 10).compactMap {
      try? JSONSerialization.jsonObject(with: $0) as? Report
    }
    report["$trail"] = trail
    report["$screen_name"] = trail.last { $0["kind"] as? String == "screen" }?["message"]
    let frames = fields.dropFirst(2).dropLast().compactMap {
      frame(String(decoding: $0, as: UTF8.self))
    }
    report["$frames"] = Array(frames.drop { $0["in_app"] as? Bool != true })
    return report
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
