import SwiftUI
import UIKit

/// Keep transcripts out of the app switcher without dismissing editors or
/// changing the recording lifecycle. Observe this window's scene only.
struct SnapshotPrivacy: UIViewRepresentable {
    let showsInitialGuidance: Bool

    func makeUIView(context: Context) -> Observer { Observer() }

    func updateUIView(_ view: Observer, context: Context) {
        view.showsInitialGuidance = showsInitialGuidance
    }

    final class Observer: UIView {
        private let cover = UILabel()

        // Never uncover an already hidden result while the scene is inactive.
        // A permission callback can change the UI before didActivate arrives.
        var showsInitialGuidance = false {
            didSet {
                if oldValue && !showsInitialGuidance && window?.windowScene?.activationState == .foregroundInactive {
                    coverWindow()
                }
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self, name: UIScene.willDeactivateNotification, object: nil)
            center.removeObserver(self, name: UIScene.didEnterBackgroundNotification, object: nil)
            center.removeObserver(self, name: UIScene.didActivateNotification, object: nil)
            cover.removeFromSuperview()

            guard let scene = window?.windowScene else { return }
            center.addObserver(self, selector: #selector(hideContent(_:)),
                               name: UIScene.willDeactivateNotification, object: scene)
            center.addObserver(self, selector: #selector(hideContent(_:)),
                               name: UIScene.didEnterBackgroundNotification, object: scene)
            center.addObserver(self, selector: #selector(restoreContent(_:)),
                               name: UIScene.didActivateNotification, object: scene)
            if scene.activationState == .background ||
                (scene.activationState == .foregroundInactive && !showsInitialGuidance) {
                coverWindow()
            }
        }

        @objc private func hideContent(_ notification: Notification) {
            // The live switcher can show a scene that never enters background.
            // Leave first-use instructions visible behind permission prompts.
            if notification.name == UIScene.willDeactivateNotification && showsInitialGuidance { return }
            coverWindow()
        }

        @objc private func restoreContent(_ notification: Notification) {
            cover.removeFromSuperview()
        }

        private func coverWindow() {
            guard let window else { return }
            // Install synchronously above presented sheets, before UIKit
            // takes its snapshot. The cover is decorative and never takes focus.
            cover.text = "Youyaku"
            cover.font = .preferredFont(forTextStyle: .headline)
            cover.textColor = .secondaryLabel
            cover.textAlignment = .center
            cover.backgroundColor = .systemBackground
            cover.frame = window.bounds
            cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            cover.isUserInteractionEnabled = false
            cover.accessibilityElementsHidden = true
            window.addSubview(cover)
        }
    }
}
