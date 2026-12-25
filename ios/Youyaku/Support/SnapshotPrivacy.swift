import SwiftUI
import UIKit

/// Keep transcripts out of the app switcher without dismissing editors or
/// changing the recording lifecycle. Observe this window's scene only.
struct SnapshotPrivacy: UIViewRepresentable {
    func makeUIView(context: Context) -> Observer { Observer() }
    func updateUIView(_ view: Observer, context: Context) {}

    final class Observer: UIView {
        private let cover = UILabel()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self, name: UIScene.didEnterBackgroundNotification, object: nil)
            center.removeObserver(self, name: UIScene.didActivateNotification, object: nil)
            cover.removeFromSuperview()

            guard let scene = window?.windowScene else { return }
            center.addObserver(self, selector: #selector(hideContent(_:)),
                               name: UIScene.didEnterBackgroundNotification, object: scene)
            center.addObserver(self, selector: #selector(restoreContent(_:)),
                               name: UIScene.didActivateNotification, object: scene)
            if scene.activationState == .background { coverWindow() }
        }

        @objc private func hideContent(_ notification: Notification) {
            coverWindow()
        }

        @objc private func restoreContent(_ notification: Notification) {
            cover.removeFromSuperview()
        }

        private func coverWindow() {
            guard let window else { return }
            // Install synchronously above presented sheets, before UIKit
            // takes its snapshot. System permission prompts only deactivate
            // the scene, so they leave the underlying guidance visible.
            cover.text = "Youyaku"
            cover.font = .preferredFont(forTextStyle: .headline)
            cover.textColor = .secondaryLabel
            cover.textAlignment = .center
            cover.backgroundColor = .systemBackground
            cover.frame = window.bounds
            cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            window.addSubview(cover)
        }
    }
}
