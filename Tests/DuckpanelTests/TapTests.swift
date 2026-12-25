#if os(iOS)
  import SwiftUI
  import Testing
  import UIKit

  @testable import Duckpanel

  @MainActor struct TapTests {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 100, height: 100))

    func target(_ view: UIView) -> String? {
      TapRecognizer.target(view, at: CGPoint(x: 20, y: 20), in: window)
    }

    @Test func identifiers() {
      let button = UIButton()
      button.setTitle("Pay", for: .normal)
      button.accessibilityIdentifier = "checkout_button"
      #expect(target(button) == "UIButton#checkout_button")
      for id in ["cell_jane@example.com", "row_42", String(repeating: "a", count: 41)] {
        button.accessibilityIdentifier = id
        #expect(target(button) == "UIButton")
      }
    }

    @Test func text() {
      #expect(target(UITextField()) == nil)
      #expect(target(UISearchBar()) == nil)
      let text = UITextView()
      let label = UILabel()
      text.addSubview(label)
      #expect(target(label) == nil)
    }

    @Test func marker() {
      let button = UIButton(frame: window.bounds)
      window.addSubview(button)
      let overlay = UIView(frame: window.bounds)
      overlay.duckpanelNoFrustration = true
      window.addSubview(overlay)
      #expect(target(button) == nil)
      overlay.isHidden = true
      #expect(target(button) == "UIButton")
      _ = Text("Pay").duckpanelNoFrustration()
    }

    @Test func passive() throws {
      let center = NotificationCenter()
      let client = DuckpanelClient()
      let taps = TapObserver(client: client, center: center)
      for _ in 0..<2 { center.post(name: UIWindow.didBecomeKeyNotification, object: window) }
      let recognizers = window.gestureRecognizers?.compactMap { $0 as? TapRecognizer } ?? []
      #expect(recognizers.count == 1)
      let tap = try #require(recognizers.first)
      #expect(!tap.cancelsTouchesInView)
      #expect(!tap.delaysTouchesBegan)
      #expect(!tap.delaysTouchesEnded)
      taps.close()
      #expect(tap.view == nil)
    }
  }
#endif
