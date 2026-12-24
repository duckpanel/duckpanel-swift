import ExceptionHook
import SwiftUI

public enum DuckpanelCapture: Int, Sendable { case noCapture, masked, unmasked }

extension View {
  @MainActor public func duckpanelNoCapture() -> some View { marked(.noCapture) }
  @MainActor public func duckpanelMasked() -> some View { marked(.masked) }
  @MainActor public func duckpanelUnmasked() -> some View { marked(.unmasked) }

  @MainActor private func marked(_ marker: DuckpanelCapture) -> some View {
    #if os(watchOS)
      self
    #else
      overlay(Marker(value: marker).allowsHitTesting(false).accessibilityHidden(true))
    #endif
  }
}

#if !os(watchOS)
  import ImageIO
  import QuartzCore

  #if canImport(UIKit)
    import UIKit
    typealias CaptureView = UIView
    private struct Marker: UIViewRepresentable {
      let value: DuckpanelCapture
      func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        return view
      }
      func updateUIView(_ view: UIView, context: Context) { view.duckpanelCapture = value }
    }
  #else
    import AppKit
    typealias CaptureView = NSView
    private struct Marker: NSViewRepresentable {
      let value: DuckpanelCapture
      func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        return view
      }
      func updateNSView(_ view: NSView, context: Context) { view.duckpanelCapture = value }
    }
  #endif

  @MainActor private let markers = NSMapTable<CaptureView, NSNumber>.weakToStrongObjects()
  extension CaptureView {
    @MainActor public var duckpanelCapture: DuckpanelCapture? {
      get { markers.object(forKey: self).flatMap { DuckpanelCapture(rawValue: $0.intValue) } }
      set { markers.setObject(newValue.map { NSNumber(value: $0.rawValue) }, forKey: self) }
    }
  }

  private final class Reply<T: Sendable>: @unchecked Sendable {
    var value: T?
    let ready = DispatchSemaphore(value: 0)
  }

  struct Screenshot: ScreenshotSource {
    var window: @MainActor @Sendable () -> CaptureView? = {
      #if canImport(UIKit)
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
          .first { $0.activationState == .foregroundActive && $0.keyWindow != nil }?.keyWindow
      #else
        (NSApp?.keyWindow ?? NSApp?.mainWindow)?.contentView
      #endif
    }

    private static func onMain<T: Sendable>(
      deadline: DispatchTime, _ work: @escaping @MainActor @Sendable () -> T?
    ) -> T? {
      if Thread.isMainThread { return MainActor.assumeIsolated { work() } }
      let reply = Reply<T>()
      DispatchQueue.main.async {
        guard .now() < deadline else { return }
        DPAttempt { reply.value = work() }
        reply.ready.signal()
      }
      return reply.ready.wait(timeout: deadline) == .success ? reply.value : nil
    }

    func blocked(deadline: DispatchTime) -> Bool {
      Self.onMain(deadline: deadline) { window().map { Self.blocked($0) } } ?? true
    }

    @MainActor static func blocked(_ root: CaptureView) -> Bool {
      var pending = [root]
      while let view = pending.popLast() {
        #if canImport(UIKit)
          guard !view.isHidden, view.alpha > 0 else { continue }
        #else
          guard !view.isHidden, view.alphaValue > 0 else { continue }
        #endif
        if view.duckpanelCapture == .noCapture { return true }
        pending += view.subviews
      }
      return false
    }

    func capture(mask: Bool, deadline: DispatchTime) -> Picture? {
      let image: CGImage? = Self.onMain(deadline: deadline) {
        guard let root = window(), !Self.blocked(root) else { return nil }
        #if canImport(UIKit)
          let scale = root.traitCollection.displayScale
        #else
          let scale = root.window?.backingScaleFactor ?? 1
        #endif
        return Self.bitmap(root, scale: scale, mask: mask)
      }
      return image.map(Self.picture)
    }

    static func picture(_ image: CGImage) -> Picture {
      Picture(contentType: "image/jpeg") { step in
        let data = NSMutableData()
        guard
          let destination = CGImageDestinationCreateWithData(
            data, "public.jpeg" as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(
          destination, image,
          [kCGImageDestinationLossyCompressionQuality: step == 0 ? 0.7 : 0.4] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
      }
    }

    @MainActor static func bitmap(_ view: CaptureView, scale: CGFloat, mask: Bool) -> CGImage? {
      guard let root = view.layer as CALayer? else { return nil }
      let bounds = root.bounds
      let factor = min(scale, 1280 / max(bounds.width, bounds.height))
      guard !bounds.isEmpty, !bounds.isInfinite, factor > 0,
        let context = CGContext(
          data: nil, width: Int(min(1280, ceil(bounds.width * factor))),
          height: Int(min(1280, ceil(bounds.height * factor))), bitsPerComponent: 8, bytesPerRow: 0,
          space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else { return nil }
      #if canImport(UIKit)
        context.translateBy(x: 0, y: CGFloat(context.height))
        context.scaleBy(x: 1, y: -1)
      #endif
      context.scaleBy(x: factor, y: factor)
      context.translateBy(x: -bounds.minX, y: -bounds.minY)
      var hidden: [CGRect] = []
      var safe: [CGRect] = []
      if mask {
        var views = [view]
        let web: AnyClass? = NSClassFromString("WKWebView")
        while let item = views.popLast() {
          guard !item.isHidden else { continue }
          views += item.subviews
          #if canImport(UIKit)
            let text = item is UITextField || item is UITextView || item is UISearchBar
          #else
            let text = item is NSTextField || item is NSTextView
          #endif
          let marker = item.duckpanelCapture
          guard marker != nil || text || web.map({ item.isKind(of: $0) }) == true else { continue }
          let rect = item.convert(item.bounds, to: view)
          guard rect.isFiniteRect else { return nil }
          if marker == .unmasked { safe.append(rect) } else { hidden.append(rect) }
        }
        let known: [CALayer.Type] = [
          CALayer.self, CAShapeLayer.self, CAGradientLayer.self, CATransformLayer.self,
          CAReplicatorLayer.self, CAScrollLayer.self,
        ]
        var layers = [root]
        var count = 0
        while let layer = layers.popLast() {
          count += 1
          guard count <= 20000 else { return nil }
          guard !layer.isHidden, layer.opacity >= 0.01 else { continue }
          let children = layer.sublayers ?? []
          if layer.bounds.isEmpty {
            if !layer.masksToBounds { layers += children }
            continue
          }
          layers += children
          if layer.contents != nil || layer is CATextLayer
            || (children.isEmpty
              && (layer.needsDisplay() || !known.contains(where: { type(of: layer) == $0 })))
          {
            let rect = layer.convert(layer.bounds, to: root)
            guard rect.isFiniteRect else { return nil }
            hidden.append(rect)
          }
        }
      }
      root.render(in: context)
      context.setFillColor(gray: 0, alpha: 1)
      context.setShouldAntialias(false)
      for rect in hidden where !safe.contains(where: { $0.contains(rect) }) {
        context.fill(rect.insetBy(dx: -1, dy: -1).intersection(bounds))
      }
      return context.makeImage()
    }
  }

  extension CGRect {
    fileprivate var isFiniteRect: Bool {
      minX.isFinite && minY.isFinite && maxX.isFinite && maxY.isFinite
    }
  }
#endif
