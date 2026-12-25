import Foundation

struct HistoryEntry: Identifiable, Codable, Hashable {
    var id = UUID()
    var date = Date()
    var raw: String
    var refined: String
    var mode: RefineMode
    var model: String

    fileprivate func matches(_ other: HistoryEntry) -> Bool {
        id == other.id && date == other.date && mode == other.mode &&
            raw.utf8.elementsEqual(other.raw.utf8) && refined.utf8.elementsEqual(other.refined.utf8) &&
            model.utf8.elementsEqual(other.model.utf8)
    }
}

/// A search belongs to one view. Cache positions only so deleting a transcript
/// does not leave a second copy of its text in a previous result.
struct HistorySearch {
    var text = "" {
        didSet { cache = Cache() }
    }

    private final class Cache {
        var match: (revision: UUID, locale: Locale, indices: [Int])?
    }
    private var cache = Cache()

    @MainActor
    func results(in store: HistoryStore) -> [HistoryEntry] {
        let entries = store.entries
        guard !text.isEmpty else { return entries }
        let locale = Locale.current
        if let match = cache.match, match.revision == store.revision, match.locale == locale {
            return match.indices.map { entries[$0] }
        }
        let indices = entries.indices.filter { index in
            entries[index].raw.localizedCaseInsensitiveContains(text) ||
            entries[index].refined.localizedCaseInsensitiveContains(text)
        }
        cache.match = (store.revision, locale, indices)
        return indices.map { entries[$0] }
    }
}

@MainActor
final class HistoryStore: ObservableObject {
    enum StorageIssue: Equatable {
        case unreadable, unsaved, conflict, deletionFailed(Set<UUID>)

        var isDeletion: Bool {
            if case .deletionFailed = self { return true }
            return false
        }

        var message: String {
            switch self {
            case .unreadable:
                return tr("以前の履歴を読み込めません。新しい履歴はメモリ内にのみ残っています。",
                          "Saved history is unavailable. New entries are only in memory.")
            case .conflict:
                return tr("同じ履歴がほかで変更されました。未保存の内容をコピーしてからアプリを開き直してください。",
                          "The same entry changed elsewhere. Copy your unsaved text before reopening the app.")
            case .unsaved:
                return tr("履歴の変更を保存できませんでした。", "Could not save history changes.")
            case .deletionFailed:
                return tr("削除できませんでした。履歴は残っています。",
                          "Deletion failed. History is unchanged.")
            }
        }
    }

    // Both replacing the list and refining an entry in place invalidate searches.
    fileprivate private(set) var revision = UUID()
    @Published private(set) var entries: [HistoryEntry] = [] {
        didSet { revision = UUID() }
    }
    @Published private(set) var storageIssue: StorageIssue?
    private(set) var refreshRevision = UUID()
    // The app can resume or refine its last take. Once another writer
    // replaces that take, its delayed callbacks no longer own the record.
    private var lastTake: (id: UUID, retired: Bool)?
    private let file: LocalJSONFile
    private static let cap = 300
    // Copy-on-write shares storage with entries until the next local edit.
    private var savedEntries: [HistoryEntry] = []

    init(directory: URL = SettingsStore.directory) {
        file = LocalJSONFile(url: directory.appendingPathComponent("history.json"))
        load()
    }

    private func load(quarantineCorrupt: Bool = true) {
        do {
            let saved = try file.load([HistoryEntry].self, quarantineCorrupt: quarantineCorrupt) ?? []
            savedEntries = saved
            // Pending entries were created in this session while the file was
            // inaccessible. Merge once, keeping their IDs for later refinements.
            let hasPending = !entries.isEmpty
            if hasPending {
                entries = Array((entries + saved).prefix(Self.cap))
            } else {
                entries = saved
            }
            if storageIssue != nil { storageIssue = nil }
            if hasPending { save() }
        } catch {
            if storageIssue != .unreadable { storageIssue = .unreadable }
        }
    }

    /// A successful local save has no pending edits. Only then can a new
    /// disk snapshot replace what is on screen. Keep unsaved drafts and
    /// failed deletions available for explicit recovery.
    func refreshIfChanged() {
        if storageIssue == .unreadable {
            load(quarantineCorrupt: false)
            return
        }
        guard storageIssue == nil else { return }
        do {
            guard try !file.isCurrent() else { return }
            let latest = try file.load([HistoryEntry].self, quarantineCorrupt: false) ?? []
            savedEntries = latest
            replaceVisibleEntries(latest)
        } catch {
            // Don't merge previously saved rows back as pending dictation
            // on retry. The current take still belongs to the recording UI.
            savedEntries = []
            replaceVisibleEntries([])
            storageIssue = .unreadable
        }
    }

    /// Check the captured version of the row just before Copy or Share.
    /// Never substitute a different transcript under an old button.
    func canUse(_ displayed: HistoryEntry) -> Bool {
        if storageIssue == nil { refreshIfChanged() }
        guard entries.contains(where: { $0.matches(displayed) }) else { return false }
        // The user must be able to recover unsaved text. For unchanged
        // rows blocked behind a failed save, still require a current file.
        if storageIssue != nil && savedEntries.contains(where: { $0.matches(displayed) }) {
            return (try? file.isCurrent()) == true
        }
        return true
    }

    private func replaceVisibleEntries(_ latest: [HistoryEntry]) {
        if let take = lastTake, !take.retired,
           let original = entries.first(where: { $0.id == take.id }),
           !latest.contains(where: { $0.matches(original) }) {
            lastTake?.retired = true
        }
        refreshRevision = UUID()
        entries = latest
    }

    func retry() {
        switch storageIssue {
        case .unreadable: load()
        case .unsaved, .conflict: save()
        case .deletionFailed(let ids): delete(ids: ids)
        case nil: break
        }
    }

