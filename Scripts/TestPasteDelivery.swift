// swiftc Sources/Youyaku/Support/{L10n,Paster}.swift Scripts/TestPasteDelivery.swift -o /tmp/test-paste-delivery
// Only a private pasteboard, a manual scheduler and an in-process counter.
// No access to the general pasteboard, Accessibility or keyboard event posting.
import AppKit

private final class DelayedData: NSObject, NSPasteboardItemDataProvider {
    private(set) var reads = 0

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem,
                    provideDataForType type: NSPasteboard.PasteboardType) {
        reads += 1
        item.setData(Data([1, 2, 3]), forType: type)
    }
}

@MainActor
private final class Fixture {
    let board = NSPasteboard.withUniqueName()
    var target: Int? = 1
    var authorized = true
    var changeTargetDuringBackup = false
    var submitted = true
    var prepared = 0
    var sends = 0
    var results: [DeliveryResult] = []
    var jobs: [(TimeInterval, @MainActor @Sendable () -> Void)] = []
    lazy var delivery = PasteDelivery<Int>(
        board: board, destination: { [unowned self] in target },
        trusted: { [unowned self] in
            if changeTargetDuringBackup { target = 2 }
            return authorized
        },
        sendPaste: { [unowned self] in sends += 1; return submitted },
        schedule: { [unowned self] in jobs.append(($0, $1)) }
    )

    func deliver(_ text: String = "new", paste: Bool = true, keep: Bool = false,
                 automatic: PasteDelivery<Int>.InstantConfirmation? = nil) {
        delivery.deliver(text, paste: paste, keepInClipboard: keep, automatic: automatic) {
            prepared += 1
        } completion: { [unowned self] in results.append($0) }
    }

    func replace(_ text: String) {
        board.clearContents()
        precondition(board.setString(text, forType: .string))
    }

    var text: String? { board.string(forType: .string) }

    func fire(_ delay: TimeInterval, index: Int = 0) {
        let (scheduled, work) = jobs.remove(at: index)
        precondition(scheduled == delay)
        work()
    }
}

