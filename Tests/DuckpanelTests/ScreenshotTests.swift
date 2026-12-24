#if os(macOS) || os(iOS)
  import SwiftUI
  import Testing
  import ImageIO
  @testable import Duckpanel

  private final class UnknownLayer: CALayer {}

  @MainActor
  struct ScreenshotTests {
    private func check(_ image: CGImage, _ frame: CGRect, safe: Bool = false) throws {
      let data = try #require(image.dataProvider?.data)
      let bytes = try #require(CFDataGetBytePtr(data))
      var colors = Set<UInt32>()
      for y in Int(frame.minY) + 1..<Int(frame.maxY) - 1 {
        #if os(macOS)
          let row = image.height - y - 1
        #else
          let row = y
        #endif
        for x in Int(frame.minX) + 1..<Int(frame.maxX) - 1 {
          let p = bytes + row * image.bytesPerRow + x * 4
          colors.insert(UInt32(p[0]) << 24 | UInt32(p[1]) << 16 | UInt32(p[2]) << 8 | UInt32(p[3]))
        }
      }
      #expect(safe ? colors.count > 1 : colors == [255], "frame \(frame), \(colors.count) colors")
    }

    @Test func pixels() throws {
      let bounds = CGRect(x: 0, y: 0, width: 200, height: 300)
      #if os(macOS)
        _ = NSApplication.shared
        let window = NSWindow(
          contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        let root = try #require(window.contentView)
        root.wantsLayer = true
        let secure = NSSecureTextField()
        secure.stringValue = "secret"
        let views: [NSView] = [
          NSTextField(labelWithString: "label"), NSTextField(string: "field"), secure,
          NSImageView(
            image: NSImage(systemSymbolName: "star.fill", accessibilityDescription: nil)!),
          NSTextField(labelWithString: "visible"),
        ]
        (views[3] as? NSImageView)?.imageScaling = .scaleAxesIndependently
        let layer = try #require(root.layer)
      #else
        let window = UIWindow(frame: bounds)
        let root = UIView(frame: bounds)
        window.addSubview(root)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let label = UILabel()
        label.text = "label"
        let field = UITextField()
        field.text = "field"
        let secure = UITextField()
        secure.isSecureTextEntry = true
        secure.text = "secret"
        let safe = UILabel()
        safe.text = "visible"
        let views: [UIView] = [
          label, field, secure, UIImageView(image: UIImage(systemName: "star.fill")), safe,
        ]
        let layer = root.layer
      #endif
      layer.backgroundColor = CGColor(gray: 1, alpha: 1)
      for (index, view) in views.enumerated() {
        view.frame = CGRect(x: 10, y: index * 50 + 5, width: 160, height: 36)
        root.addSubview(view)
      }
      views.last?.duckpanelCapture = .unmasked
      views.first?.duckpanelCapture = .noCapture
      #expect(Screenshot.blocked(root))
      views.first?.isHidden = true
      #expect(!Screenshot.blocked(root))
      views.first?.isHidden = false
      views.first?.duckpanelCapture = nil
      let unknown = UnknownLayer()
      unknown.frame = CGRect(x: 10, y: 255, width: 160, height: 36)
      layer.addSublayer(unknown)
      #if os(macOS)
        root.layoutSubtreeIfNeeded()
        window.display()
      #else
        root.layoutIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
      #endif
      let image = try #require(Screenshot.bitmap(root, scale: 1, mask: true))
      for (index, view) in views.enumerated() { try check(image, view.frame, safe: index == 4) }
      try check(image, unknown.frame)
      let large = try #require(Screenshot.bitmap(root, scale: 8, mask: false))
      #expect(large.height == 1280)
      #expect(abs(large.width - 853) <= 1)
      for step in 0...1 {
        let bytes = try #require(Screenshot.picture(large).encode(step))
        let source = try #require(CGImageSourceCreateWithData(bytes as CFData, nil))
        #expect(CGImageSourceCreateImageAtIndex(source, 0, nil) != nil)
      }
      for _ in 0..<20000 { layer.addSublayer(CALayer()) }
      #expect(Screenshot.bitmap(root, scale: 1, mask: true) == nil)
    }

    @Test func unavailable() {
      let source = Screenshot(window: { nil })
      #expect(source.capture(mask: true) == nil)
    }

    #if os(macOS)
      // Block only the child process's main thread so other tests can keep drawing.
      @Test func blockedMainThread() async {
        await #expect(processExitsWith: .success) {
          await MainActor.run {
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
              guard Screenshot.onMain({ true }) == nil else { return }
              done.signal()
            }
            precondition(done.wait(timeout: .now() + 2) == .success)
          }
        }
      }
    #endif

    #if os(iOS)
      @Test func swiftUIPixels() throws {
        @MainActor final class Frames {
          var values: [Int: CGRect] = [:]
          func measure(_ index: Int) -> some View {
            GeometryReader { proxy in
              Color.clear.onAppear { self.values[index] = proxy.frame(in: .global) }
            }
          }
        }
        let frames = Frames()
        let stack = VStack(spacing: 10) {
          Text("label").fixedSize().background(frames.measure(0))
          TextField("field", text: .constant("value")).frame(width: 120).background(
            frames.measure(1))
          SecureField("secret", text: .constant("secret")).frame(width: 120).background(
            frames.measure(2))
          Image(systemName: "star.fill").resizable().frame(width: 32, height: 32).background(
            frames.measure(3))
          Text("visible").fixedSize().duckpanelUnmasked().background(frames.measure(4))
        }.font(.system(size: 16)).foregroundColor(.black)
        let controller = UIHostingController(rootView: stack)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 240, height: 340))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        controller.view.backgroundColor = .white
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        let image = try #require(Screenshot.bitmap(window, scale: 1, mask: true))
        for index in 0..<5 {
          let frame = try #require(frames.values[index])
          try check(image, frame, safe: index == 4)
        }
      }
    #endif
  }
#endif
