import Foundation

@main
enum TestLlamaEngine {
    static func main() async throws {
        let engine = LlamaEngine.shared
        defer { engine.unloadSync() }
        let root = URL(fileURLWithPath: CommandLine.arguments[1])

        func generate(
            _ name: String, tokens: Int = 5, system: String = "", user: String = "入力"
        ) async throws -> String {
            let url = root.appendingPathComponent(name + ".gguf")
            var text = ""
            for try await piece in engine.chatStream(
                modelPath: url.path, system: system, user: user, temperature: 0, maxTokens: tokens
            ) {
                text += piece
            }
            return text
        }

        for size in [1, 511, 512, 513, 65_536] {
            let text = try await generate(String(size))
            precondition(text == String(repeating: "a", count: 5 * size), "Wrong output for \(size) bytes")
        }
        let long = try await generate("long")
        precondition(long == String(repeating: "き", count: 5 * 181))
        let split = try await generate("split", tokens: 15)
        precondition(split == String(repeating: "青", count: 5))
        // A malformed lead byte must not consume the start of a valid scalar.
        // Cutting the budget mid-scalar must match decoding the entire prefix.
        for (name, bytes) in [
            ("mixed", Array("Aé青🍵".utf8)),
            ("interrupted", [0xc2] + Array("青".utf8)),
        ] {
            let repeated = bytes + bytes
            for budget in 0...repeated.count {
                let expected = String(decoding: repeated.prefix(budget), as: UTF8.self)
                let result = try await generate(name, tokens: budget)
                precondition(result == expected, "Incorrect text at token limit \(budget) for \(name)")
            }
        }
        do {
            _ = try await generate("65537")
            preconditionFailure("Oversized pieces must not silently disappear")
        } catch is YouyakuError {
            let next = try await generate("1")
            precondition(next == "aaaaa")
        }
        print("Local inference passed for split UTF-8, resized pieces and error recovery")

        // This synthetic vocabulary uses one token per ASCII byte here.
        // The ChatML wrapper and special tokens add 52 to the user input.
        let largest = String(repeating: "x", count: 3_787)
        let accepted = try await generate("chatml", tokens: 1, user: largest)
        precondition(accepted == "a")
        for (context, input) in [
            ("", largest + "x"),
            ("", String(repeating: "あ", count: 6_000)),
            ("", "前半\0後半"),
            ("指示\0続き", "入力"),
        ] {
            do {
                _ = try await generate("chatml", tokens: 1, system: context, user: input)
                preconditionFailure("Invalid or oversized prompts must not produce a partial result")
            } catch let error as YouyakuError {
                precondition(error.message.contains("NUL") == (context + input).utf8.contains(0))
            }
        }
        let afterError = try await generate("chatml", system: "整形", user: "次の入力")
        precondition(afterError == "aaaaa")
        print("Local inference passed for ChatML limits, NUL rejection and recovery")

        // Replace the file without changing the path or byte count. The next
        // request must use the new contents and deletion must retire the model.
        let original = try Data(contentsOf: root.appendingPathComponent("1.gguf"))
        let replacement = try Data(contentsOf: root.appendingPathComponent("replacement.gguf"))
        precondition(original.count == replacement.count)
        let working = root.appendingPathComponent("working.gguf")
        try original.write(to: working, options: .atomic)
        let first = try await generate("working")
        precondition(first == "aaaaa")
        try replacement.write(to: working, options: .atomic)
        let changed = try await generate("working")
        precondition(changed == "bbbbb")
        try FileManager.default.removeItem(at: working)
        do {
            _ = try await generate("working")
            preconditionFailure("A deleted model must not serve another request")
        } catch is YouyakuError {
            try original.write(to: working, options: .atomic)
        }

        // Cancel a reader during generation, then use the same engine again.
        let interrupted = Task {
            var prefix = ""
            do {
                for try await piece in engine.chatStream(
                    modelPath: working.path, system: "", user: "入力", temperature: 0
                ) {
                    try Task.checkCancellation()
                    prefix += piece
                    if prefix == "aa" { withUnsafeCurrentTask { $0?.cancel() } }
                }
            } catch is CancellationError {}
            return prefix
        }
        let prefix = try await interrupted.value
        precondition(prefix == "aa")
        let recovered = try await generate("working")
        precondition(recovered == "aaaaa")
        print("Local inference passed for file replacement, deletion, cancellation and recovery")
    }
}