    /// 履歴に追加してエントリ ID を返す。refined は空でもよい(音声入力のみの保全)
    @discardableResult
    func add(raw: String, refined: String, mode: RefineMode, model: String) -> UUID {
        let entry = HistoryEntry(raw: raw, refined: refined, mode: mode, model: model)
        lastTake = (entry.id, false)
        var next = entries
        next.insert(entry, at: 0)
        if next.count > Self.cap { next.removeLast(next.count - Self.cap) }
        entries = next
        save()
        return entry.id
    }

    private func writableIndex(for id: UUID) -> Int? {
        if let take = lastTake, take.id == id, take.retired { return nil }
        return entries.firstIndex { $0.id == id }
    }

    /// 変換完了時に、先に保存しておいた音声入力エントリへ変換結果を書き込む
    func updateRefined(id: UUID, refined: String, mode: RefineMode, model: String) {
        guard let index = writableIndex(for: id) else { return }
        var entry = entries[index]
        // Preserve the user's exact Unicode representation, even for canonically
        // equivalent strings. A previous save failure must still be retried.
        if entry.mode == mode, entry.model.utf8.elementsEqual(model.utf8),
           entry.refined.utf8.elementsEqual(refined.utf8) {
            if let storageIssue, !storageIssue.isDeletion { retry() }
            return
        }
        entry.refined = refined
        entry.mode = mode
        entry.model = model
        entries[index] = entry
        save()
    }

    /// 再開セッションの終了時に、同じエントリの音声入力を延長後の内容へ更新する。
    /// 日付を更新するので、新しい順の並びを保つため先頭へ移動する
    func updateRaw(id: UUID, raw: String) {
        guard let index = writableIndex(for: id) else { return }
        var next = entries
        var entry = next.remove(at: index)
        entry.raw = raw
        entry.date = Date()
        next.insert(entry, at: 0)
        entries = next
        save()
    }

    func delete(_ entry: HistoryEntry) {
        delete(ids: [entry.id])
    }

    func delete(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        let remaining = entries.filter { !ids.contains($0.id) }
        guard remaining.count != entries.count else {
            if storageIssue == .deletionFailed(ids) { storageIssue = nil }
            return
        }
        if storageIssue == .unreadable {
            // Only pending entries are visible. Never clear unseen records on disk.
            entries = remaining
            if let take = lastTake, ids.contains(take.id) { lastTake?.retired = true }
            load()
            return
        }
        // Keep the current list until durable storage accepts the deletion.
        do {
            if let merged = try persist(remaining, removing: ids) {
                replaceVisibleEntries(merged)
            } else {
                entries = remaining
            }
            if let take = lastTake, ids.contains(take.id) { lastTake?.retired = true }
            if storageIssue != nil { storageIssue = nil }
        } catch {
            storageIssue = .deletionFailed(ids)
        }
    }

    func clear() {
        delete(ids: Set(entries.map(\.id)))
    }

    private func persist(_ proposal: [HistoryEntry], removing ids: Set<UUID> = []) throws -> [HistoryEntry]? {
        var reconciled: [HistoryEntry]?
        let encoder = JSONEncoder()
        try file.write(encoder.encode(proposal)) { [savedEntries] data in
            let current = try data.map { try JSONDecoder().decode([HistoryEntry].self, from: $0) } ?? []
            let merged = try Self.reconcile(saved: savedEntries, proposed: proposal, current: current, removing: ids)
            reconciled = merged
            return try encoder.encode(merged)
        }
        savedEntries = reconciled ?? proposal
        return reconciled
    }

    private static func reconcile(saved: [HistoryEntry], proposed: [HistoryEntry], current: [HistoryEntry],
                                  removing ids: Set<UUID>) throws -> [HistoryEntry] {
        func index(_ entries: [HistoryEntry]) throws -> [UUID: HistoryEntry] {
            var result: [UUID: HistoryEntry] = [:]
            for entry in entries {
                guard result.updateValue(entry, forKey: entry.id) == nil else { throw LocalJSONFile.Conflict() }
            }
            return result
        }

        let base = try index(saved)
        guard Set(proposed.map(\.id)).count == proposed.count else { throw LocalJSONFile.Conflict() }
        var remaining = try index(current)
        // Clear only the IDs the user confirmed, never an unseen new recording.
        for id in ids { remaining[id] = nil }
        var inserted = false
        var resumed = false
        for change in proposed {
            if let original = base[change.id] {
                guard !change.matches(original) else { continue }
                // A late refinement must not recreate a recording deleted elsewhere.
                guard let latest = remaining[change.id] else { continue }
                guard latest.matches(original) || latest.matches(change) else { throw LocalJSONFile.Conflict() }
                if change.date != original.date { resumed = true }
            } else {
                guard remaining[change.id] == nil else { throw LocalJSONFile.Conflict() }
                inserted = true
            }
            remaining[change.id] = change
        }
        var result = proposed.filter { base[$0.id] == nil }
        result += current.compactMap { remaining[$0.id] }
        if inserted || resumed {
            result.sort { $0.date > $1.date }
        }
        if inserted && result.count > cap { result.removeLast(result.count - cap) }
        return result
    }

    private func save() {
        if storageIssue == .unreadable {
            load()
            return
        }
        do {
            if let merged = try persist(entries) { replaceVisibleEntries(merged) }
            if storageIssue == .unsaved || storageIssue == .conflict { storageIssue = nil }
        } catch is LocalJSONFile.Conflict {
            if storageIssue != .conflict { storageIssue = .conflict }
        } catch {
            if storageIssue != .unsaved { storageIssue = .unsaved }
        }
    }
}
