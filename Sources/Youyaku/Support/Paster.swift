import AppKit
import ApplicationServices
import Carbon.HIToolbox

enum DeliveryResult: Equatable {
    case pasted
    case copiedOnly
    case needsAccessibility
    case confirmationRequired
    case clipboardChanged
    case copyFailed

    var message: String {
        switch self {
        case .pasted:
            return tr("貼り付けました", "Pasted")
        case .copiedOnly:
            return tr("クリップボードにコピーしました(自動貼り付けは行われませんでした)",
                      "Copied to clipboard (auto-paste was not performed)")
        case .confirmationRequired:
            return tr("貼り付け先または設定が変わったため、内容を確認してから確定してください",
                      "The destination or settings changed. Review the result before confirming.")
        case .clipboardChanged:
            return tr("クリップボードが変更されたため貼り付けを中止しました",
                      "Paste canceled because the clipboard changed")
        case .copyFailed:
            return tr("コピーできませんでした。もう一度お試しください", "Copy failed. Please try again.")
        case .needsAccessibility:
            return tr("コピーしました(自動貼り付けにはアクセシビリティ権限が必要です)",
                      "Copied (auto-paste requires Accessibility permission)")
        }
    }
}

// 次の確定・手動コピーを受けたら、前の操作の予約は無効になる。
// タイマー側には元のクリップボード内容や音声入力の文字列を持たせない。
@MainActor
final class PasteDelivery<Target: Equatable> {
    typealias Schedule = (TimeInterval, @escaping @MainActor @Sendable () -> Void) -> Void
    private let board: NSPasteboard
    private let destination: () -> Target?
    private let trusted: () -> Bool
    private let sendPaste: () -> Bool
    private let schedule: Schedule

    private struct Pending {
        let count: Int
        // nil は復元なし、空配列は貼り付け後に消去 (元が空または秘匿データ)。
        let backup: [NSPasteboardItem]?
        var sent = false
    }
    private var pending: Pending?

    init(board: NSPasteboard, destination: @escaping () -> Target?,
         trusted: @escaping () -> Bool, sendPaste: @escaping () -> Bool,
         schedule: @escaping Schedule = { delay, work in
             DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
         }) {
        self.board = board
        self.destination = destination
        self.trusted = trusted
        self.sendPaste = sendPaste
        self.schedule = schedule
    }

    @discardableResult
    func copy(_ text: String) -> Bool {
        pending = nil
        let count = board.clearContents()
        return board.setString(text, forType: .string) && board.changeCount == count
    }

    /// Captures the intended operation without reading the clipboard or
    /// asking for Accessibility access while the model is working.
    struct InstantConfirmation {
        fileprivate let paste: Bool
        fileprivate let keep: Bool
        fileprivate let target: Target?
    }

    func prepareInstantConfirmation(paste: Bool, keepInClipboard: Bool) -> InstantConfirmation {
        InstantConfirmation(paste: paste, keep: keepInClipboard, target: paste ? destination() : nil)
    }

    func deliver(_ text: String, paste: Bool, keepInClipboard: Bool,
                 automatic: InstantConfirmation? = nil,
                 willSchedule: () -> Void = {},
                 completion: @escaping (DeliveryResult) -> Void) {
        // コピーのみの場合は元のデータを展開しない。画像やファイルも含まれ得る。
        let target = paste ? destination() : nil
        if let automatic {
            guard automatic.paste == paste, automatic.keep == keepInClipboard,
                  !paste || (target != nil && automatic.target == target) else {
                completion(.confirmationRequired)
                return
            }
        }
        guard let target else {
            completion(copy(text) ? .copiedOnly : .copyFailed)
            return
        }
        guard trusted() else {
            completion(copy(text) ? .needsAccessibility : .copyFailed)
            return
        }

        let original = board.changeCount
        let backup: [NSPasteboardItem]?
        if keepInClipboard {
            backup = nil
        } else if let prior = pending, prior.count == original, let items = prior.backup {
            // 復元待ちの間の連続確定では、直前の音声入力を復元しない。
            backup = items
        } else {
            backup = Self.backupItems(board)
        }
        // 遅延提供されるデータの読み込み中にも所有者が交代し得る。
        guard board.changeCount == original else {
            completion(.clipboardChanged)
            return
        }
        // A delayed clipboard provider can also change the foreground app.
        if automatic != nil, destination() != target {
            completion(.confirmationRequired)
            return
        }
        let count = board.clearContents()
        pending = Pending(count: count, backup: backup)
        guard board.setString(text, forType: .string), board.changeCount == count else {
            restore(count)
            completion(.copyFailed)
            return
        }

        willSchedule()
        schedule(0.08) { [weak self] in
            guard let self, self.pending?.count == count, self.pending?.sent == false else { return }
            // HUD の表示から送信までに、最前面アプリ・セキュア入力・権限・所有者が
            // 変わった場合は送信しない。手動コピーへのフォールバックでは復元しない。
            let sameTarget = self.destination() == target
            let allowed = sameTarget && self.trusted()
            guard self.board.changeCount == count else {
                self.pending = nil
                completion(.clipboardChanged)
                return
            }
            guard allowed, self.sendPaste() else {
                self.pending = nil
                completion(sameTarget && !allowed ? .needsAccessibility : .copiedOnly)
                return
            }
            if self.pending?.backup != nil {
                self.pending?.sent = true
                self.schedule(2.5) { [weak self] in self?.restore(count) }
            } else {
                self.pending = nil
            }
            completion(.pasted)
        }
    }

