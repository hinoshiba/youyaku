/// Keep the expansion button and the matching row's line limit in sync.
struct HistoryPreview: Sendable {
    static let main = HistoryPreview(lineLimit: 6, characterBudget: 360)
    static let original = HistoryPreview(lineLimit: 2, characterBudget: 120)

    let lineLimit: Int
    let characterBudget: Int

    func needsExpansion(_ text: String) -> Bool {
        // An ASCII prefix without CR has one Swift character per byte. A CR
        // can combine with LF, so leave that case to Character as well.
        text.utf8.withContiguousStorageIfAvailable { bytes in
            var lines = 1
            for (offset, byte) in bytes.enumerated() {
                if byte >= 128 || byte == 13 { return checkCharacters(text) }
                if offset >= characterBudget { return true }
                if byte == 10 {
                    lines += 1
                    if lines > lineLimit { return true }
                }
            }
            return false
        } ?? checkCharacters(text)
    }

    private func checkCharacters(_ text: String) -> Bool {
        // Limit the scan without splitting grapheme clusters. Count empty
        // lines, including a trailing newline, just as String.split did.
        if text.index(text.startIndex, offsetBy: characterBudget + 1, limitedBy: text.endIndex) != nil {
            return true
        }
        var lines = 1
        for character in text where character == "\n" {
            lines += 1
            if lines > lineLimit { return true }
        }
        return false
    }
}
