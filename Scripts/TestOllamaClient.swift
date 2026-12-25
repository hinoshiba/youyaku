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
        for path in ["/interrupted", "/empty", "/malformed", "/stream-error", "/error-at-end"] {
            settings.value.ollamaHost = base + "/direct"
            await client.refresh()
            check(client.lastError == nil, "reset " + path)
            settings.value.ollamaHost = base + path
            do {
                _ = try await chat()
                check(false, "chat accepted incomplete stream " + path)
            } catch {
                if path == "/stream-error" { check(error.localizedDescription == "server stopped", "server error") }
            }
            await pull()
            check(client.lastError != nil, "pull accepted incomplete stream " + path)
        }
        settings.value.ollamaHost = base + "/direct"
        await client.refresh()
        settings.value.ollamaHost = base + "/spaces"
        let padded = try? await chat()
        check(padded == "確認", "blank lines, CRLF and no trailing newline")
        await pull()
        check(client.lastError == nil, "padded pull")
        settings.value.ollamaHost = base + "/separators"
        let separators = try? await chat()
        check(separators == "A\u{2028}B\u{85}C\u{2029}D", "Unicode inside JSON strings")
        for path in ["/long-error", "/unknown-length", "/failure"] {
            settings.value.ollamaHost = base + path
            do {
                _ = try await chat()
                check(false, "HTTP error " + path)
            } catch {
                let description = error.localizedDescription
                if path == "/failure" {
                    check(description == "offline", "short HTTP diagnostic")
                } else {
                    check(description.contains("502") && description.count < 256, "bounded HTTP error " + path)
                }
            }
        }
        settings.value.ollamaHost = base + "/trailing"
        let finished = try? await chat()
        check(finished == "確認", "stop at the terminal record")
        await pull()
        check(client.lastError == nil, "stop at terminal status")
        settings.value.ollamaHost = base + "/hold"
        client.pull("fixture")
        for _ in 0..<300 {
            if client.pulls["fixture"]?.completed == 3 { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        check(client.pulls["fixture"]?.fraction == 0.75, "progress before cancellation")
        client.cancelPull("fixture")
        check(!client.isPulling, "cancel ongoing pull")
        settings.value.ollamaHost = base + "/retry"
        await pull()
        check(client.lastError == nil, "late failure after same-name retry")
        for completed: Int64 in [-1, .min, 101, .max] {
            check(PullProgress(total: 100, completed: completed).fraction == nil, "invalid progress")
        }
        check(PullProgress(total: .max, completed: .max).fraction == 1, "large progress")
        check(PullProgress(total: 4, completed: 3).fraction == 0.75, "valid progress")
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
