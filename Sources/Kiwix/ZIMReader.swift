import Foundation
import KiwixBridge

struct ZIMInfo: Sendable {
    let title: String
    let hasFullText: Bool
}

struct ZIMHit: Sendable {
    let title: String
    let path: String
    let text: String
    enum Match: Int, Sendable {
        case exactTitle, relatedTitle, correctedTitle, fullText
    }

    let match: Match
}

enum ZIMReader {
    private static let stopWords: Set<String> = [
        "а", "в", "во", "где", "для", "за", "и", "из", "как", "какая", "какие", "какой", "какое",
        "какова", "каков", "когда", "кто", "ли", "на", "найди", "об", "от", "по", "поищи", "при",
        "про", "расскажи", "с", "сколько", "статья", "статью", "такое", "у", "что", "это",
        "a", "an", "and", "are", "about", "can", "find", "for", "how", "in", "is", "of", "on",
        "search", "tell", "the", "what", "when", "where", "which", "who", "with", "kiwix"
    ]

    static func inspect(_ url: URL) throws -> ZIMInfo {
        let archive = try SGZIMBridge.inspect(url)
        let title = archive.title.isEmpty ? url.deletingPathExtension().lastPathComponent : archive.title
        return ZIMInfo(title: title, hasFullText: archive.hasFullText)
    }

    static func search(_ url: URL, query: String, question: String? = nil, section: String? = nil,
                       limit: Int) throws -> [ZIMHit] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, limit > 0 else { return [] }
        let queryTerms = titleWords(query)
        guard !queryTerms.isEmpty else { return [] }
        let question = String((question ?? "").prefix(512))
        let context = titleWords(question)

        try Task.checkCancellation()
        func read(_ titles: [String], for titleQuery: [Substring], as match: ZIMHit.Match) throws -> [ZIMHit] {
            guard let first = titles.first else { return [] }
            try Task.checkCancellation()
            let focus = focusWords(section, question: context, query: titleQuery, title: first)
            let hits = try SGZIMBridge.read(url, titles: Array(titles.prefix(limit)), focus: focus)
            try Task.checkCancellation()
            return hits.map { ZIMHit(title: $0.title, path: $0.path, text: $0.text, match: match) }
        }

        let titles = candidateTitles(url, query: query, context: context)
        if titles.first.map(titleWords) == queryTerms {
            let hits = try read(titles, for: queryTerms, as: .exactTitle)
            if !hits.isEmpty { return hits }
        }

        // Try each clearly separated subject only when they all resolve to distinct
        // articles. An exact whole title takes priority over splitting on a conjunction.
        if let subjects = comparisonSubjects(query) {
            var resolved = [ZIMHit]()
            for subject in subjects {
                try Task.checkCancellation()
                let terms = titleWords(subject)
                let candidates = candidateTitles(url, query: subject, context: context, wholeTitle: true)
                let title = candidates.count == 1 ? candidates.first
                    : candidates.isEmpty ? recoveredTitle(url, query: terms, question: context) : nil
                guard let title,
                      let hit = try read([title], for: terms, as: .relatedTitle).first,
                      !resolved.contains(where: { $0.path == hit.path }) else { break }
                resolved.append(hit)
            }
            if resolved.count == subjects.count { return Array(resolved.prefix(limit)) }
        }

        let hits = try read(titles, for: queryTerms, as: .relatedTitle)
        if !hits.isEmpty { return hits }
        try Task.checkCancellation()
        if let recovered = recoveredTitle(url, query: queryTerms, question: context) {
            let hits = try read([recovered], for: queryTerms, as: .correctedTitle)
            if !hits.isEmpty { return hits }
        }

