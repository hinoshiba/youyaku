import Combine
import Foundation

// Exercise production stores in a unique temporary directory. Never open app data.
@main
@MainActor
enum TestLocalStorage {
    private static let fm = FileManager.default

    static func main() throws {
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        try sessions(in: root.appendingPathComponent("sessions"))
        try search(in: root.appendingPathComponent("search"))
        try inaccessibleStart(in: root.appendingPathComponent("start"))
        try failedChanges(in: root.appendingPathComponent("changes"))
        try blockedBackup(in: root.appendingPathComponent("blocked"))
        try corruptFiles(in: root.appendingPathComponent("corrupt"))
        print("Local history and settings checks passed")
    }

    private static func search(in directory: URL) throws {
        let store = HistoryStore(directory: directory)
        let rawID = store.add(raw: "EARLY", refined: "", mode: .raw, model: "-")
        let refinedID = store.add(raw: "later", refined: "か\u{3099}", mode: .clean, model: "test")
        var search = HistorySearch()
        precondition(search.results(in: store) == store.entries)
        search.text = "early"
        precondition(search.results(in: store).map(\.id) == [rawID])
        var other = search
        other.text = "が"
        precondition(other.results(in: store).map(\.id) == [refinedID])
        precondition(search.results(in: store).map(\.id) == [rawID])

        store.updateRefined(id: refinedID, refined: "Early", mode: .clean, model: "test")
        precondition(other.results(in: store).isEmpty)
        precondition(search.results(in: store).map(\.id) == [refinedID, rawID])
        store.updateRaw(id: rawID, raw: "early, updated")
        precondition(search.results(in: store).map(\.id) == [rawID, refinedID])
        store.updateRaw(id: rawID, raw: "changed")
        precondition(search.results(in: store).map(\.id) == [refinedID])

        try blocked(directory) {
            store.delete(ids: [refinedID])
            precondition(store.storageIssue == .deletionFailed([refinedID]))
            precondition(search.results(in: store).map(\.id) == [refinedID])
        }
        store.retry()
        precondition(search.results(in: store).isEmpty)
        let added = store.add(raw: "EARLY", refined: "", mode: .raw, model: "-")
        precondition(search.results(in: store).map(\.id) == [added])
        let empty = HistoryStore(directory: directory.appendingPathComponent("other"))
        precondition(search.results(in: empty).isEmpty)
        precondition(search.results(in: store).map(\.id) == [added])
        search.text = ""
        precondition(search.results(in: store) == store.entries)
    }

    // Temporarily make a path inaccessible without changing process permissions.
    private static func blocked(_ directory: URL, perform: () throws -> Void) throws {
        let saved = directory.appendingPathExtension("saved")
        try fm.moveItem(at: directory, to: saved)
        try Data([1]).write(to: directory)
        defer {
            try? fm.removeItem(at: directory)
            try? fm.moveItem(at: saved, to: directory)
        }
        try perform()
    }

    private static func sessions(in directory: URL) throws {
        let store = HistoryStore(directory: directory)
        precondition(store.entries.isEmpty && store.storageIssue == nil)
        let first = store.add(raw: "early", refined: "", mode: .raw, model: "-")
        let second = store.add(raw: "later", refined: "", mode: .raw, model: "-")
        var changes = 0
        let observer = store.$entries.dropFirst().sink { _ in changes += 1 }
        defer { observer.cancel() }
        store.updateRaw(id: first, raw: "resumed")
        store.updateRefined(id: first, refined: "が", mode: .clean, model: "test")
        precondition(changes == 2)
        store.updateRefined(id: first, refined: "が", mode: .clean, model: "test")
        store.updateRefined(id: UUID(), refined: "", mode: .raw, model: "-")
        precondition(changes == 2)
        let decomposed = "か\u{3099}"
        store.updateRefined(id: first, refined: decomposed, mode: .clean, model: "test")
        precondition(changes == 3)
        let reloaded = HistoryStore(directory: directory)
        precondition(reloaded.entries.map(\.id) == [first, second])
        precondition(reloaded.entries[0].raw == "resumed")
        precondition(reloaded.entries[0].refined.utf8.elementsEqual(decomposed.utf8))
        reloaded.delete(reloaded.entries[0])
        precondition(HistoryStore(directory: directory).entries.map(\.id) == [second])

        let entries = (0..<300).map { HistoryEntry(raw: String($0), refined: "", mode: .raw, model: "-") }
        let url = directory.appendingPathComponent("history.json")
        try JSONEncoder().encode(entries).write(to: url)
        let full = HistoryStore(directory: directory)
        let latest = full.add(raw: "latest", refined: "", mode: .raw, model: "-")
        let capped = HistoryStore(directory: directory).entries
        precondition(capped.map(\.id) == [latest] + entries.dropLast().map(\.id))
        try checkPrivate(url)
        full.delete(ids: [latest, entries[0].id])
        precondition(HistoryStore(directory: directory).entries.count == 298)
        full.clear()
        precondition(HistoryStore(directory: directory).entries.isEmpty)
    }

