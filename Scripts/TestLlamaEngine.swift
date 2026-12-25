import Foundation

@main
enum TestLlamaEngine {
    static func main() async throws {
        let engine = LlamaEngine.shared
        defer { engine.unloadSync() }
        let root = URL(fileURLWithPath: CommandLine.arguments[1])

        func generate(_ name: String, tokens: Int = 5) async throws -> String {
            let url = root.appendingPathComponent(name + ".gguf")
            var text = ""
            for try await piece in engine.chatStream(
                modelPath: url.path, system: "", user: "入力", temperature: 0, maxTokens: tokens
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
        do {
            _ = try await generate("65537")
            preconditionFailure("Oversized pieces must not silently disappear")
        } catch is YouyakuError {
            let next = try await generate("1")
            precondition(next == "aaaaa")
        }
        print("Local inference passed for split UTF-8, resized pieces and error recovery")
    }
}
