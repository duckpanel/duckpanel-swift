#if os(iOS)
  import SwiftUI
  import UIKit

  @MainActor private let excluded = NSHashTable<UIView>.weakObjects()

  extension UIView {
    /// Whether to exclude this view and its subviews from rage click detection.
    @MainActor public var duckpanelNoFrustration: Bool {
      get { excluded.contains(self) }
      set {
        if newValue { excluded.add(self) } else { excluded.remove(self) }
      }
    }
  }

  private struct TapMarker: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
      let view = UIView()
      view.isUserInteractionEnabled = false
      view.duckpanelNoFrustration = true
      return view
    }

    func updateUIView(_ view: UIView, context: Context) {}
  }

  extension View {
    /// Excludes taps in this view’s bounds from rage click detection.
    @MainActor public func duckpanelNoFrustration() -> some View {
      overlay(TapMarker().allowsHitTesting(false).accessibilityHidden(true))
    }
  }

  final class TapRecognizer: UIGestureRecognizer, UIGestureRecognizerDelegate {
    weak var client: DuckpanelClient?
    private var start = CGPoint.zero

    init(client: DuckpanelClient) {
      self.client = client
      super.init(target: nil, action: nil)
      cancelsTouchesInView = false
      delaysTouchesBegan = false
      delaysTouchesEnded = false
      delegate = self
    }

    func gestureRecognizer(
      _ gestureRecognizer: UIGestureRecognizer,
      shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool { true }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
      guard event.allTouches?.count == 1, let touch = touches.first else {
        state = .failed
        return
      }
      start = touch.location(in: view)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
      guard let point = touches.first?.location(in: view) else { return }
      if event.allTouches?.count != 1 || hypot(point.x - start.x, point.y - start.y) > 10 {
        state = .failed
      }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
      state = .failed
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
      defer { state = .failed }
      guard event.allTouches?.count == 1, let touch = touches.first,
        let touched = touch.view, let window = view as? UIWindow
      else { return }
      let point = touch.location(in: window)
      client?.recordClick(
        x: point.x, y: point.y, viewport: window.bounds.size,
        target: Self.target(touched, at: point, in: window))
    }

    static func target(_ view: UIView, at point: CGPoint, in window: UIWindow) -> String? {
      var ancestor: UIView? = view
      while let current = ancestor {
        if current is UITextField || current is UITextView || current is UISearchBar { return nil }
        ancestor = current.superview
      }
      for marker in excluded.allObjects where marker.window === window {
        guard marker.convert(marker.bounds, to: window).contains(point) else { continue }
        var parent: UIView? = marker
        while let current = parent, current !== window, !current.isHidden, current.alpha > 0 {
          parent = current.superview
        }
        if parent === window { return nil }
      }
      var name = String(describing: type(of: view))
      if let id = view.accessibilityIdentifier,
        id.range(of: #"\A[A-Za-z][A-Za-z_-]{0,39}\z"#, options: .regularExpression) != nil
      {
        name += "#" + id
      }
      return String(name.prefix(120))
    }
  }

  @MainActor final class TapObserver: NSObject {
    private weak var client: DuckpanelClient?
    private let center: NotificationCenter
    private let recognizers = NSHashTable<TapRecognizer>.weakObjects()

    init(client: DuckpanelClient, center: NotificationCenter) {
      self.client = client
      self.center = center
      super.init()
      center.addObserver(
        self, selector: #selector(becameKey), name: UIWindow.didBecomeKeyNotification, object: nil)
      for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
        if let window = scene.keyWindow { attach(window) }
      }
    }

    @objc private func becameKey(_ notification: Notification) {
      if let window = notification.object as? UIWindow { attach(window) }
    }

    private func attach(_ window: UIWindow) {
      guard let client, !recognizers.allObjects.contains(where: { $0.view === window }) else {
        return
      }
      let tap = TapRecognizer(client: client)
      window.addGestureRecognizer(tap)
      recognizers.add(tap)
    }

    func close() {
      center.removeObserver(self)
      for tap in recognizers.allObjects { tap.view?.removeGestureRecognizer(tap) }
    }
  }
#endif