    private static func inaccessibleStart(in directory: URL) throws {
        let original = HistoryStore(directory: directory)
        let old = original.add(raw: "earlier", refined: "", mode: .raw, model: "-")
        let settings = SettingsStore(directory: directory)
        settings.value.vocabularyTerms = ["example"]
        settings.saveNow()
        let url = directory.appendingPathComponent("settings.json")
        try checkPrivate(url)
        let saved = try Data(contentsOf: url)
        var pending: HistoryStore!
        var newID: UUID!
        var temporary: SettingsStore!
        try blocked(directory) {
            pending = HistoryStore(directory: directory)
            precondition(pending.storageIssue == .unreadable)
            let remove = pending.add(raw: "discard", refined: "", mode: .raw, model: "-")
            pending.delete(ids: [remove])
            newID = pending.add(raw: "new", refined: "", mode: .raw, model: "-")
            pending.updateRaw(id: newID, raw: "resumed")
            precondition(pending.entries.map(\.id) == [newID] && pending.storageIssue == .unreadable)
            temporary = SettingsStore(directory: directory)
            precondition(temporary.storageIssue == .unreadable)
            temporary.value.vocabularyTerms = ["temporary"]
        }
        temporary.saveNow()
        let after = try Data(contentsOf: url)
        precondition(after == saved && SettingsStore(directory: directory).value.vocabularyTerms == ["example"])
        pending.updateRefined(id: newID, refined: "completed", mode: .command, model: "test")
        pending.retry()
        precondition(pending.storageIssue == nil)
        let recovered = HistoryStore(directory: directory).entries
        precondition(recovered.map(\.id) == [newID, old])
        precondition(recovered[0].raw == "resumed" && recovered[0].refined == "completed")
    }

    private static func failedChanges(in directory: URL) throws {
        let store = HistoryStore(directory: directory)
        let id = store.add(raw: "earlier", refined: "", mode: .raw, model: "-")
        let settings = SettingsStore(directory: directory)
        try blocked(directory) {
            store.updateRefined(id: id, refined: "retry", mode: .clean, model: "test")
            precondition(store.storageIssue == .unsaved)
            settings.value.vocabularyTerms = ["new"]
            settings.saveNow()
            precondition(settings.storageIssue == .unsaved)
        }
        store.updateRefined(id: id, refined: "retry", mode: .clean, model: "test")
        precondition(store.storageIssue == nil)
        precondition(HistoryStore(directory: directory).entries.first?.refined == "retry")
        settings.saveNow()
        precondition(settings.storageIssue == nil)
        precondition(SettingsStore(directory: directory).value.vocabularyTerms == ["new"])
        try blocked(directory) {
            store.clear()
            precondition(store.entries.map(\.id) == [id] && store.storageIssue == .deletionFailed([id]))
        }
        precondition(HistoryStore(directory: directory).entries.map(\.id) == [id])
        let newer = store.add(raw: "kept", refined: "", mode: .raw, model: "-")
        store.retry()
        precondition(store.storageIssue == nil)
        precondition(HistoryStore(directory: directory).entries.map(\.id) == [newer])
    }

    private static func blockedBackup(in directory: URL) throws {
        // A privileged test process can write through a read-only directory.
        guard geteuid() != 0 else { return }
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        let file = directory.appendingPathComponent("history.json")
        let original = Data("invalid JSON".utf8)
        try original.write(to: file)
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        let store = HistoryStore(directory: directory)
        store.add(raw: "pending", refined: "", mode: .raw, model: "-")
        let unchanged = try Data(contentsOf: file)
        precondition(store.storageIssue == .unreadable && unchanged == original)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        store.retry()
        precondition(store.storageIssue == nil)
        precondition(HistoryStore(directory: directory).entries.first?.raw == "pending")
    }

    private static func corruptFiles(in directory: URL) throws {
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        let invalid = Data("invalid JSON".utf8)
        for _ in 0..<2 {
            try invalid.write(to: directory.appendingPathComponent("history.json"))
            let store = HistoryStore(directory: directory)
            precondition(store.entries.isEmpty && store.storageIssue == nil)
            store.add(raw: "replacement", refined: "", mode: .raw, model: "-")
        }
        let names = try fm.contentsOfDirectory(atPath: directory.path)
        let backups = names.filter { $0.hasPrefix("history.json.corrupt-") }
        precondition(backups.count == 2 && names.count == 3)
        for name in backups {
            let url = directory.appendingPathComponent(name)
            let bytes = try Data(contentsOf: url)
            precondition(bytes == invalid)
            try checkPrivate(url)
        }
        let settings = directory.appendingPathComponent("settings.json")
        try fm.createDirectory(at: settings, withIntermediateDirectories: false)
        let store = SettingsStore(directory: directory)
        precondition(store.storageIssue == .unreadable)
        store.saveNow()
        var isDirectory: ObjCBool = false
        precondition(fm.fileExists(atPath: settings.path, isDirectory: &isDirectory) && isDirectory.boolValue)
    }

    private static func checkPrivate(_ url: URL) throws {
        let attributes = try fm.attributesOfItem(atPath: url.path)
        precondition((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }
}
