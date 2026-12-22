import Foundation

public enum CleanupModel: String, Sendable {
    case gemma4E2B = "gemma4_e2b"

    public var name: String { "Gemma 4 E2B" }
    public var filename: String { "gemma-4-E2B-it-Q4_0.gguf" }
    public var byteCount: Int64 { 2_841_481_184 }
    public var sha256: String { "8e30dff3ac4c8434c49a7036fa15564bdbb6044e42bf04550bf1a096ad7e6a52" }
    public var downloadURL: URL {
        URL(string: "https://huggingface.co/ggml-org/gemma-4-E2B-it-GGUF/resolve/6938c58e698502037401a5f19f6905f2fb2f7dee/" + filename)!
    }
    public var minimumMemory: UInt64 { 8 * 1_073_741_824 }
    /// Admission allowance for mapped weights. The native loader adds a GiB
    /// reserve and checks live pressure throughout loading and inference.
    public var workingSetBytes: UInt64 { 2 * 1_073_741_824 }

    public func chatPrompt(_ body: String) -> String {
        return "<|turn>user\n" + body + "<turn|>\n<|turn>model\n"
    }
    /// Dictations often come a minute or more apart, and reloading costs over a
    /// second. Memory pressure still releases the model sooner.
    public var idleSeconds: TimeInterval {
        ProcessInfo.processInfo.physicalMemory < 16 * 1_073_741_824 ? 30 : 300
    }
}

/// The English spelling and usage Cleanup writes. Each is one word in the
/// instructions, so choosing one adds nothing to a request. The acceptance checks
/// don't depend on it: they allow small spelling changes either way and keep
/// protecting meaning, numbers, names and amounts.
public enum CleanupEnglishVariety: String, CaseIterable, Sendable {
    case british
    case american

    public var displayName: String {
        switch self {
        case .british: return "British English"
        case .american: return "American English"
        }
    }

    /// The word used in "Use … spelling."
    var promptName: String {
        switch self {
        case .british: return "British"
        case .american: return "American"
        }
    }

    /// The United States and its territories write American English. Every
    /// other region, including the UK, Ireland, Australia, New Zealand, India
    /// and South Africa, keeps the British default Cleanup has always used.
    public static func `default`(forRegion region: String?) -> CleanupEnglishVariety {
        guard let region = region?.uppercased() else { return .british }
        return ["US", "PR", "GU", "VI", "AS", "MP", "UM"].contains(region) ? .american : .british
    }
}

public enum TranscriptCleanup {
    public static let maximumCharacters = 8_000

    /// The most time Cleanup may add before the paste. Whatever is finished by
    /// then is used and the rest stays as recognised.
    public static func timeBudget(for text: String) -> TimeInterval {
        min(2, 0.8 + Double(text.count) / 1_000)
    }

    public struct Segment: Equatable, Sendable {
        public let text: String
        public let suffix: String
    }

    public static func segments(for transcript: String, targetCharacters: Int = 650) -> [Segment] {
        guard transcript.count > targetCharacters else { return [Segment(text: transcript, suffix: "")] }
        var boundaries: [String.Index] = []
        transcript.enumerateSubstrings(in: transcript.startIndex..., options: [.bySentences, .substringNotRequired]) { _, _, enclosing, _ in
            boundaries.append(enclosing.upperBound)
        }
        var result: [Segment] = []
        var start = transcript.startIndex
        for end in boundaries where end > start {
            let count = transcript.distance(from: start, to: end)
            let remainder = transcript[end...].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let continuesRepair = ["no,", "no ", "sorry,", "sorry ", "i mean", "actually,"].contains { remainder.hasPrefix($0) }
            if count >= targetCharacters && !continuesRepair {
                let part = String(transcript[start..<end])
                let trimmedEnd = part.lastIndex(where: { !$0.isWhitespace }).map { part.index(after: $0) } ?? part.startIndex
                result.append(Segment(text: String(part[..<trimmedEnd]), suffix: String(part[trimmedEnd...])))
                start = end
            }
        }
        if start < transcript.endIndex { result.append(Segment(text: String(transcript[start...]), suffix: "")) }
        return result.isEmpty ? [Segment(text: transcript, suffix: "")] : result
    }

