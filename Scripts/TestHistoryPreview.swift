@main enum TestHistoryPreview {
    static func main() {
        var cases = 0
        for preview in [HistoryPreview.main, .original] {
            func check(_ text: String) {
                let previous = text.count > preview.characterBudget ||
                    text.split(separator: "\n", omittingEmptySubsequences: false).count > preview.lineLimit
                precondition(preview.needsExpansion(text) == previous, "History expansion differs for case \(cases)")
                cases += 1
            }

            for sample in ["", "Text", "\n", "\r", "\r\n", "a\n\nb\n", "a\u{2028}b", "日本語\n\n"] {
                check(sample)
            }
            for count in 0...(preview.lineLimit + 2) {
                for separator in ["\n", "\r\n", "\n\n", "文\n", "\n明日"] {
                    check(String(repeating: separator, count: count))
                }
            }
            for count in (preview.characterBudget - 1)...(preview.characterBudget + 1) {
                for unit in ["a", "日", "か\u{3099}", "👨‍👩‍👧‍👦", "🇯🇵", "\r\n"] {
                    let text = String(repeating: unit, count: count)
                    check(text)
                    check(text + "\n")
                }
            }
            // A combining mark can extend the last ASCII letter even at the
            // character budget. CRLF is one grapheme, not a separate LF.
            for count in (preview.characterBudget - 2)...(preview.characterBudget + 1) {
                let prefix = String(repeating: "e", count: count)
                for suffix in ["\u{301}", "\u{301}e", "\r\n", "\n", "🇯🇵", "👩‍⚕️"] {
                    check(prefix + suffix)
                }
            }
            let exact = String(repeating: "日", count: preview.characterBudget)
            precondition(!preview.needsExpansion(exact))
            precondition(preview.needsExpansion(exact + "日"))
            precondition(!preview.needsExpansion(String(repeating: "\n", count: preview.lineLimit - 1)))
            precondition(preview.needsExpansion(String(repeating: "\n", count: preview.lineLimit)))
            check(String(repeating: "長い音声入力です。", count: 10_000))
        }
        print("History preview comparisons passed:", cases)
    }
}