    func cancelUnsentPaste() {
        guard let pending, !pending.sent else { return }
        restore(pending.count)
    }

    private func restore(_ count: Int) {
        guard let current = pending, current.count == count else { return }
        pending = nil
        guard let backup = current.backup, board.changeCount == count else { return }
        board.clearContents()
        if !backup.isEmpty { board.writeObjects(backup) }
    }

    // パスワードマネージャ等が付ける「秘匿内容」マーカー(nspasteboard.org 規約)
    private static var concealedType: NSPasteboard.PasteboardType { .init("org.nspasteboard.ConcealedType") }

    // クリップボードの全アイテム・全タイプを複製する(復元用)
    private static func backupItems(_ pasteboard: NSPasteboard) -> [NSPasteboardItem] {
        guard let items = pasteboard.pasteboardItems, !items.isEmpty else { return [] }
        // 秘匿マーカー付き(パスワードマネージャ由来)は復元しない。
        // 遅延復元でパスワードがクリップボードに蘇り、意図せず貼られる事故を防ぐ
        if items.contains(where: { $0.types.contains(concealedType) }) {
            return []
        }
        var copies: [NSPasteboardItem] = []
        for item in items {
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) {
                    copy.setData(data, forType: type)
                }
            }
            if !copy.types.isEmpty {
                copies.append(copy)
            }
        }
        return copies
    }
}

@MainActor
enum Paster {
    static let delivery = PasteDelivery<NSRunningApplication>(
        board: .general,
        destination: {
            guard let app = NSWorkspace.shared.frontmostApplication,
                  app != NSRunningApplication.current, !app.isTerminated,
                  app.bundleIdentifier != Bundle.main.bundleIdentifier,
                  !IsSecureEventInputEnabled() else { return nil }
            return app
        },
        trusted: { AXIsProcessTrusted() },
        sendPaste: { sendCmdV() }
    )

    private static func sendCmdV() -> Bool {
        guard let source = CGEventSource(stateID: .combinedSessionState) else { return false }
        // "v" のキーコードは配列依存(Dvorak 等では 9 ではない)。
        // 現在のレイアウトから解決し、失敗時のみ US 配列の 9 にフォールバックする
        let vKeyCode: CGKeyCode = keyCode(for: "v") ?? 9
        let down = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: false)
        guard let down, let up else { return false }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cgSessionEventTap)
        up.post(tap: .cgSessionEventTap)
        return true
    }

    // 現在のキーボードレイアウトで指定の文字を入力するキーコードを全走査で探す
    private static func keyCode(for character: Character) -> CGKeyCode? {
        guard let sourceRef = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let layoutPointer = TISGetInputSourceProperty(sourceRef, kTISPropertyUnicodeKeyLayoutData) else {
            return nil
        }
        let layoutData = Unmanaged<CFData>.fromOpaque(layoutPointer).takeUnretainedValue() as Data
        return layoutData.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> CGKeyCode? in
            guard let layout = buffer.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else {
                return nil
            }
            for code in 0..<CGKeyCode(128) {
                var deadKeyState: UInt32 = 0
                var length = 0
                var chars = [UniChar](repeating: 0, count: 4)
                let status = UCKeyTranslate(
                    layout, code, UInt16(kUCKeyActionDisplay), 0,
                    UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysBit),
                    &deadKeyState, chars.count, &length, &chars
                )
                if status == noErr, length == 1,
                   let scalar = Unicode.Scalar(chars[0]),
                   Character(scalar) == character {
                    return code
                }
            }
            return nil
        }
    }
}
