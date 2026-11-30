import Foundation

struct ModelItem: Decodable, Hashable {
    let provider, id, name: String
    var reference: String { "\(provider)/\(id)" }
    // Display names may change when the registry refreshes; the selection key does not.
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.provider == rhs.provider && lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(provider); hasher.combine(id) }
    func matches(_ query: String) -> Bool {
        query.isEmpty || reference.localizedCaseInsensitiveContains(query)
            || name.localizedCaseInsensitiveContains(query)
    }
}

struct ModelDirectory: Decodable { let id: String; let models: [ModelItem] }
struct ModelPickerState: Decodable { let current: ModelItem? }

struct QuestionOption: Decodable, Identifiable, Equatable, Hashable {
    let label, description: String
    let hasPreview: Bool
    var id: String { label }
}
struct Question: Decodable, Identifiable, Equatable, Hashable {
    let header, question: String
    let multiSelect: Bool
    let options: [QuestionOption]
    var id: String { question }
}
struct Questionnaire: Decodable, Identifiable, Equatable, Hashable {
    let toolCallId: String
    let questions: [Question]
    let readOnlyReason: String?
    var id: String { toolCallId }
}
struct QuestionAnswerEntry: Encodable {
    let questionIndex: Int
    let optionIndexes: [Int]?
    let text: String?
}
struct QuestionReceipt: Decodable {
    let requestId: String
    let status: String
    let code: String?
}
struct QuestionAnswerRequest: Encodable {
    let sessionId, toolCallId, requestId: String
    let answers: [QuestionAnswerEntry]
}

enum InputKind: String, Decodable { case command, message }
struct InputReceipt: Decodable { let kind: InputKind }

/// An exact command token, not a prefix of other commands such as /model-status.
func modelQuery(_ draft: String) -> String? {
    let text = draft.trimmingCharacters(in: .whitespacesAndNewlines), command = "/model"
    guard text.hasPrefix(command) else { return nil }
    let rest = text.dropFirst(command.count)
    guard rest.isEmpty || rest.first == " " else { return nil }
    return rest.trimmingCharacters(in: .whitespacesAndNewlines)
}

struct CommandItem: Decodable, Equatable {
    let name, description: String
    let argumentHint, source: String?

    var detail: String {
        let tagged = [source.map { "[\($0)]" }, description.isEmpty ? nil : description].compactMap { $0 }.joined(separator: " ")
        return [argumentHint, tagged.isEmpty ? nil : tagged].compactMap { $0 }.joined(separator: " — ")
    }
}

struct CommandDirectory: Decodable {
    let id: String
    let commandsRev: Int
    let commands: [CommandItem]
}

struct CommandMenu: Decodable {
    let prefix: String
    let items: [CommandItem]
    let offset, selectedIndex, total: Int

    var valid: Bool {
        commandQuery(prefix) != nil && (1...5).contains(items.count) && total >= items.count &&
            offset >= 0 && offset <= total - items.count && selectedIndex >= offset && selectedIndex - offset < items.count
    }
}

/// nil for ordinary drafts, paths and arguments; the empty query is the entire directory.
func commandQuery(_ draft: String) -> String? {
    guard draft.first == "/" else { return nil }
    let name = draft.dropFirst()
    guard !name.contains(where: { $0 == "/" || $0.isWhitespace }), !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
    return String(name)
}

// Same ordering as Pi 1.7's CombinedAutocompleteProvider + fuzzyMatch (UTF-16 indices, stable ties).
enum CommandMatcher {
    static func matches(_ items: [CommandItem], query: String) -> [CommandItem] {
        guard !query.isEmpty else { return items }
        let needle = Array(query.lowercased().utf16), swapped = swappedQuery(needle)
        func score(_ name: String) -> Double? {
            let text = Array(name.lowercased().utf16)
            if let primary = match(needle, text) { return primary }
            return swapped.flatMap { match($0, text) }.map { $0 + 5 }
        }
        var ranks: [(group: Int, score: Double, index: Int)] = []
        for (index, item) in items.enumerated() {
            let skill = item.name.hasPrefix("skill:")
            if let value = score(skill ? String(item.name.dropFirst(6)) : item.name) { ranks.append((0, value, index)) }
            else if skill, let value = score(item.name) { ranks.append((1, value, index)) }
        }
        return ranks.sorted { ($0.group, $0.score, $0.index) < ($1.group, $1.score, $1.index) }.map { items[$0.index] }
    }

    private static func swappedQuery(_ needle: [UInt16]) -> [UInt16]? {
        let digit: (UInt16) -> Bool = { (48...57).contains($0) }, letter: (UInt16) -> Bool = { (97...122).contains($0) }
        guard let first = needle.first else { return nil }
        let (firstGroup, secondGroup) = digit(first) ? (digit, letter) : (letter, digit)
        guard let split = needle.firstIndex(where: { !firstGroup($0) }), split > 0, needle[split...].allSatisfy(secondGroup) else { return nil }
        return Array(needle[split...] + needle[..<split])
    }

    private static func match(_ needle: [UInt16], _ text: [UInt16]) -> Double? {
        guard needle.count <= text.count else { return nil }
        func score<S: Sequence>(_ indices: S) -> Double where S.Element == Int {
            var value = 0.0, last = -1, run = 0
            for index in indices {
                if last == index - 1 { run += 1; value -= Double(run * 5) }
                else { run = 0; if last >= 0 { value += Double((index - last - 1) * 2) } }
                if index == 0 || [45, 95, 46, 47, 58].contains(text[index - 1]) { value -= 10 }
                value += Double(index) * 0.1; last = index
            }
            return value
        }
        var indices: [Int] = [], cursor = 0
        for ch in needle {
            guard let next = text[cursor...].firstIndex(of: ch) else { return nil }
            indices.append(next); cursor = next + 1
        }
        var best = score(indices)
        for start in 0...(text.count - needle.count) where text[start] == needle[0] {
            let range = start..<(start + needle.count)
            if text[range].elementsEqual(needle) { best = min(best, score(range)) }
        }
        return text == needle ? best - 100 : best
    }
}