        // A change of alphabet can indicate a translated query. Recover only a
        // single subject explicitly named or uniquely identifiable in the question.
        let quotes = quotedTitles(in: question)
        if let sourceScript = script(of: context), let targetScript = script(of: queryTerms),
           sourceScript != targetScript, quotes.count <= 1,
           queryTerms.filter({ !stopWords.contains(String($0)) }).count >= 2,
           comparisonSubjects(query) == nil {
            try Task.checkCancellation()
            let namedContext = candidateTitles(url, query: question, context: context, uniqueContext: true)
            if let quote = quotes.first {
                let matches = candidateTitles(url, query: quote, context: context, wholeTitle: true)
                if matches.count == 1, namedContext == matches {
                    let hits = try read(matches, for: titleWords(quote), as: .correctedTitle)
                    if !hits.isEmpty { return hits }
                }
            } else if namedContext.count == 1 {
                let hits = try read(namedContext, for: context, as: .correctedTitle)
                if !hits.isEmpty { return hits }
            }
        }

        try Task.checkCancellation()
        let terms = queryTerms.filter { !stopWords.contains(String($0)) }
        let keywords = terms.isEmpty ? query : terms.joined(separator: " ")
        let focus = focusWords(section, question: context, query: queryTerms, title: "")
        let results = try SGZIMBridge.search(url, query: keywords, focus: focus, limit: limit)
        try Task.checkCancellation()
        return results.map { ZIMHit(title: $0.title, path: $0.path, text: $0.text, match: .fullText) }
    }

    private static func titleWords(_ text: String) -> [Substring] {
        text.lowercased().replacingOccurrences(of: "ё", with: "е")
            .split { !$0.isLetter && !$0.isNumber }
    }

    static func matchesTitle(_ title: String, terms: [Substring]) -> Bool {
        let words = titleWords(title)
        guard !words.isEmpty, title.count >= 4, words.count <= terms.count else { return false }
        return containsPhrase(words, in: terms, using: inflectedMatch)
    }

    private static func inflectedMatch(_ word: Substring, _ term: Substring) -> Bool {
        if word == term { return true }
        let common = word.commonPrefix(with: term).count
        guard common >= 4 else { return false }
        let endings: Set<Substring> = ["", "а", "я", "у", "ю", "е", "ы", "и", "о", "ь", "ей", "ой",
                                         "ом", "ем", "ов", "ев", "ам", "ям", "ах", "ях", "ая", "ую", "ое", "ые", "ый", "ий"]
        return endings.contains(word.dropFirst(common)) && endings.contains(term.dropFirst(common))
    }

    private enum Script {
        case cyrillic, latin
    }

    private static func script(of terms: [Substring]) -> Script? {
        let words = terms.filter { $0 != "kiwix" }.joined(separator: " ")
        let cyrillic = words.range(of: "\\p{Cyrillic}", options: .regularExpression) != nil
        let latin = words.range(of: "\\p{Latin}", options: .regularExpression) != nil
        if cyrillic && !latin { return .cyrillic }
        if latin && !cyrillic { return .latin }
        return nil
    }

    private static let quotedNames = #/«([^»]+)»|“([^”]+)”|"([^"]+)"/#
    private static let conjunction = #/(?i)\s+(?:и|and|vs\.?|против)\s+/#

    private static func quotedTitles(in question: String) -> [String] {
        question.matches(of: quotedNames).compactMap { match in
            guard let value = match.1 ?? match.2 ?? match.3, (3...120).contains(value.count) else { return nil }
            return String(value)
        }
    }

    private static func comparisonSubjects(_ query: String) -> [String]? {
        let terms = query.split(separator: conjunction, maxSplits: 3)
        guard (2...3).contains(terms.count) else { return nil }
        return terms.map(String.init)
    }

    private static func candidateTitles(_ url: URL, query: String, context: [Substring],
                                        wholeTitle: Bool = false, uniqueContext: Bool = false) -> [String] {
        let terms = titleWords(query)
        let meaningful = terms.filter { !stopWords.contains(String($0)) }
        let lowercaseLatin = script(of: terms) == .latin && query.first?.isLowercase == true
        let capitalizedNames = query.split { !$0.isLetter && !$0.isNumber }
            .filter { $0.first?.isUppercase == true }
            .flatMap { titleWords(String($0)) }
        let first = Array(terms.prefix(12))
        var prefixes = [query]
        for offset in first.indices where !stopWords.contains(String(first[offset])) {
            let word = first[offset]
            if word.count >= 4 {
                prefixes.append(String(word))
                if word.count >= 5 { prefixes.append(String(word.prefix(max(4, word.count - 2)))) }
            }
            if offset + 1 < first.count {
                prefixes.append(first.dropFirst(offset).prefix(3).joined(separator: " "))
            }
        }
        var seen = Set<String>()
        let unique = prefixes.filter { seen.insert($0).inserted }
        // Some archives have only an ordered title listing. Keep that usable even
        // when there is no Xapian suggestion index.
        let listed = (try? SGZIMBridge.titles(url, byPrefixes: titlePrefixes(unique))) ?? []
        let suggested = (try? SGZIMBridge.suggestTitles(url, prefixes: Array(unique.prefix(10)))) ?? []
        seen.removeAll()
        let candidates = (listed + suggested).filter { seen.insert($0).inserted }
        let ranked = candidates.compactMap { title -> (title: String, base: [Substring], score: Int)? in
            let words = titleWords(title)
            guard !words.isEmpty else { return nil }
            if words == terms { return (title, words, 1_000) }
            let basename = title.split(separator: "(", maxSplits: 1)
            let base = basename.count == 2 && title.hasSuffix(")") ? titleWords(String(basename[0])) : words
            guard !wholeTitle || base.count == terms.count else { return nil }
            guard base.contains(where: { $0.count >= 3 && !stopWords.contains(String($0)) }),
                  !meaningful.isEmpty else { return nil }
            if uniqueContext, base.count == 1, !capitalizedNames.contains(where: { inflectedMatch(base[0], $0) }) {
                return nil
            }

            // A lowercase Latin keyword phrase often describes a topic,
            // even if its beginning happens to name a separate article.
            if lowercaseLatin && base.count < meaningful.count && base == words { return nil }

            let exact = containsPhrase(base, in: terms, using: ==)
            let inflected = matchesTitle(base.joined(separator: " "), terms: terms)
            guard exact || inflected else { return nil }
            // A word in a topic sentence may be a qualifier, not the intended article.
            if base.count == 1 && base != terms && meaningful.count >= 3 {
                let name = String(base[0])
                let capitalized = capitalizedNames.contains { inflectedMatch(base[0], $0) }
                guard capitalized || terms.first == base.first || context.contains(name[...]) else { return nil }
            }
            let qualifiers = words.dropFirst(base.count)
            let qualifierScore = qualifiers.filter { word in
                (terms + context).contains { inflectedMatch(word, $0) }
            }.count
            return (title, base, base.count * 30 + (exact ? 10 : 0) + qualifierScore * 5 + (base == words ? 3 : 0))
        }.sorted { $0.score > $1.score }
        guard let best = ranked.first else { return [] }
        if uniqueContext, ranked.contains(where: { candidate in
            !containsPhrase(candidate.base, in: best.base, using: inflectedMatch)
        }) { return [] }
        return ranked.prefix { $0.score == best.score }.map(\.title)
    }

    private static func titlePrefixes(_ words: [String]) -> [String] {
        var seen = Set<String>()
        return words.flatMap { word -> [String] in
            [word, word.lowercased(), word.prefix(1).uppercased() + word.dropFirst()]
        }.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private static func oneEditApart(_ lhs: Substring, _ rhs: Substring) -> Bool {
        guard min(lhs.count, rhs.count) >= 5, abs(lhs.count - rhs.count) <= 1,
              lhs.allSatisfy(\.isLetter), rhs.allSatisfy(\.isLetter) else { return false }
        let shared = lhs.commonPrefix(with: rhs).count
        let left = lhs.dropFirst(shared)
        let right = rhs.dropFirst(shared)
        if left.count == right.count {
            if left.isEmpty { return false }
            if left.dropFirst() == right.dropFirst() { return true }
            if left.count < 2 { return false }
            return left.first == right.dropFirst().first && right.first == left.dropFirst().first
                && left.dropFirst(2) == right.dropFirst(2)
        }
        return left.count > right.count ? left.dropFirst() == right : left == right.dropFirst()
    }

    private static func recoveredTitle(_ url: URL, query: [Substring], question: [Substring]) -> String? {
        let meaningful = query.filter { !stopWords.contains(String($0)) }
        let anchors = meaningful.filter { $0.count >= 5 && $0.allSatisfy(\.isLetter) }
        let expansions = question.filter { word in
            meaningful.contains { $0.count >= 4 && (1...2).contains(word.count - $0.count) && word.hasPrefix($0) }
        }
        let original = anchors.prefix(3).map { String($0.prefix(4)) } + expansions.prefix(3).map(String.init)
        guard !original.isEmpty else { return nil }

        func best(_ titles: [String]) -> String? {
            let ranked = titles.compactMap { title -> (String, Int)? in
                let base = title.components(separatedBy: " (").first ?? title
                let words = titleWords(base)
                guard !words.isEmpty, words.count <= meaningful.count else { return nil }
                let match = containsPhrase(words, in: meaningful) { word, term in
                    word == term || oneEditApart(word, term) || (expansions.contains(word) && word.hasPrefix(term))
                }
                guard match, !containsPhrase(words, in: meaningful, using: ==) else { return nil }
                let confirmed = containsPhrase(words, in: question, using: ==)
                return (title, words.count * 4 + (confirmed ? 2 : 0) + (base == title ? 1 : 0))
            }.sorted { $0.1 > $1.1 }
            guard let first = ranked.first, ranked.dropFirst().first?.1 != first.1 else { return nil }
            return first.0
        }

        // Search edits near the beginning that an ordinary title prefix cannot reach.
        // Sorted title ranges bound the work and avoid a full archive vocabulary scan.
        let variants = meaningful.count <= 3 ? anchors.prefix(2).flatMap(editedPrefixes) : []
        let titles = (try? SGZIMBridge.titles(url, byPrefixes: titlePrefixes(original + variants))) ?? []
        return best(titles)
    }

    private static func editedPrefixes(_ word: Substring) -> [String] {
        guard let alphabet = switch script(of: [word]) {
        case .cyrillic: "абвгдеёжзийклмнопрстуфхцчшщъыьэюя"
        case .latin: "abcdefghijklmnopqrstuvwxyz"
        case nil: nil as String?
        } else { return [] }
        let letters = Array(word)
        var variants = [String]()
        for index in 0..<4 {
            let head = String(letters.prefix(index))
            variants.append(head + String(letters.dropFirst(index + 1).prefix(4 - index)))
            variants.append(head + String(letters[index + 1]) + String(letters[index])
                            + String(letters.dropFirst(index + 2).prefix(max(0, 3 - index))))
            for letter in alphabet {
                variants.append(head + String(letter) + String(letters.dropFirst(index + 1).prefix(3 - index)))
                variants.append(head + String(letter) + String(letters.dropFirst(index).prefix(4 - index)))
            }
        }
        return variants
    }

    private static func containsPhrase(_ phrase: [Substring], in words: [Substring],
                                       using matches: (Substring, Substring) -> Bool) -> Bool {
        guard !phrase.isEmpty, words.count >= phrase.count else { return false }
        return (0...(words.count - phrase.count)).contains {
            zip(phrase, words.dropFirst($0)).allSatisfy(matches)
        }
    }

    private static func focusWords(_ section: String?, question: [Substring], query: [Substring],
                                   title: String) -> [String] {
        let titleTerms = titleWords(title)
        let terms = section.map(titleWords) ?? question + query
        var seen = Set<String>()
        var focus = terms.compactMap { word -> String? in
            let value = String(word)
            guard word.count >= 3, !stopWords.contains(value),
                  !titleTerms.contains(where: { inflectedMatch($0, word) }),
                  seen.insert(value).inserted else { return nil }
            return value
        }
        // Match common ways of asking for a fact to the corresponding encyclopedia
        // labels when their wording has no shared stem.
        let equivalents = [
            (["актер", "снимал", "играл", "сыграл"], "ролях"),
            (["постро", "строил", "строив"], "строительство"),
            (["cast", "actor", "starred"], "starring")
        ]
        for (roots, label) in equivalents where focus.contains(where: { term in roots.contains(where: term.hasPrefix) }) {
            if seen.insert(label).inserted { focus.append(label) }
        }
        return Array(focus.prefix(12))
    }
}
