#if os(macOS)
  import ExceptionHook
  import Foundation
  import MachO
  import Testing
  @testable import Duckpanel

  @Suite(.serialized) struct NativeStackTests {
    init() { DPImagesStart() }

    private var main: UInt { UInt(bitPattern: _dyld_get_image_header(0)) }
    private var bases: [UInt] {
      (0..<DPImageCount()).compactMap { DPImageAt($0)?.pointee.base }
    }

    @Test func arm64Stack() {
      let chain: [UInt] = [0, 0xABCD_0000_0000_2000]
      func stack(lr: UInt) -> [UInt] {
        chain.withUnsafeBufferPointer { buffer in
          let fp = UInt(bitPattern: buffer.baseAddress)
          var frames = [UInt](repeating: 0, count: 3)
          let count = DPStackFrames(0xABCD_0000_0000_1000, lr, fp, fp, fp + 16, &frames, 3)
          return Array(frames.prefix(Int(count)))
        }
      }
      #expect(stack(lr: 0x1000) == [0x1000, 0x2000])
      #expect(stack(lr: 0xDEAD_0000_0000_2000) == [0x1000, 0x2000])
      #expect(stack(lr: 0x3000) == [0x1000, 0x3000, 0x2000])
    }

    @Test func images() throws {
      let header = try #require(_dyld_get_image_header(0))
      var pointer = UnsafeRawPointer(header) + MemoryLayout<mach_header_64>.size
      var id: UUID?
      for _ in 0..<header.pointee.ncmds {
        let command = pointer.load(as: load_command.self)
        if command.cmd == LC_UUID {
          id = UUID(uuid: pointer.load(as: uuid_command.self).uuid)
        }
        pointer += Int(command.cmdsize)
      }
      let executable = NativeStack.report(addresses: [main])
      let uuid = try #require(id)
      #expect(executable.modules.first?["debug_id"] as? String == uuid.uuidString.lowercased())
      #expect(executable.frames.first?["in_app"] as? Bool == true)
      let addresses = bases
      let names = addresses.compactMap {
        NativeStack.report(addresses: [$0]).modules.first?["name"] as? String
      }
      try #require(names.count == addresses.count)
      #expect(names.allSatisfy { !$0.contains("/") && $0.utf8.count <= 63 })
      let kernel = try #require(names.firstIndex(of: "libsystem_kernel.dylib"))
      #expect(
        NativeStack.report(addresses: [addresses[kernel]]).frames.first?["in_app"] as? Bool == false
      )
    }

    @Test func lateLoad() {
      for library in [
        "libform.5.4", "libmenu.5.4", "libpanel.5.4", "libtidy.A",
      ] {
        let path = "/usr/lib/\(library).dylib"
        guard dlopen_preflight(path) else { continue }
        if let existing = dlopen(path, RTLD_NOLOAD) {
          dlclose(existing)
          continue
        }
        let before = DPImageCount()
        if let handle = dlopen(path, RTLD_LAZY) {
          defer { dlclose(handle) }
          #expect(DPImageCount() > before)
          return
        }
      }
      Issue.record("No unloaded system library found")
    }

    @Test func orderAndSymbols() throws {
      let symbol = try #require(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "getpid"))
      let system = UInt(bitPattern: symbol)
      var info = Dl_info()
      try #require(dladdr(symbol, &info) != 0)
      let report = NativeStack.report(addresses: [system, 0, main, system])
      #expect(report.frames.compactMap { $0["module"] as? Int } == [0, 1, 0])
      #expect(report.frames.allSatisfy { $0["kind"] as? String == "native" })
      #expect(
        report.frames.compactMap { $0["addr"] as? String }
          == [system, main, system].map { "0x" + String($0, radix: 16) })
      #expect(
        report.modules.compactMap { $0["base"] as? String }
          == [UInt(bitPattern: info.dli_fbase), main].map { "0x" + String($0, radix: 16) })
      #expect(report.modules.count == 2)
      for module in report.modules {
        #expect(Set(module.keys) == ["name", "base", "debug_id", "arch"])
        let id = try #require(module["debug_id"] as? String)
        #expect(UUID(uuidString: id)?.uuidString.lowercased() == id)
        #expect(["arm64", "arm64e", "x86_64"].contains(module["arch"] as? String ?? ""))
      }
      #expect(report.frames.first?["function"] as? String == String(cString: info.dli_sname))
      #expect(report.frames.dropFirst().first?["function"] == nil)
    }

    @Test func limits() throws {
      #expect(NativeStack.report(addresses: Array(repeating: main, count: 150)).frames.count == 100)
      let addresses = Array(bases.prefix(60))
      try #require(addresses.count == 60)
      let report = NativeStack.report(addresses: addresses)
      #expect(report.frames.count == 50)
      #expect(report.modules.count == 50)
      #expect(
        report.modules.compactMap { $0["base"] as? String }
          == addresses.prefix(50).map { "0x" + String($0, radix: 16) })
      for module in report.modules {
        #expect(try JSONSerialization.data(withJSONObject: module).count <= 512)
      }
      #expect(try JSONSerialization.data(withJSONObject: report.modules).count <= 16384)
    }
  }
#endif
