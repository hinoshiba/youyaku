import Foundation

// LLM 出力から本文以外の付随物を取り除く。
// プロンプトで前置きを禁じても小型モデルは 1 割ほど混ぜてくるため、最後にここで落とす。
enum Sanitizer {
    /// トークンの境界をまたぐ <think> を扱う。表示済みの本文は再走査しない。
    struct Stream {
        private var body = ""
        private var hidden = false
        private var tail = ""

        private var marker: String { hidden ? "</think>" : "<think>" }
        private var hasVisibleTail: Bool { !hidden && !tail.isEmpty && tail != marker }
        var visible: String { hasVisibleTail ? body + tail : body }
        var cleaned: String { Sanitizer.finish(visible) }

        /// 非表示部分の更新だけなら false。画面の再描画も省ける。
        @discardableResult
        mutating func append(_ token: String) -> Bool {
            guard !token.isEmpty else { return false }
            var changed = hasVisibleTail
            let input = tail + token
            var start = input.startIndex
            while let match = input.range(of: marker, range: start..<input.endIndex) {
                if !hidden, start < match.lowerBound {
                    body.append(contentsOf: input[start..<match.lowerBound])
                    changed = true
                }
                if match.upperBound == input.endIndex {
                    // 次の結合文字が末尾の「>」と一文字になる場合に備え、境界を再確認する。
                    tail = marker
                    return changed
                }
                hidden.toggle()
                start = match.upperBound
            }

            // 未完成のタグは開き側だけ従来どおり表示。末尾の非 ASCII 文字も、
            // 次のトークンと結合してタグの境界が変わる可能性があるので保留する。
            let rest = input[start...]
            let boundary: String.Index
            if let bracket = rest.lastIndex(of: "<"), marker.hasPrefix(rest[bracket...]) {
                boundary = bracket
            } else if let last = rest.utf8.last, last >= 0x80 {
                boundary = rest.index(before: rest.endIndex)
            } else {
                boundary = rest.endIndex
            }
            tail = String(rest[boundary...])
            if !hidden {
                body.append(contentsOf: rest[..<boundary])
                changed = true
            }
            return changed
        }
    }

    /// 最初の本文はすぐに表示する。次の描画までに複数のトークンが
    /// 届いても、画面用の文字列は一度しか作らない。
    @MainActor
    final class Preview {
        private var output = Stream()
        private let publish: (String) -> Void
        private let interval: Duration
        private var nextUpdate = ContinuousClock.now
        private var pending: Task<Void, Never>?

        init(interval: Duration = .milliseconds(16), publish: @escaping (String) -> Void) {
            self.interval = interval
            self.publish = publish
        }

        var cleaned: String { output.cleaned }

        func append(_ token: String) {
            guard output.append(token), pending == nil else { return }
            if ContinuousClock.now >= nextUpdate {
                show()
            } else {
                // 次のトークンが来なくても最後の差分を表示する。
                pending = Task { [weak self, nextUpdate] in
                    try? await Task.sleep(until: nextUpdate, clock: .continuous)
                    guard !Task.isCancelled else { return }
                    self?.show()
                }
            }
        }

        private func show() {
            pending = nil
            nextUpdate = ContinuousClock.now.advanced(by: interval)
            publish(output.visible)
        }

        func cancel() {
            pending?.cancel()
            pending = nil
        }
    }

    static func visible(_ raw: String) -> String {
        guard raw.utf8.contains(UInt8(ascii: "<")) else { return raw }
        var stream = Stream()
        stream.append(raw)
        return stream.visible
    }

    /// 生成完了後の仕上げ。取り切れなかった前置き・ラベル・囲みを落とす
    static func clean(_ raw: String) -> String {
        finish(visible(raw))
    }

