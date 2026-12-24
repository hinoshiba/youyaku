import Foundation

@main
struct TestSanitizer {
    // Compare each publication with a full scan, including unfinished tags.
    private static func checkStream(_ parts: [String]) {
        var stream = Sanitizer.Stream()
        var raw = "", displayed = ""
        for token in parts {
            raw += token
            if stream.append(token) { displayed = stream.visible }
            precondition(displayed.utf8.elementsEqual(Sanitizer.visible(raw).utf8))
        }
        precondition(stream.cleaned.utf8.elementsEqual(Sanitizer.clean(raw).utf8))
    }

    private static func checkBoundaries(_ raw: String) {
        let scalars = raw.unicodeScalars
        checkStream(scalars.map(String.init))
        for split in scalars.indices {
            checkStream([String(scalars[..<split]), "", String(scalars[split...])])
        }
    }

    static func main() {
        let cases = [
            ("", ""),
            ("未完<think>hidden", "未完"),
            ("A<think>x</think>B<think>y</think>C", "ABC"),
            ("🎙️<think>x</think>日本語<think>y", "🎙️日本語"),
            ("a</think>b", "a</think>b"),
            ("<think>one</think><think>two</think>", ""),
            ("a<think>one</think>b<think>two</think>c<think>", "abc")
        ]
        for (raw, expected) in cases {
            precondition(Sanitizer.visible(raw) == expected)
            checkBoundaries(raw)
        }
        checkBoundaries("「A」<think>👨‍👩‍👦</think>カ\u{3099}と🌖")
        checkBoundaries("a<think>\u{301}b</think>\u{301}c")
        checkBoundaries("出力：\u{0600}<think>次</think>。")
        checkBoundaries("a<thin<think>hidden</think>k>b")
        precondition(Sanitizer.clean("a<thin<think>hidden</think>k>b") == "a<think>b")

        var hidden = Sanitizer.Stream()
        precondition(hidden.append("prefix<think>"))
        for _ in 0..<1_536 { precondition(!hidden.append("検討中")) }
        precondition(!hidden.append("</think>"))
        precondition(hidden.append("suffix"))
        precondition(hidden.cleaned == "prefixsuffix")
        let many = String(repeating: "x<think>...</think>", count: 10_000)
        precondition(Sanitizer.visible(many) == String(repeating: "x", count: 10_000))
        precondition(Sanitizer.clean("はい。\n**出力**： 「確認してください」") == "確認してください")
        precondition(Sanitizer.clean("Output: first\nOutput: second") == "second")
        precondition(Sanitizer.clean("Sure!\n```text\nHello\n```") == "Hello")
        precondition(Sanitizer.clean("<transcript>「A」と「B」</transcript>") == "「A」と「B」")
        print("Sanitizer checks passed")
    }
}