    /// Select only rules that can match this transcript. A bounded context keeps
    /// a large corrections list out of the model's prompt and KV cache.
    public static func relevantVocabulary(for transcript: String, vocabulary: Vocabulary) -> Vocabulary {
        Vocabulary(rules: Array(vocabulary.rules.lazy.filter {
            !$0.find.isEmpty && $0.find.count <= 60 && $0.replaceWith.count <= 60
                && CompiledVocabulary(Vocabulary(rules: [$0])).matchCount(in: transcript) > 0
        }.prefix(16)))
    }

    /// Permit small spelling, grammar and recognition repairs, while rejecting
    /// invented clauses and changes to protected facts. The model still makes
    /// the contextual decision; saved rules aren't blindly applied to its output.
    public static func accepted(_ candidate: String, original: String, vocabulary: Vocabulary = Vocabulary()) -> String? {
        let numericOriginal = DictatedNumberFormatter.format(original)
        var result = DictatedNumberFormatter.format(candidate.trimmingCharacters(in: .whitespacesAndNewlines))
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "“", with: "\"").replacingOccurrences(of: "”", with: "\"")
        guard !result.isEmpty, !result.contains("<"), !result.contains("```"), !result.contains("�"),
              result.count <= original.count + max(40, original.count / 5),
              result.filter({ $0 == "?" }).count >= original.filter({ $0 == "?" }).count else { return nil }
        let originalNumbers = numbers(numericOriginal)
        guard words(result).filter(isProfanity) == words(original).filter(isProfanity) else { return nil }
        var numericStart = 0
        for number in numbers(result) {
            guard let index = originalNumbers[numericStart...].firstIndex(of: number) else { return nil }
            numericStart = index + 1
        }
        let relevant = relevantVocabulary(for: original, vocabulary: vocabulary)
        result = canonicalSpellings(in: result, original: original, vocabulary: relevant)
        if acceptsWords(result, original: numericOriginal) { return result }
        let reference = DictatedNumberFormatter.format(CompiledVocabulary(relevant).apply(to: original))
        return reference != numericOriginal && acceptsWords(result, original: reference) ? result : nil
    }

    /// When the model chooses a known name but misspells it by one letter,
    /// enforce its saved spelling. Never rewrite an unchanged ordinary word.
    private static func canonicalSpellings(in candidate: String, original: String, vocabulary: Vocabulary) -> String {
        let sourceWords = Set(words(original))
        let spellings = Set(vocabulary.rules.map(\.replaceWith).filter {
            $0.count >= 5 && !$0.contains(where: \.isWhitespace) && $0.first?.isUppercase == true
        })
        guard !spellings.isEmpty else { return candidate }
        let pattern = try! NSRegularExpression(pattern: #"\b[\p{L}\p{N}]+\b"#)
        var result = candidate
        for match in pattern.matches(in: candidate, range: NSRange(candidate.startIndex..., in: candidate)).reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            let word = String(result[range])
            guard word.first?.isUppercase == true, !sourceWords.contains(word.lowercased()) else { continue }
            let possible = spellings.filter { EditDistance.between(word.lowercased(), $0.lowercased()) <= 1 }
            if possible.count == 1, let spelling = possible.first { result.replaceSubrange(range, with: spelling) }
        }
        return result
    }

    private static let negations: Set<String> = ["no", "not", "never", "don't", "doesn't", "didn't", "can't", "cannot", "won't", "wouldn't", "shouldn't", "isn't", "aren't", "wasn't", "weren't", "hasn't", "haven't", "hadn't", "without", "unless", "neither", "nor"]
    private static let profanity: Set<String> = [
        "arse", "arses", "arsehole", "arseholes", "ass", "asses", "asshole", "assholes", "bastard", "bastards",
        "bitch", "bitches", "bitching", "bitchy", "bloody", "bollocks", "bugger", "buggers", "buggered", "buggering",
        "cock", "cocks", "cunt", "cunts", "damn", "damned", "dick", "dicks", "dickhead", "dickheads", "hell",
        "piss", "pissed", "pissing", "prick", "pricks", "sod", "sodding", "tit", "tits", "tosser", "tossers",
        "twat", "twats", "wank", "wanker", "wankers", "wanking"
    ]

    private static func isProfanity(_ word: String) -> Bool {
        // Include inflections and compounds such as "fucking" and "bullshit".
        profanity.contains(word) || word.contains("fuck") || word.contains("shit")
    }
    static let protectedWords: Set<String> = negations.union([
        "yes", "maybe", "probably", "possibly", "perhaps", "think", "might", "could", "must", "should", "can", "will", "would", "shall",
        "good", "bad", "safe", "unsafe", "agree", "disagree", "approve", "reject", "increase", "decrease",
        "before", "after", "more", "less", "first", "last", "tomorrow", "yesterday", "today",
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
        "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen",
        "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety", "hundred", "thousand", "million", "billion",
        "january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december"
    ])
    private static let fillers: Set<String> = ["um", "uh", "uhm", "umm", "erm", "er", "ah", "hmm"]

    private static func acceptsWords(_ candidate: String, original: String) -> Bool {
        let source = words(original), output = words(candidate)
        guard !source.isEmpty, !output.isEmpty, source.count <= 1200, output.count <= 1200,
              output.count * 100 >= source.count * 40 else { return false }
        // Capitalised source terms are facts, not candidates for guessed spelling.
        let names = Set(original.split { !$0.isLetter && !$0.isNumber && $0 != "'" && $0 != "’" }
            .filter { $0.first?.isUppercase == true }.map { $0.lowercased() })
        // A recogniser can lose the first consonant of a request. This is a
        // bounded function-word repair, not a guessed proper-name spelling.
        let restoresRequest = source.starts(with: ["and", "you"]) && output.starts(with: ["can", "you"])
            && candidate.contains("?")
        func repairable(_ i: Int, _ j: Int) -> Bool {
            (restoresRequest && i == 0 && j == 0) || canRepair(source[i], output[j], names: names)
        }
        let width = output.count + 1
        var costs = [Int](repeating: 0, count: (source.count + 1) * width)
        for i in 0...source.count { costs[i * width] = i * 3 }
        for j in 0...output.count { costs[j] = j * 4 }
        for i in 1...source.count {
            for j in 1...output.count {
                let same = source[i - 1] == output[j - 1]
                let substitution = same || repairable(i - 1, j - 1)
                costs[i * width + j] = min(costs[(i - 1) * width + j] + 3,
                    costs[i * width + j - 1] + 4,
                    costs[(i - 1) * width + j - 1] + (same ? 0 : substitution ? 2 : 10_000))
            }
        }
        var retained = Set<Int>(), edits = 0
        var i = source.count, j = output.count
        while i > 0 || j > 0 {
            if i > 0, j > 0 {
                let same = source[i - 1] == output[j - 1]
                if (same || repairable(i - 1, j - 1)),
                   costs[i * width + j] == costs[(i - 1) * width + j - 1] + (same ? 0 : 2) {
                    retained.insert(i - 1)
                    if !same { edits += 1 }
                    i -= 1; j -= 1
                    continue
                }
            }
            if i > 0, costs[i * width + j] == costs[(i - 1) * width + j] + 3 { i -= 1 }
            else {
                guard j > 0, ["a", "an", "the", "to", "in"].contains(output[j - 1]) else { return false }
                edits += 1; j -= 1
            }
        }
        guard edits <= max(3, source.count / 5) else { return false }
        let negationPrefixes: Set = ["have", "has", "had", "do", "does", "did", "is", "are", "was", "were", "be", "with", "there's", "there", "absolutely"]
        var index = 0
        while index < source.count {
            if retained.contains(index) { index += 1; continue }
            let start = index
            while index < source.count, !retained.contains(index) { index += 1 }
            let deleted = Array(source[start..<index])
            guard !deleted.contains(where: negations.subtracting(["no"]).contains) else { return false }
            for removed in start..<index where source[removed] == "no" {
                if removed == 0 || negationPrefixes.contains(source[removed - 1]) { return false }
            }
            let repeated = deleted.filter { !fillers.contains($0) }
            let repetition = !repeated.isEmpty && ((index + repeated.count <= source.count
                && repeated == Array(source[index..<(index + repeated.count)]))
                || (start >= repeated.count && repeated == Array(source[(start - repeated.count)..<start])))
            let emphasis: Set = ["very", "really", "so", "extremely", "absolutely", "quite", "too"]
            let accidentalRepeat = repetition && !deleted.contains(where: emphasis.contains)
            let onlyFillers = deleted.allSatisfy(fillers.contains)
            let partialWord = deleted.count == 1 && deleted[0].count <= 2 && index < source.count
                && source[index].hasPrefix(deleted[0]) && !protectedWords.contains(deleted[0])
            let repair = deleted.last == "no" || deleted.suffix(2) == ["i", "mean"]
                || deleted.last == "sorry" || deleted.suffix(2) == ["rather", "than"]
            guard onlyFillers || accidentalRepeat || partialWord || (repair && deleted.count <= 4 && index < source.count) else { return false }
            if deleted.first == "no" { return false }
        }
        return true
    }

    private static func canRepair(_ source: String, _ output: String, names: Set<String>) -> Bool {
        guard !protectedWords.contains(source), !protectedWords.contains(output), !names.contains(source),
              !source.contains(where: \.isNumber), !output.contains(where: \.isNumber) else { return false }
        let agreement: [Set<String>] = [["is", "are", "am"], ["was", "were"], ["has", "have"]]
        if agreement.contains(where: { $0.contains(source) && $0.contains(output) }) { return true }
        guard source.count >= 3, output.count >= 3 else { return false }
        return EditDistance.between(source, output) <= max(2, max(source.count, output.count) / 2)
    }

    private static let contractions: [String: String] = [
        "i'm": "i am", "you're": "you are", "we're": "we are", "they're": "they are",
        "there's": "there is", "here's": "here is", "it's": "it is", "that's": "that is", "what's": "what is",
        "i've": "i have", "we've": "we have", "they've": "they have", "you've": "you have",
        "don't": "do not", "doesn't": "does not", "didn't": "did not", "can't": "can not", "cannot": "can not",
        "won't": "will not", "wouldn't": "would not", "shouldn't": "should not", "isn't": "is not", "aren't": "are not",
        "wasn't": "was not", "weren't": "were not", "hasn't": "has not", "haven't": "have not", "hadn't": "had not"
    ]
    private static let contractionPattern = try! NSRegularExpression(pattern: "\\b(?:" + contractions.keys.sorted().joined(separator: "|") + ")\\b")

    private static func words(_ text: String) -> [String] {
        var normalized = text.lowercased().replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "p.m.", with: "pm").replacingOccurrences(of: "a.m.", with: "am")
        for match in contractionPattern.matches(in: normalized, range: NSRange(normalized.startIndex..., in: normalized)).reversed() {
            if let range = Range(match.range, in: normalized), let expanded = contractions[String(normalized[range])] {
                normalized.replaceSubrange(range, with: expanded)
            }
        }
        return normalized.split { !$0.isLetter && !$0.isNumber && $0 != "'" }.map(String.init)
    }

    private static let numericPattern = try! NSRegularExpression(pattern: #"[+-]?[£$€]?\d+(?:[.,:/]\d+)*(?:\s*%)?"#)
    private static func numbers(_ text: String) -> [String] {
        numericPattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range, in: text).map { String(text[$0]).replacingOccurrences(of: " ", with: "") }
        }
    }
}