    private static func finish(_ text: String) -> String {
        var s = text
        s = s.replacingOccurrences(of: "<transcript>", with: "")
        s = s.replacingOccurrences(of: "</transcript>", with: "")
        s = afterLastOutputLabel(s)
        s = stripLeadingMeta(s)
        s = unwrapFence(s)
        s = unwrapQuotes(s)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - 個別処理

    // few-shot 形式を再生産して「入力: …/出力: …」と書くモデルがいる。最後の「出力:」以降を採る
    private static let outputLabel = try? NSRegularExpression(
        pattern: "(?m)^[ \t]*(?:\\*\\*)?(?:出力|Output)(?:\\*\\*)?[ \t]*[:：][ \t]*"
    )

    private static func afterLastOutputLabel(_ s: String) -> String {
        guard let re = outputLabel else { return s }
        let ns = s as NSString
        let matches = re.matches(in: s, range: NSRange(location: 0, length: ns.length))
        guard let last = matches.last else { return s }
        return ns.substring(from: last.range.location + last.range.length)
    }

    // 先頭の相槌・ラベル・「〜を指示文に変換します」といったメタ文を、1 文ずつ剥がす
    private static func stripLeadingMeta(_ s: String) -> String {
        var out = s
        for _ in 0..<4 {
            let before = out
            for expression in leadingMetaPatterns {
                out = removingFirstMatch(in: out, of: expression)
            }
            out = out.trimmingCharacters(in: .whitespacesAndNewlines)
            if out == before { break }
        }
        return out
    }

    private static let leadingMetaPatterns = [
        // 相槌のみの行
        "\\A[ \t]*(?:はい|承知しました|承知いたしました|了解しました|了解です|了解|わかりました|分かりました|かしこまりました)[、,。.!！:：]?[ \t]*(?:\\n|\\z)",
        "\\A[ \t]*(?:Sure|Certainly|Of course|Okay|OK|Got it)[,.!]?[ \t]*(?:\\n|\\z)",
        "\\A[ \t]*(?:Here(?:'s| is| are)|Below is)[^\\n]*\\n",
        // 「以下が変換後の指示文です:」のような行
        "\\A[ \t]*以下[^\\n。]{0,30}?(?:です|になります|とおりです|通りです)[：:。]?[ \t]*(?:\\n|\\z)",
        // 「出力:」「変換後の指示文:」などのラベル
        "\\A[ \t]*(?:\\*\\*)?(?:変換後の指示文|変換後の文章|変換後|書き換え後の指示文|書き換え指示文|書き換え後|整形後の本文|整形後|変換結果|整形結果|出力|結果|指示文|Output|Result)(?:\\*\\*)?[ \t]*[:：][ \t]*",
        // 「書き換えました。」「整形しました。」だけの行
        "\\A[ \t]*(?:書き換え|変換|整形)(?:し)?(?:ました|ます)[。.]?[ \t]*(?:\\n|\\z)",
        // 「〜を指示文に変換します。」「〜書き換えました。」などのメタ文
        "\\A[ \t]*[^\\n。]{0,80}?を(?:指示文|プロンプト)に(?:変換|書き換え)(?:します|しました|してください)[。.]?[ \t]*",
        "\\A[ \t]*[^\\n。]{0,80}?書き起こし[^\\n。]{0,40}?(?:変換|書き換え)(?:します|しました|ました)[。.]?[ \t]*",
        "\\A[ \t]*(?:書き換えた)?指示文だけを出力(?:します|してください)[。.]?[ \t]*",
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    private static func unwrapFence(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.hasPrefix("```"), t.hasSuffix("```"), t.count > 6 else { return s }
        guard let firstNL = t.firstIndex(of: "\n") else { return s }
        let body = t[t.index(after: firstNL)...].dropLast(3)
        return String(body)
    }

    private static func unwrapQuotes(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        let pairs: [(Character, Character)] = [("「", "」"), ("\"", "\""), ("”", "”"), ("'", "'")]
        for (open, close) in pairs where t.count > 2 && t.first == open && t.last == close {
            let inner = t.dropFirst().dropLast()
            // 途中で閉じている場合(「A」と「B」)は囲みではないので触らない
            if !inner.contains(close) { return String(inner) }
        }
        return s
    }

    private static func removingFirstMatch(in s: String, of re: NSRegularExpression) -> String {
        let ns = s as NSString
        guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return s }
        return ns.replacingCharacters(in: m.range, with: "")
    }
}
