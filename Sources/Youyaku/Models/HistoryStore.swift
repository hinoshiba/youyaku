import Foundation

struct HistoryEntry: Identifiable, Codable, Hashable {
    var id = UUID()
    var date = Date()
    var raw: String
    var refined: String
    var mode: RefineMode
    var model: String
}

@MainActor
final class HistoryStore: ObservableObject {
    enum StorageIssue: Equatable {
        case unreadable, unsaved, deletionFailed(Set<UUID>)

        var isDeletion: Bool {
            if case .deletionFailed = self { return true }
            return false
        }

        var message: String {
            switch self {
            case .unreadable:
                return tr("以前の履歴を読み込めません。新しい履歴はメモリ内にのみ残っています。",
                          "Saved history is unavailable. New entries are only in memory.")
            case .unsaved:
                return tr("履歴の変更を保存できませんでした。", "Could not save history changes.")
            case .deletionFailed:
                return tr("削除できませんでした。履歴は残っています。",
                          "Deletion failed. History is unchanged.")
            }
        }
    }

    @Published private(set) var entries: [HistoryEntry] = []
    @Published private(set) var storageIssue: StorageIssue?
    private let file: LocalJSONFile
    private static let cap = 300

    init(directory: URL = SettingsStore.directory) {
        file = LocalJSONFile(url: directory.appendingPathComponent("history.json"))
        load()
    }

    private func load() {
        do {
            let saved = try file.load([HistoryEntry].self) ?? []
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

    func retry() {
        switch storageIssue {
        case .unreadable: load()
        case .unsaved: save()
        case .deletionFailed(let ids): delete(ids: ids)
        case nil: break
        }
    }

    /// 履歴に追加してエントリ ID を返す。refined は空でもよい(音声入力のみの保全)
    @discardableResult
    func add(raw: String, refined: String, mode: RefineMode, model: String) -> UUID {
        let entry = HistoryEntry(raw: raw, refined: refined, mode: mode, model: model)
        var next = entries
        next.insert(entry, at: 0)
        if next.count > Self.cap { next.removeLast(next.count - Self.cap) }
        entries = next
        save()
        return entry.id
    }

    /// 変換完了時に、先に保存しておいた音声入力エントリへ変換結果を書き込む
    func updateRefined(id: UUID, refined: String, mode: RefineMode, model: String) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        var entry = entries[index]
        // Preserve the user's exact Unicode representation, even for canonically
        // equivalent strings. A previous save failure must still be retried.
        if entry.mode == mode, entry.model.utf8.elementsEqual(model.utf8),
           entry.refined.utf8.elementsEqual(refined.utf8) {
            if storageIssue == .unsaved || storageIssue == .unreadable { retry() }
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
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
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
            load()
            return
        }
        // Keep the current list until durable storage accepts the deletion.
        do {
            try file.write(JSONEncoder().encode(remaining))
            entries = remaining
            if storageIssue != nil { storageIssue = nil }
        } catch {
            storageIssue = .deletionFailed(ids)
        }
    }

    func clear() {
        delete(ids: Set(entries.map(\.id)))
    }

    private func save() {
        if storageIssue == .unreadable {
            load()
            return
        }
        do {
            try file.write(JSONEncoder().encode(entries))
            if storageIssue == .unsaved { storageIssue = nil }
        } catch {
            if storageIssue != .unsaved { storageIssue = .unsaved }
        }
    }
}
