import ExceptionHook
import Foundation

enum NativeStack {
  static func report(addresses: [UInt]) -> (frames: [[String: Any]], modules: [[String: Any]]) {
    var frames: [[String: Any]] = []
    var modules: [[String: Any]] = []
    var indexes: [Int32: Int] = [:]
    var bytes = 2
    for address in addresses {
      let index = DPImageFind(address)
      guard var image = DPImageAt(index)?.pointee else { continue }
      let module = indexes[index] ?? modules.count
      if module == modules.count {
        guard module < 50 else { continue }
        let name = withUnsafeBytes(of: &image.name) {
          String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        let entry = [
          "name": name, "base": hex(image.base),
          "debug_id": UUID(uuid: image.uuid).uuidString.lowercased(),
          "arch": String(cString: image.arch),
        ]
        guard let size = try? JSONSerialization.data(withJSONObject: entry).count,
          size <= 512, bytes + size + (module == 0 ? 0 : 1) <= 16384
        else { continue }
        bytes += size + (module == 0 ? 0 : 1)
        indexes[index] = module
        modules.append(entry)
      }
      var frame: [String: Any] = [
        "kind": "native", "addr": hex(address), "module": module, "in_app": image.inApp,
      ]
      if !image.inApp {
        frame["function"] = function(at: address)
      }
      frames.append(frame)
      if frames.count == 100 { break }
    }
    return (frames, modules)
  }

  static func function(at address: UInt) -> String? {
    var info = Dl_info()
    guard let pointer = UnsafeRawPointer(bitPattern: address), dladdr(pointer, &info) != 0,
      let name = info.dli_sname
    else { return nil }
    return String(cString: name)
  }

  private static func hex(_ value: UInt) -> String { "0x" + String(value, radix: 16) }
}
