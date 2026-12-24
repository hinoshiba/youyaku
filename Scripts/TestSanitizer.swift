import Foundation

@main
struct TestSanitizer {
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
        }
        let many = String(repeating: "x<think>...</think>", count: 10_000)
        precondition(Sanitizer.visible(many) == String(repeating: "x", count: 10_000))
        precondition(Sanitizer.clean("はい。\n**出力**： 「確認してください」") == "確認してください")
        precondition(Sanitizer.clean("Output: first\nOutput: second") == "second")
        precondition(Sanitizer.clean("Sure!\n```text\nHello\n```") == "Hello")
        precondition(Sanitizer.clean("<transcript>「A」と「B」</transcript>") == "「A」と「B」")
        print("Sanitizer checks passed")
    }
}
