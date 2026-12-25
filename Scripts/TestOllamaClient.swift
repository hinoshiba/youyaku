import Foundation

@main
enum TestOllamaClient {
    @MainActor
    static func main() async {
        if !(await exercise()) { exit(1) }
    }

    @MainActor
    private static func exercise() async -> Bool {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = SettingsStore(directory: directory)
        let client = OllamaClient(settings: settings)
        let base = CommandLine.arguments[1]
        var failures = 0
        func check(_ passes: Bool, _ label: String) {
            if !passes {
                print("FAIL", label)
                failures += 1
            }
        }
        func chat() async throws -> String {
            var text = ""
            for try await chunk in client.chatStream(model: "fixture", system: "example",
                                                     prompt: "テスト", temperature: 0) {
                text += chunk
            }
            return text
        }
        func pull() async {
            client.pull("fixture")
            for _ in 0..<300 {
                if !client.isPulling { break }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            check(!client.isPulling, "pull completion")
        }
        func origin(_ address: String) -> OllamaOrigin? {
            URL(string: address).flatMap(OllamaOrigin.init)
        }
        let secure = origin("https://example.test/service")
        check(secure != nil && secure == origin("HTTPS://EXAMPLE.TEST:443/"), "default TLS port")
        check(origin("http://[::1]") != nil && origin("http://[::1]") == origin("http://[::1]:80/"), "IPv6")
        check(secure != origin("http://example.test:443/"), "scheme change")
        check(secure != origin("https://example.test:80/"), "port change")
        check(secure != origin("https://other.test"), "host change")
        for invalid in ["", "relative", "file:///unavailable", "http://", "ftp://example.test", "https://example.test:0"] {
            check(origin(invalid) == nil, "invalid endpoint")
        }
        for path in ["/direct", "/same", "/permanent"] {
            settings.value.ollamaHost = base + path
            await client.refresh()
            check(client.status == .running(version: "fixture"), "version " + path)
            check(client.installed.map(\.name) == ["fixture"], "tags " + path)
            let text = try? await chat()
            check(text == "確認", "chat " + path)
            await pull()
            check(client.lastError == nil, "pull " + path)
            await client.delete("fixture")
            check(client.lastError == nil, "delete " + path)
        }
        for path in ["/other", "/failure"] {
            settings.value.ollamaHost = base + path
            await client.refresh()
            check(!client.status.isRunning && client.installed.isEmpty, "unavailable " + path)
            await client.refreshModels()
            check(client.installed.isEmpty, "unavailable tags " + path)
            let text = try? await chat()
            check(text == nil, "blocked chat " + path)
            await pull()
            check(client.lastError != nil, "failed pull " + path)
            settings.value.ollamaHost = base + "/direct"
            await client.refresh()
            check(client.lastError == nil, "recovery " + path)
            settings.value.ollamaHost = base + path
            await client.delete("fixture")
            check(client.lastError != nil, "failed delete " + path)
        }
        settings.value.ollamaHost = "relative"
        let text = try? await chat()
        check(text == nil, "invalid host")
        if failures == 0 { print("Ollama transport fixtures passed") }
        return failures == 0
    }
}
