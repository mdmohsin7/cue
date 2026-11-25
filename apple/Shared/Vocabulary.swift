import Foundation

struct Spelling: Codable, Equatable {
    let heard: String
    let spelling: String
    let updated: Int64

    static let word = #"[\p{L}\p{M}\p{N}_]+(?:['’\-][\p{L}\p{M}\p{N}_]+)*"#
    private static let words = try! NSRegularExpression(pattern: word)
    static func suggestion(before: String, after: String) -> Spelling? {
        let original = before as NSString, edited = after as NSString
        let old = words.matches(in: before, range: NSRange(location: 0, length: original.length)).map(\.range)
        let new = words.matches(in: after, range: NSRange(location: 0, length: edited.length)).map(\.range)
        var start = 0, endOld = old.count, endNew = new.count
        while start < min(endOld, endNew), original.substring(with: old[start]) == edited.substring(with: new[start]) { start += 1 }
        while start < min(endOld, endNew), original.substring(with: old[endOld-1]) == edited.substring(with: new[endNew-1]) {
            endOld -= 1
            endNew -= 1
        }
        guard (1...3).contains(endOld-start), (1...3).contains(endNew-start) else { return nil }
        let fromRange = NSUnionRange(old[start], old[endOld-1])
        let toRange = NSUnionRange(new[start], new[endNew-1])
        let from = original.substring(with: fromRange), spelling = edited.substring(with: toRange)
        let heard = from.lowercased()
        guard heard.utf16.count <= 80, spelling.utf16.count <= 80,
              old[start..<endOld].map({ original.substring(with: $0) }).joined(separator: " ") == from,
              new[start..<endNew].map({ edited.substring(with: $0) }).joined(separator: " ") == spelling,
              original.replacingCharacters(in: fromRange, with: spelling) == after else { return nil }
        return Spelling(heard: heard, spelling: spelling, updated: 0)
    }

    static func apply(_ rules: [Spelling], to text: String) -> String {
        let active = rules.filter { !$0.spelling.isEmpty }
        guard !active.isEmpty else { return text }
        let values = Dictionary(uniqueKeysWithValues: active.map { ($0.heard, $0.spelling) })
        let alternatives = values.keys.sorted { $0.count > $1.count }.map {
            $0.split(separator: " ").map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: #"[ \t]+"#)
        }.joined(separator: "|")
        let boundary = #"[\p{L}\p{N}\p{M}_'’\-]"#
        guard let regex = try? NSRegularExpression(pattern: "(?<!"+boundary+")(?:"+alternatives+")(?!"+boundary+")", options: .caseInsensitive) else { return text }
        let result = NSMutableString(string: text)
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            let key = (text as NSString).substring(with: match.range).lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            if let value = values[key] { result.replaceCharacters(in: match.range, with: value) }
        }
        return result as String
    }
}

enum Vocabulary {
    private static func key(_ scope: String?) -> String { "jotring.spellings." + (scope ?? "local") }
    static func rules(_ scope: String?) -> [Spelling] {
        guard let data = UserDefaults.standard.data(forKey: key(scope)) else { return [] }
        return (try? JSONDecoder().decode([Spelling].self, from: data)) ?? []
    }
    static func merge(_ changes: [Spelling], scope: String?) {
        var entries = Dictionary(uniqueKeysWithValues: rules(scope).map { ($0.heard, $0) })
        for item in changes {
            if let old = entries[item.heard], old.updated > item.updated ||
                (old.updated == item.updated && !old.spelling.utf16.lexicographicallyPrecedes(item.spelling.utf16)) { continue }
            entries[item.heard] = item
        }
        if let data = try? JSONEncoder().encode(Array(entries.values)) { UserDefaults.standard.set(data, forKey: key(scope)) }
    }
    static func adoptGuestRules(scope: String) {
        let guest = rules(nil)
        guard !guest.isEmpty else { return }
        merge(guest, scope: scope)
        UserDefaults.standard.removeObject(forKey: key(nil))
    }
    static func remember(_ item: Spelling, scope: String?) {
        let previous = rules(scope).first { $0.heard == item.heard }?.updated ?? 0
        merge([Spelling(heard: item.heard, spelling: item.spelling,
                        updated: max(previous + 1, Int64(Date().timeIntervalSince1970 * 1000)))], scope: scope)
    }
}

struct VocabularyPage: Codable { let rules: [Spelling] }