@main
private enum TestPasteDelivery {
    @MainActor static func main() {
        var checks = 0
        func check(_ test: @MainActor (Fixture) -> Void) {
            let f = Fixture()
            defer { f.board.releaseGlobally() }
            f.replace("original")
            test(f)
            precondition(f.jobs.isEmpty)
            checks += 1
        }

        // The initial target must survive both asynchronous transcription
        // and refinement. Do not turn a mismatch into an automatic copy.
        for (before, after): (Int?, Int?) in [(1, 2), (1, nil), (nil, 1), (nil, nil)] {
            check { f in
                f.target = before
                let automatic = f.delivery.prepareInstantConfirmation(paste: true, keepInClipboard: false)
                f.target = after
                f.deliver(automatic: automatic)
                precondition(f.results == [.confirmationRequired] && f.text == "original")
                precondition(f.sends == 0 && f.prepared == 0)
            }
        }
        for (paste, keep) in [(true, true), (false, false)] {
            check { f in
                let automatic = f.delivery.prepareInstantConfirmation(paste: true, keepInClipboard: false)
                f.deliver(paste: paste, keep: keep, automatic: automatic)
                precondition(f.results == [.confirmationRequired] && f.text == "original")
            }
        }
        check { f in
            let automatic = f.delivery.prepareInstantConfirmation(paste: false, keepInClipboard: false)
            f.deliver(automatic: automatic)
            precondition(f.results == [.confirmationRequired] && f.text == "original")
            f.deliver(paste: false, automatic: automatic)
            precondition(f.results.last == .copiedOnly && f.text == "new")
        }
        check { f in
            let automatic = f.delivery.prepareInstantConfirmation(paste: true, keepInClipboard: false)
            f.deliver(automatic: automatic)
            f.fire(0.08)
            f.fire(2.5)
            precondition(f.results == [.pasted] && f.sends == 1 && f.text == "original")
        }
        check { f in
            let automatic = f.delivery.prepareInstantConfirmation(paste: true, keepInClipboard: false)
            f.changeTargetDuringBackup = true
            f.deliver(automatic: automatic)
            precondition(f.results == [.confirmationRequired] && f.sends == 0 && f.text == "original")
        }

        check { f in
            f.deliver()
            precondition(f.text == "new" && f.results.isEmpty && f.prepared == 1)
            f.fire(0.08)
            f.delivery.cancelUnsentPaste() // Normal dismissal after a successful send.
            precondition(f.results == [.pasted] && f.sends == 1 && f.text == "new")
            f.fire(2.5)
            precondition(f.text == "original")
        }
        check { f in
            f.deliver(keep: true)
            f.fire(0.08)
            precondition(f.results == [.pasted] && f.text == "new")
        }
        check { f in
            f.deliver(paste: false)
            precondition(f.results == [.copiedOnly] && f.text == "new" && f.sends == 0 && f.prepared == 0)
        }
        check { f in
            f.target = nil
            f.deliver()
            precondition(f.results == [.copiedOnly] && f.text == "new" && f.sends == 0)
        }
        check { f in
            f.authorized = false
            f.deliver()
            precondition(f.results == [.needsAccessibility] && f.text == "new" && f.sends == 0)
        }
        for target in [nil, 2] as [Int?] {
            check { f in
                f.deliver()
                f.target = target
                f.fire(0.08)
                precondition(f.results == [.copiedOnly] && f.text == "new" && f.sends == 0)
            }
        }
        check { f in
            f.deliver()
            f.authorized = false
            f.fire(0.08)
            precondition(f.results == [.needsAccessibility] && f.text == "new" && f.sends == 0)
        }
        check { f in
            f.submitted = false
            f.deliver()
            f.fire(0.08)
            precondition(f.results == [.copiedOnly] && f.text == "new")
        }
        check { f in
            f.deliver()
            f.replace("outside")
            f.fire(0.08)
            precondition(f.results == [.clipboardChanged] && f.text == "outside" && f.sends == 0)
        }
        check { f in
            f.deliver()
            f.fire(0.08)
            f.replace("outside")
            f.fire(2.5)
            precondition(f.text == "outside")
        }
        check { f in
            f.deliver()
            f.delivery.cancelUnsentPaste()
            f.fire(0.08)
            precondition(f.results.isEmpty && f.sends == 0 && f.text == "original")
        }
        check { f in
            f.deliver()
            precondition(f.delivery.copy("manual"))
            f.fire(0.08)
            precondition(f.results.isEmpty && f.sends == 0 && f.text == "manual")
        }
        check { f in
            f.deliver()
            f.deliver("second")
            f.fire(0.08)
            f.fire(0.08)
            precondition(f.results == [.pasted] && f.sends == 1 && f.text == "second")
            f.fire(2.5)
            precondition(f.text == "original")
        }
        for outside in [false, true] {
            check { f in
                f.deliver()
                f.fire(0.08)
                if outside { f.replace("outside") }
                f.deliver("second")
                f.fire(0.08, index: 1)
                f.fire(2.5)
                precondition(f.sends == 2 && f.text == "second")
                f.fire(2.5)
                precondition(f.text == (outside ? "outside" : "original"))
            }
        }
        for concealed in [false, true] {
            check { f in
                f.board.clearContents()
                if concealed {
                    let marker = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
                    precondition(f.board.setData(Data(), forType: marker))
                    precondition(f.board.setString("private fixture", forType: .string))
                }
                f.deliver()
                f.fire(0.08)
                f.fire(2.5)
                precondition(f.text == nil && (f.board.pasteboardItems ?? []).isEmpty)
            }
        }
        check { f in
            let first = NSPasteboardItem(), second = NSPasteboardItem()
            let format = NSPasteboard.PasteboardType("test.delivery.blob")
            let bytes = Data([1, 2, 3])
            precondition(first.setString("one", forType: .string))
            precondition(first.setData(bytes, forType: format))
            precondition(second.setString("two", forType: .string))
            f.board.clearContents()
            precondition(f.board.writeObjects([first, second]))
            f.deliver()
            f.fire(0.08)
            f.fire(2.5)
            let items = f.board.pasteboardItems ?? []
            precondition(items.map { $0.string(forType: .string) } == ["one", "two"])
            precondition(items.first?.data(forType: format) == bytes)
        }
        // Do not request lazily provided data when restoration is disabled or impossible.
        enum Scenario: CaseIterable { case manual, keep, blocked, untrusted, restore, concealed }
        for scenario in Scenario.allCases {
            check { f in
                let provider = DelayedData()
                let item = NSPasteboardItem()
                let format = NSPasteboard.PasteboardType("test.delivery.lazy")
                precondition(item.setDataProvider(provider, forTypes: [format]))
                if scenario == .concealed {
                    precondition(item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType")))
                }
                f.board.clearContents()
                precondition(f.board.writeObjects([item]))
                if scenario == .blocked { f.target = nil }
                if scenario == .untrusted { f.authorized = false }
                f.deliver(paste: scenario != .manual, keep: scenario == .keep)
                precondition(provider.reads == (scenario == .restore ? 1 : 0))
                f.delivery.cancelUnsentPaste()
                if !f.jobs.isEmpty { f.fire(0.08) }
                precondition(f.sends == 0)
            }
        }
        print("Paste delivery checks passed:", checks)
    }
}
