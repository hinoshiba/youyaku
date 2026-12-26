import Combine
import Darwin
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
        refinementSelection()
        try refreshedHistory(in: root.appendingPathComponent("refresh"))
        try pendingHistory(in: root.appendingPathComponent("pending"))
        try concurrentEdits(in: root.appendingPathComponent("concurrent"))
        try redirectedFiles(in: root.appendingPathComponent("redirected"))
        try retryWhileLocked(in: root.appendingPathComponent("lock"))
        try legacySettings(in: root.appendingPathComponent("legacy"))
        try sessions(in: root.appendingPathComponent("sessions"))
        try search(in: root.appendingPathComponent("search"))
        try inaccessibleStart(in: root.appendingPathComponent("start"))
        try failedChanges(in: root.appendingPathComponent("changes"))
        try blockedBackup(in: root.appendingPathComponent("blocked"))
        try corruptFiles(in: root.appendingPathComponent("corrupt"))
        print("Local history and settings checks passed")
    }

    private static func refreshedHistory(in directory: URL) throws {
        let store = HistoryStore(directory: directory)
        let id = store.add(raw: "original", refined: "が", mode: .clean, model: "A")
        let displayed = store.entries[0]
        let stamp = store.refreshRevision
        var publications = 0
        let observer = store.$entries.dropFirst().sink { _ in publications += 1 }
        defer { observer.cancel() }
        var search = HistorySearch()
        search.text = "original"
        precondition(search.results(in: store).count == 1)
        store.refreshIfChanged()
        precondition(store.canUse(displayed) && publications == 0 && store.refreshRevision == stamp)

        let other = HistoryStore(directory: directory)
        other.add(raw: "second", refined: "", mode: .raw, model: "-")
        precondition(store.canUse(displayed))
        precondition(store.entries.count == 2 && publications == 1 && store.refreshRevision != stamp)
        precondition(search.results(in: store).map(\.id) == [id])
        // An unrelated addition must not prevent the original take from finishing.
        store.updateRefined(id: id, refined: "ok", mode: .clean, model: "A")
        precondition(!store.canUse(displayed))
        precondition(HistoryStore(directory: directory).entries.last?.refined == "ok")

        other.refreshIfChanged()
        other.updateRaw(id: id, raw: "another take")
        let captured = store.entries.last!
        precondition(!store.canUse(captured))
        precondition(search.results(in: store).isEmpty)
        let newer = store.entries[0]
        precondition(newer.raw == "another take" && store.canUse(newer))
        store.updateRaw(id: id, raw: "late resume")
        store.updateRefined(id: id, refined: "late", mode: .clean, model: "B")
        precondition(store.entries.first == newer)
        precondition(HistoryStore(directory: directory).entries.first == newer)
        other.clear()
        precondition(!store.canUse(newer) && store.entries.isEmpty)

        let next = store.add(raw: "next", refined: "が", mode: .clean, model: "A")
        let composed = store.entries[0]
        other.refreshIfChanged()
        other.updateRefined(id: next, refined: "か\u{3099}", mode: .clean, model: "A")
        // Canonically identical text with different bytes needs a fresh tap.
        precondition(!store.canUse(composed) && store.canUse(store.entries[0]))

        let url = directory.appendingPathComponent("history.json")
        let previous = try Data(contentsOf: url)
        let invalid = Data("partial input".utf8)
        try invalid.write(to: url, options: .atomic)
        store.refreshIfChanged()
        store.refreshIfChanged()
        precondition(store.entries.isEmpty && store.storageIssue == .unreadable)
        let preserved = try Data(contentsOf: url)
        precondition(preserved == invalid)
        try previous.write(to: url, options: .atomic)
        store.refreshIfChanged()
        precondition(store.entries.map(\.id) == [next] && store.storageIssue == nil)
        try fm.removeItem(at: url)
        store.refreshIfChanged()
        precondition(store.entries.isEmpty && !fm.fileExists(atPath: url.path))
    }

    private static func pendingHistory(in directory: URL) throws {
        let store = HistoryStore(directory: directory)
        let id = store.add(raw: "initial", refined: "", mode: .raw, model: "-")
        try blocked(directory) {
            store.updateRefined(id: id, refined: "draft", mode: .clean, model: "A")
            store.refreshIfChanged()
            precondition(store.storageIssue == .unsaved && store.canUse(store.entries[0]))
        }
        let other = HistoryStore(directory: directory)
        other.updateRaw(id: id, raw: "external")
        store.retry()
        store.refreshIfChanged()
        precondition(store.storageIssue == .conflict && store.entries[0].refined == "draft")
        precondition(store.canUse(store.entries[0]))
        precondition(HistoryStore(directory: directory).entries.first?.raw == "external")

        try blocked(directory) {
            other.delete(ids: [id])
            other.refreshIfChanged()
            precondition(other.storageIssue == .deletionFailed([id]) && other.entries.count == 1)
        }
        other.refreshIfChanged()
        precondition(other.storageIssue == .deletionFailed([id]) && other.canUse(other.entries[0]))
        other.retry()
        precondition(other.storageIssue == nil && other.entries.isEmpty)
    }

    private static func refinementSelection() {
        var request = AppSettings()
        request.builtinModelFile = "alpha.gguf"
        var current = request
        current.sounds.toggle()
        current.model = "inactive"
        precondition(current.usesSameRefiner(as: request))
        current.builtinModelFile = "other.gguf"
        precondition(!current.usesSameRefiner(as: request))
        current = request
        current.premises[0].text += "new instructions"
        precondition(!current.usesSameRefiner(as: request))
        current = request
        current.temperature += 0.1
        precondition(!current.usesSameRefiner(as: request))
        current = request
        current.refineMode = .raw
        precondition(!current.usesSameRefiner(as: request))
        request.refineMode = .raw
        current.builtinModelFile = nil
        precondition(current.usesSameRefiner(as: request))

        request.refineMode = .clean
        request.engine = .ollama
        precondition(!current.usesSameRefiner(as: request))
        request.model = "が"
        current = request
        current.model = "か\u{3099}"
        precondition(!current.usesSameRefiner(as: request))
        current = request
        current.ollamaHost = "https://example.invalid"
        precondition(!current.usesSameRefiner(as: request))
    }

    private static func concurrentEdits(in directory: URL) throws {
        let first = HistoryStore(directory: directory)
        let second = HistoryStore(directory: directory)
        let firstID = first.add(raw: "first", refined: "", mode: .raw, model: "-")
        let secondID = second.add(raw: "second", refined: "", mode: .raw, model: "-")
        precondition(second.entries.map(\.id) == [secondID, firstID])
        first.updateRefined(id: firstID, refined: "new", mode: .clean, model: "test")
        second.updateRaw(id: secondID, raw: "resumed")
        precondition(second.entries.map(\.raw) == ["resumed", "first"])
        precondition(second.entries.last?.refined == "new")

        let stale = HistoryStore(directory: directory)
        first.delete(ids: [firstID])
        stale.updateRefined(id: firstID, refined: "late", mode: .clean, model: "test")
        precondition(stale.entries.map(\.id) == [secondID])
        let thirdID = first.add(raw: "unseen", refined: "", mode: .raw, model: "-")
        stale.clear()
        precondition(stale.entries.map(\.id) == [thirdID])
        precondition(HistoryStore(directory: directory).entries.map(\.id) == [thirdID])

        // Canonically equivalent text can still be a conflicting edit.
        let left = HistoryStore(directory: directory)
        let right = HistoryStore(directory: directory)
        left.updateRefined(id: thirdID, refined: "が", mode: .clean, model: "a")
        right.updateRefined(id: thirdID, refined: "か\u{3099}", mode: .clean, model: "a")
        precondition(right.storageIssue == .conflict)
        right.retry()
        precondition(right.entries.first?.refined.utf8.elementsEqual("か\u{3099}".utf8) == true)
        let persisted = HistoryStore(directory: directory)
        precondition(persisted.entries.first?.refined.utf8.elementsEqual("が".utf8) == true)
        persisted.clear()
        right.retry()
        precondition(right.storageIssue == nil && right.entries.isEmpty)

        let a = SettingsStore(directory: directory)
        a.value.vocabularyTerms = ["initial"]
        a.saveNow()
        let b = SettingsStore(directory: directory)
        let file = directory.appendingPathComponent("settings.json")
        let inode = try fm.attributesOfItem(atPath: file.path)[.systemFileNumber] as? NSNumber
        b.saveNow()
        let unchanged = try fm.attributesOfItem(atPath: file.path)[.systemFileNumber] as? NSNumber
        precondition(inode != nil && unchanged == inode)
        a.value.vocabularyTerms = ["accepted"]
        a.saveNow()
        b.value.vocabularyTerms = ["stale"]
        b.saveNow()
        precondition(b.storageIssue == .conflict && b.value.vocabularyTerms == ["stale"])
        precondition(SettingsStore(directory: directory).value.vocabularyTerms == ["accepted"])
    }

    private static func redirectedFiles(in directory: URL) throws {
        let real = directory.appendingPathComponent("records")
        try fm.createDirectory(at: real, withIntermediateDirectories: true)
        let file = real.appendingPathComponent("history.json")
        let existing = Data("private".utf8)
        let other = directory.appendingPathComponent("unrelated")
        try existing.write(to: other)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: other.path)
        try fm.linkItem(at: other, to: file)
        precondition(HistoryStore(directory: real).storageIssue == .unreadable)
        let attributes = try fm.attributesOfItem(atPath: other.path)
        precondition((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o644)
        try fm.removeItem(at: file)
        try fm.createSymbolicLink(at: file, withDestinationURL: other)
        let linked = HistoryStore(directory: real)
        linked.add(raw: "pending", refined: "", mode: .raw, model: "-")
        precondition(linked.storageIssue == .unreadable)
        let unchanged = try Data(contentsOf: other)
        precondition(unchanged == existing)
        try fm.removeItem(at: file)
        linked.retry()
        precondition(linked.storageIssue == nil)
        let alias = directory.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: real)
        let redirected = HistoryStore(directory: alias)
        redirected.add(raw: "unrelated", refined: "", mode: .raw, model: "-")
        precondition(redirected.storageIssue == .unreadable)
        precondition(HistoryStore(directory: real).entries.map(\.raw) == ["pending"])
        try checkPrivate(file)
    }

    private static func retryWhileLocked(in directory: URL) throws {
        let history = HistoryStore(directory: directory)
        let saved = history.add(raw: "saved", refined: "", mode: .raw, model: "-")
        let file = directory.appendingPathComponent("history.json")
        let other = HistoryStore(directory: directory)
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY)
        precondition(fd >= 0)
        defer { close(fd) }
        precondition(flock(fd, LOCK_EX | LOCK_NB) == 0)
        let pending = history.add(raw: "pending", refined: "", mode: .raw, model: "-")
        precondition(history.storageIssue == .unsaved)
        precondition(HistoryStore(directory: directory).entries.map(\.id) == [saved])
        precondition(flock(fd, LOCK_UN) == 0)
        other.clear()
        history.retry()
        precondition(history.storageIssue == nil && history.entries.map(\.id) == [pending])

        // A new but unreadable file cannot be mistaken for an empty store.
        let damaged = Data("not a recording".utf8)
        try damaged.write(to: file, options: .atomic)
        history.clear()
        precondition(history.storageIssue == .deletionFailed([pending]))
        let unchanged = try Data(contentsOf: file)
        precondition(unchanged == damaged)
    }

    private static func legacySettings(in directory: URL) throws {
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("settings.json")
        try Data(#"{"vocabulary":"東京、京都,大阪","checkForUpdates":false}"#.utf8).write(to: url)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        let settings = SettingsStore(directory: directory)
        precondition(settings.value.vocabularyTerms == ["東京", "京都", "大阪"])
        try checkPrivate(url)
        settings.value.sounds = false
        settings.saveNow()
        let loaded = SettingsStore(directory: directory)
        precondition(!loaded.value.sounds && !loaded.value.checkForUpdates)
        precondition(loaded.value.vocabularyTerms == ["東京", "京都", "大阪"])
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
