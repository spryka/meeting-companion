import Foundation
import MeetingCompanionCore

public enum PipelineLogic {
    public struct RecognizedWindow: Equatable, Sendable {
        public let start: Double
        public let end: Double
        public let isLast: Bool
        public let words: [PipelineWord]

        public init(start: Double, end: Double, isLast: Bool, words: [PipelineWord]) {
            self.start = start
            self.end = end
            self.isLast = isLast
            self.words = words
        }
    }

    public static func assembleWindow(
        _ tokens: [ASRToken],
        start: Double,
        end: Double
    ) throws -> [PipelineWord] {
        var result: [PipelineWord] = []
        var previous = -Double.infinity
        for token in tokens {
            guard token.start.isFinite, token.end.isFinite, token.start >= 0,
                  token.start >= previous, token.start <= end - start,
                  token.end >= token.start, token.end <= end - start + 0.15 else {
                throw PipelineError("invalid token timestamp")
            }
            previous = token.start
            let at = start + token.start
            // Preserve Python's absolute-time arithmetic for GigaAM, including floating-point rounding.
            let until = token.frame == 0 ? min(end, start + token.end) : min(end, at + 0.1)
            if result.isEmpty || token.piece.hasPrefix("\u{2581}") || token.piece.hasPrefix(" ") {
                result.append(PipelineWord(start: at, end: until, text: ""))
            }
            result[result.count - 1].text += token.piece.replacingOccurrences(of: "\u{2581}", with: " ")
            result[result.count - 1].end = max(result.last!.end, until)
        }
        return result.map { var w = $0; w.text = w.text.trimmingCharacters(in: .whitespaces); return w }
            .filter { !$0.text.isEmpty }
    }

    public static func assemble(
        _ tokens: [ASRToken],
        start: Double,
        end: Double,
        last: Bool
    ) throws -> [PipelineWord] {
        try assembleWindow(tokens, start: start, end: end)
            .filter { ownsWordStart($0.start, windowStart: start, end: end, last: last) }
    }

    static func placeWindow(_ words: [PipelineWord], start: Double, end: Double) throws -> [PipelineWord] {
        var previousStart = 0.0
        return try words.map { word in
            guard word.start.isFinite, word.end.isFinite, word.start >= previousStart,
                  word.end >= word.start, word.end <= end - start + 0.000_001 else {
                throw PipelineError("Некорректный таймкод слова Multilingual-v2")
            }
            previousStart = word.start
            let at = start + word.start
            return PipelineWord(start: at, end: min(end, start + word.end), text: word.text)
        }
    }

    static func placeWindowWords(_ words: [PipelineWord], start: Double, end: Double, last: Bool) throws -> [PipelineWord] {
        try placeWindow(words, start: start, end: end)
            .filter { ownsWordStart($0.start, windowStart: start, end: end, last: last) }
    }

    public static func stitchWindows(_ windows: [RecognizedWindow]) -> [PipelineWord] {
        guard !windows.isEmpty else { return [] }
        var output: [PipelineWord] = []
        var prev: RecognizedWindow? = nil
        var prevOutputStart = 0

        for curr in windows {
            if let p = prev, p.end > curr.start {
                prevOutputStart = stitchOverlap(
                    output: &output,
                    prevOutputStart: prevOutputStart,
                    prevEnd: p.end,
                    prevIsEmpty: p.words.isEmpty,
                    curr: curr
                )
            } else {
                if let p = prev, !p.isLast {
                    let upper = p.start + 24.5
                    let kept = output[prevOutputStart...].filter { $0.start < upper }
                    output.replaceSubrange(prevOutputStart..., with: kept)
                }
                prevOutputStart = output.count
                let lower = curr.start == 0 ? -Double.infinity : curr.start + 0.5
                for word in curr.words where word.start >= lower {
                    appendMonotonic(word, to: &output)
                }
            }
            prev = curr
        }

        if let last = prev, !last.isLast {
            let upper = last.start + 24.5
            let kept = output[prevOutputStart...].filter { $0.start < upper }
            output.replaceSubrange(prevOutputStart..., with: kept)
        }

        return output
    }

    private static func appendMonotonic(_ word: PipelineWord, to output: inout [PipelineWord]) {
        var w = word
        if let lastStart = output.last?.start, w.start < lastStart {
            w.start = lastStart
        }
        if w.end < w.start {
            w.end = w.start
        }
        output.append(w)
    }

    private static let handoffTrailingPunctuation: Set<Character> = [".", ",", "!", "?", ";", ":", "…"]
    private static let handoffClosingDelimiters: Set<Character> = ["»", "\"", "”", "’", ")", "]", "}"]
    private static let numericSeparators: Set<Character> = [".", ",", ":", "/"]

    private static func seamKey(_ text: String) -> String {
        let chars = Array(text.lowercased())
        var out = ""
        out.reserveCapacity(chars.count)
        for idx in chars.indices {
            let char = chars[idx]
            if char == "ё" {
                out.append("е")
            } else if char.isLetter || char.isNumber {
                out.append(char)
            } else if out.isEmpty, char == "-" || char == "−" || char == "+",
                      idx + 1 < chars.count, chars[idx + 1].isNumber {
                out.append(char == "−" ? "-" : char)
            } else if numericSeparators.contains(char),
                      idx > 0, idx + 1 < chars.count,
                      chars[idx - 1].isNumber, chars[idx + 1].isNumber {
                out.append(char)
            }
        }
        return out
    }

    private static func wordsOverlapTemporally(_ a: PipelineWord, _ b: PipelineWord) -> Bool {
        let startDelta = b.start - a.start
        let endDelta = b.end - a.end
        let overlap = min(a.end, b.end) - max(a.start, b.start)
        return overlap >= 0.0
            && startDelta >= -0.35 && startDelta <= 0.80
            && endDelta >= -0.65 && endDelta <= 0.65
    }

    private static func wordsMatchWithColdStartGap(_ a: PipelineWord, _ b: PipelineWord) -> Bool {
        let startDelta = b.start - a.start
        let endDelta = b.end - a.end
        let gap = b.start - a.end
        return gap > 0 && gap <= 0.35
            && startDelta >= 0.0 && startDelta <= 0.50
            && endDelta >= -0.10 && endDelta <= 0.65
    }

    private static func wordTimeError(_ a: PipelineWord, _ b: PipelineWord) -> Double {
        abs(b.start - a.start) + abs(b.end - a.end) + 2.0 * max(0.0, b.start - a.end)
    }

    private static func splitTrailing(_ text: String) -> (core: String, innerPunct: String, closing: String, outerPunct: String) {
        var idx = text.endIndex
        while idx > text.startIndex {
            let prev = text.index(before: idx)
            if handoffTrailingPunctuation.contains(text[prev]) { idx = prev } else { break }
        }
        let outerPunct = String(text[idx...])

        let closingEnd = idx
        while idx > text.startIndex {
            let prev = text.index(before: idx)
            if handoffClosingDelimiters.contains(text[prev]) { idx = prev } else { break }
        }
        let closing = String(text[idx..<closingEnd])

        let innerEnd = idx
        while idx > text.startIndex {
            let prev = text.index(before: idx)
            if handoffTrailingPunctuation.contains(text[prev]) { idx = prev } else { break }
        }
        let innerPunct = String(text[idx..<innerEnd])
        let core = String(text[..<idx])
        return (core, innerPunct, closing, outerPunct)
    }

    private static func mergeHandoffWordText(left: String, right: String) -> String {
        let l = splitTrailing(left)
        guard !l.core.isEmpty else { return left }
        let r = splitTrailing(right)
        if !r.closing.isEmpty {
            return l.core + r.innerPunct + r.closing + r.outerPunct
        }
        if !l.closing.isEmpty {
            let innerPunct = r.outerPunct.isEmpty ? l.innerPunct : ""
            return l.core + innerPunct + l.closing + r.outerPunct
        }
        return l.core + r.outerPunct
    }

    private static func preserveLeftLowercaseIfColdStart(left: String, right: String) -> String {
        guard let leftLetter = left.first(where: \.isLetter), leftLetter.isLowercase else {
            return right
        }
        guard let idx = right.firstIndex(where: \.isLetter), right[idx].isUppercase else {
            return right
        }
        let nextIdx = right.index(after: idx)
        guard nextIdx < right.endIndex, right[nextIdx].isLowercase else {
            return right
        }
        var result = right
        result.replaceSubrange(idx...idx, with: String(right[idx]).lowercased())
        return result
    }

    private static func commonPrefixLength(_ a: String, _ b: String) -> Int {
        var count = 0
        for (ca, cb) in zip(a, b) {
            if ca == cb { count += 1 } else { break }
        }
        return count
    }

    private static func stitchOverlap(
        output: inout [PipelineWord],
        prevOutputStart: Int,
        prevEnd: Double,
        prevIsEmpty: Bool,
        curr: RecognizedWindow
    ) -> Int {
        if curr.words.isEmpty {
            return output.count
        }
        if prevIsEmpty {
            let nextPrevOutputStart = output.count
            for word in curr.words {
                appendMonotonic(word, to: &output)
            }
            return nextPrevOutputStart
        }

        let overlapStart = curr.start
        let overlapEnd = prevEnd
        let midpoint = 0.5 * (overlapStart + overlapEnd)

        let splitA = output[prevOutputStart...].firstIndex(where: { $0.end > overlapStart }) ?? output.endIndex
        let tailA = Array(output[splitA...])
        let splitB = curr.words.firstIndex(where: { $0.start >= overlapEnd + 0.6 }) ?? curr.words.endIndex
        let headB = Array(curr.words[..<splitB])

        let keysA = tailA.map { seamKey($0.text) }
        let keysB = headB.map { seamKey($0.text) }

        func matchIsGap(_ i: Int, _ j: Int) -> Bool? {
            guard !keysA[i].isEmpty && keysA[i] == keysB[j] else { return nil }
            if wordsOverlapTemporally(tailA[i], headB[j]) { return false }
            if wordsMatchWithColdStartGap(tailA[i], headB[j]) { return true }
            return nil
        }

        struct Anchor {
            let i: Int
            let j: Int
            let length: Int
            let score: Double
        }

        var bestAnchor: Anchor? = nil
        for i in tailA.indices {
            for j in headB.indices {
                guard let firstIsGap = matchIsGap(i, j) else { continue }
                var length = 1
                var hasGapMatch = firstIsGap
                let firstDelta = headB[j].start - tailA[i].start
                var minDelta = firstDelta
                var maxDelta = firstDelta
                var errorSum = wordTimeError(tailA[i], headB[j])
                while i + length < tailA.count && j + length < headB.count,
                      let nextIsGap = matchIsGap(i + length, j + length) {
                    let nextDelta = headB[j + length].start - tailA[i + length].start
                    let candMin = min(minDelta, nextDelta)
                    let candMax = max(maxDelta, nextDelta)
                    if (hasGapMatch || nextIsGap) && (candMax - candMin > 0.25) {
                        break
                    }
                    hasGapMatch = hasGapMatch || nextIsGap
                    minDelta = candMin
                    maxDelta = candMax
                    errorSum += wordTimeError(tailA[i + length], headB[j + length])
                    length += 1
                }
                if length == 1 && hasGapMatch {
                    continue
                }
                let avgTimeError = errorSum / Double(length)
                let anchorCenter = 0.5 * (tailA[i].start + tailA[i + length - 1].end)
                let midDist = abs(anchorCenter - midpoint)
                let score = avgTimeError + 0.5 * midDist

                let candidate = Anchor(i: i, j: j, length: length, score: score)
                if let current = bestAnchor {
                    let better: Bool
                    if candidate.length != current.length {
                        better = candidate.length > current.length
                    } else if candidate.score != current.score {
                        better = candidate.score < current.score
                    } else if candidate.i != current.i {
                        better = candidate.i > current.i
                    } else {
                        better = candidate.j < current.j
                    }
                    if better { bestAnchor = candidate }
                } else {
                    bestAnchor = candidate
                }
            }
        }

        if let anchor = bestAnchor {
            let leftHead = tailA[..<anchor.i]
            let rightHead = headB[..<anchor.j]
            let leftTail = tailA[(anchor.i + anchor.length)...]
            let rightTail = headB[(anchor.j + anchor.length)...]

            let prevAEnd = leftHead.last?.end
            let anchorAStart = tailA[anchor.i].start
            let keptHeadBeforeAnchor = rightHead.filter { word in
                guard word.start >= midpoint, word.end <= anchorAStart else { return false }
                if let prevAEnd, word.start < prevAEnd { return false }
                return true
            }

            let nextBStart = rightTail.first?.start ?? curr.words[splitB...].first?.start
            let keptTailAfterAnchor = leftTail.filter { word in
                guard word.start < midpoint else { return false }
                if let nextBStart, word.end > nextBStart { return false }
                return true
            }

            output.removeSubrange(splitA...)
            for word in leftHead {
                appendMonotonic(word, to: &output)
            }
            let nextPrevOutputStart = output.count
            for word in keptHeadBeforeAnchor {
                appendMonotonic(word, to: &output)
            }
            for k in 0..<anchor.length {
                let a = tailA[anchor.i + k]
                let b = headB[anchor.j + k]
                let text = (k == anchor.length - 1 && keptTailAfterAnchor.isEmpty)
                    ? mergeHandoffWordText(left: a.text, right: b.text)
                    : a.text
                let lastStart = output.last?.start ?? 0.0
                let mergedStart = max(lastStart, min(a.start, b.start))
                let rawEnd = (a.end >= overlapEnd - 0.15 && b.end < a.end) ? b.end : a.end
                let mergedEnd = max(mergedStart, rawEnd)
                appendMonotonic(PipelineWord(start: mergedStart, end: mergedEnd, text: text, speaker: a.speaker), to: &output)
            }
            for word in keptTailAfterAnchor {
                appendMonotonic(word, to: &output)
            }
            for word in rightTail {
                appendMonotonic(word, to: &output)
            }
            for word in curr.words[splitB...] {
                appendMonotonic(word, to: &output)
            }
            return nextPrevOutputStart
        }

        // Step B: Partial-edge fallback when tailA.last or headB overlaps a truncated edge across midpoint.
        if let lastA = tailA.last, let ka = keysA.last,
           lastA.start < midpoint, lastA.end >= midpoint + 0.10, ka.count >= 4,
           !ka.contains(where: \.isNumber) {
            enum PartialChoice {
                case keepLeft
                case useRight
            }
            var bestPartial: (j: Int, error: Double, choice: PartialChoice)? = nil
            for j in headB.indices {
                let b = headB[j]
                let kb = keysB[j]
                guard !kb.contains(where: \.isNumber) else { continue }
                let overlap = min(lastA.end, b.end) - max(lastA.start, b.start)
                guard overlap >= 0.08, wordsOverlapTemporally(lastA, b) else { continue }
                let prefixLen = commonPrefixLength(ka, kb)
                let maxLen = max(ka.count, kb.count)
                let choice: PartialChoice
                if ka.hasPrefix(kb) && kb.count < ka.count && kb.count >= 4 {
                    choice = .keepLeft
                } else if (kb.hasPrefix(ka) && kb.count > ka.count)
                    || (!ka.hasPrefix(kb) && prefixLen >= 5 && Double(prefixLen) / Double(maxLen) >= 0.70) {
                    choice = .useRight
                } else {
                    continue
                }
                let err = wordTimeError(lastA, b)
                if let current = bestPartial {
                    if err < current.error || (err == current.error && j < current.j) {
                        bestPartial = (j, err, choice)
                    }
                } else {
                    bestPartial = (j, err, choice)
                }
            }
            if let partial = bestPartial {
                let b = headB[partial.j]
                output.removeSubrange(splitA...)
                for word in tailA.dropLast() {
                    appendMonotonic(word, to: &output)
                }
                let nextPrevOutputStart = output.count
                let lastStart = output.last?.start ?? 0.0
                switch partial.choice {
                case .keepLeft:
                    let mergedStart = max(lastStart, min(lastA.start, b.start))
                    let hasTrailingPunct = lastA.text.last.map { handoffTrailingPunctuation.contains($0) } ?? false
                    let rawEnd = (hasTrailingPunct && lastA.end >= overlapEnd - 0.15 && b.end < lastA.end) ? b.end : lastA.end
                    let mergedEnd = max(mergedStart, rawEnd)
                    let mergedText = mergeHandoffWordText(left: lastA.text, right: b.text)
                    appendMonotonic(PipelineWord(start: mergedStart, end: mergedEnd, text: mergedText, speaker: lastA.speaker), to: &output)
                case .useRight:
                    let mergedStart = max(lastStart, min(lastA.start, b.start))
                    let mergedEnd = max(mergedStart, b.end)
                    let mergedText = preserveLeftLowercaseIfColdStart(left: lastA.text, right: b.text)
                    appendMonotonic(PipelineWord(start: mergedStart, end: mergedEnd, text: mergedText, speaker: b.speaker ?? lastA.speaker), to: &output)
                }
                for word in headB[(partial.j + 1)...] {
                    appendMonotonic(word, to: &output)
                }
                for word in curr.words[splitB...] {
                    appendMonotonic(word, to: &output)
                }
                return nextPrevOutputStart
            }
        }

        // Step C: Midpoint fallback.
        output.removeSubrange(splitA...)
        for word in tailA where word.start < midpoint {
            appendMonotonic(word, to: &output)
        }
        let nextPrevOutputStart = output.count
        for word in headB where word.start >= midpoint {
            appendMonotonic(word, to: &output)
        }
        for word in curr.words[splitB...] {
            appendMonotonic(word, to: &output)
        }
        return nextPrevOutputStart
    }

    private static func ownsWordStart(_ time: Double, windowStart: Double, end: Double, last: Bool) -> Bool {
        let lower = windowStart == 0 ? 0 : windowStart + 0.5
        let upper = last ? end + 0.1 : windowStart + 24.5
        return lower <= time && time < upper
    }

    public static func windows(_ samples: Int) -> [Range<Int>] {
        var result: [Range<Int>] = []
        for start in stride(from: 0, to: samples, by: 384_000) {
            let end = min(start + 400_000, samples)
            result.append(start..<end)
            if end == samples { break }
        }
        return result
    }

    public static func mask(_ samples: Int, _ speech: [Range<Int>]) -> [Bool] {
        windows(samples).map { window in
            speech.contains { range in
                max(window.lowerBound, range.lowerBound) < min(window.upperBound, range.upperBound)
            }
        }
    }

    static func speechMask(_ samples: Int, _ intervals: [DiarizationInterval], status: TranscriptDocument.ProcessingStatus) -> [Bool] {
        windows(samples).map { window in
            status != .completed || intervals.isEmpty || intervals.contains { interval in
                max(Double(window.lowerBound) / 16000, interval.start)
                    < min(Double(window.upperBound) / 16000, interval.end)
            }
        }
    }

    private static func round3(_ value: Double) -> Double {
        (value * 1000.0).rounded() / 1000.0
    }

    private static func norm(_ text: String) -> String {
        let folded = text.folding(options: .diacriticInsensitive, locale: .current).lowercased()
        let mapped = folded.map { char -> Character in
            if char == "ё" { return "е" }
            if char.isLetter || char.isNumber { return char }
            return " "
        }
        return String(mapped).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    public static func phoneticDistance(_ a: String, _ b: String) -> Double {
        let left = Array(norm(a))
        let right = Array(norm(b))
        return phoneticDistance(left, right)
    }

    private static func phoneticDistance(_ left: [Character], _ right: [Character]) -> Double {
        if left.isEmpty || right.isEmpty {
            return left == right ? 0.0 : 1.0
        }
        let m = left.count
        let n = right.count
        var dp = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)
        for i in 0...m { dp[i][0] = i }
        for j in 0...n { dp[0][j] = j }
        for i in 1...m {
            for j in 1...n {
                let cost = left[i - 1] == right[j - 1] ? 0 : 1
                dp[i][j] = min(dp[i - 1][j] + 1, dp[i][j - 1] + 1, dp[i - 1][j - 1] + cost)
            }
        }
        let dist = dp[m][n]
        return Double(dist) / Double(max(m, n))
    }

    public static func similarity(_ a: String, _ b: String) -> Double {
        max(0.0, 1.0 - phoneticDistance(a, b))
    }

    private static let stopWords: Set<String> = [
        "и", "в", "не", "на", "я", "быть", "он", "с", "что", "а", "по", "это", "она", "этот", "к", "но", "они", "мы", "как", "из",
        "у", "который", "то", "за", "свой", "что", "еще", "для", "мочь", "человек", "такой", "его", "о", "же", "себя", "сказать",
        "этот", "от", "бы", "вы", "все", "до", "время", "если", "год", "так", "его", "один", "кто", "еще", "да", "она", "о",
        "из-за", "про", "тот", "когда", "очень", "даже", "тут", "там", "ну", "вот", "же", "ли"
    ]

    public static func cascade(
        _ gigaam: [PipelineWord],
        _ parakeet: [PipelineWord]
    ) -> ([PipelineWord], [Suggestion]) {
        let g = gigaam.sorted { $0.start < $1.start }
        let p = parakeet.sorted { $0.start < $1.start }
        guard !g.isEmpty && !p.isEmpty else { return (g, []) }
        struct Fragment {
            let text: String
            let tokens: [String]
            let tokenCharacters: [[Character]]
            let normalized: [Character]
            let latinTokens: [Bool]
            let latinPhrase: Bool

            init(_ words: ArraySlice<PipelineWord>) {
                text = words.map(\.text).joined(separator: " ")
                tokens = text.split(whereSeparator: \.isWhitespace).map { PipelineLogic.norm(String($0)) }
                // Token similarity normalizes the already-normalized tokens again.
                tokenCharacters = tokens.map { Array(PipelineLogic.norm($0)) }
                normalized = Array(PipelineLogic.norm(text))
                latinTokens = tokens.map { $0.range(of: "^[a-z0-9_-]+$", options: .regularExpression) != nil }
                latinPhrase = text.range(of: "^[a-zA-Z0-9_ -]+$", options: .regularExpression) != nil
            }
        }
        let donors = p.indices.map { j in
            (1...min(4, p.count - j)).map { Fragment(p[j..<(j + $0)]) }
        }
        // Ends need not be monotonic; a donor may end up to three words after its start.
        var prefixEnds: [Double] = []
        for word in p { prefixEnds.append(max(prefixEnds.last ?? -.infinity, word.end)) }
        let stop = stopWords
        var rows: [Suggestion] = []
        var similarities: [Double] = []

        for i in 0..<g.count {
            for n in 1...min(4, g.count - i) {
                let source = g[i..<(i + n)]
                guard source.allSatisfy({ $0.speaker == g[i].speaker }) else { continue }
                let fragment = Fragment(source)
                let original = fragment.text
                if original.range(of: "\\d", options: .regularExpression) != nil { continue }
                let protected = fragment.tokens.contains { stop.contains($0) }
                var low = 0, high = p.count
                while low < high {
                    let mid = (low + high) / 2
                    if prefixEnds[mid] <= g[i].start { low = mid + 1 } else { high = mid }
                }
                let first = max(0, low - 3)
                low = 0; high = p.count
                while low < high {
                    let mid = (low + high) / 2
                    if p[mid].start < source.last!.end { low = mid + 1 } else { high = mid }
                }
                guard first < low else { continue }
                for j in first..<low {
                    for m in 1...min(4, p.count - j) {
                        let donorEnd = p[j + m - 1].end
                        let overlap = min(source.last!.end, donorEnd) - max(g[i].start, p[j].start)
                        if overlap > 0.05 {
                            let donor = donors[j][m - 1]
                            let proposed = donor.text
                            var allowed = true
                            if fragment.tokens.count == donor.tokens.count {
                                for k in fragment.tokens.indices {
                                    let o = fragment.tokens[k], pr = donor.tokens[k]
                                    if !stop.contains(o) && (donor.latinTokens[k] || max(0.0, 1.0 - phoneticDistance(fragment.tokenCharacters[k], donor.tokenCharacters[k])) >= 0.5) {
                                        continue
                                    }
                                    if o == pr { continue }
                                    allowed = false
                                    break
                                }
                            } else {
                                allowed = donor.latinPhrase
                            }
                            if !allowed { continue }
                            let similarity = max(0.0, 1.0 - phoneticDistance(fragment.normalized, donor.normalized))
                            if similarity < 0.4 { continue }
                            let union = max(source.last!.end, donorEnd) - min(g[i].start, p[j].start)
                            rows.append(Suggestion(
                                start: g[i].start,
                                end: source.last!.end,
                                original: original,
                                proposed: proposed,
                                score: round3(similarity),
                                donor_start: p[j].start,
                                donor_end: donorEnd,
                                source_indices: [i, i + n],
                                donor_indices: [j, j + m],
                                time_overlap: round3(overlap / union),
                                applied: false,
                                reason: protected ? "protected_word" : "candidate"
                            ))
                            similarities.append(similarity)
                        }
                    }
                }
            }
        }
        func key(_ index: Int) -> [Double] {
            let r = rows[index]
            return [similarities[index], r.time_overlap, Double(r.source_indices[0]), Double(r.source_indices[1] - r.source_indices[0]), Double(r.donor_indices[0]), Double(r.donor_indices[1] - r.donor_indices[0])]
        }
        let keys = rows.indices.map(key)
        let candidates = rows.indices.filter { rows[$0].reason == "candidate" }.sorted { keys[$1].lexicographicallyPrecedes(keys[$0]) }
        var selected: [Int] = []
        for index in candidates {
            let row = rows[index]
            let conflict = selected.contains(where: { other in
                let other = rows[other]
                return max(row.source_indices[0], other.source_indices[0]) < min(row.source_indices[1], other.source_indices[1]) ||
                    max(row.donor_indices[0], other.donor_indices[0]) < min(row.donor_indices[1], other.donor_indices[1])
            })
            if conflict { rows[index].reason = "conflict"; continue }
            if selected.contains(where: { (row.source_indices[0] - rows[$0].source_indices[0]) * (row.donor_indices[0] - rows[$0].donor_indices[0]) < 0 }) {
                rows[index].reason = "crossing_alignment"; continue
            }
            rows[index].applied = true
            rows[index].reason = "phonetic"
            selected.append(index)
        }
        let byStart = Dictionary(uniqueKeysWithValues: selected.map { (rows[$0].source_indices[0], rows[$0]) })
        var corrected: [PipelineWord] = []
        var i = 0
        while i < g.count {
            if let row = byStart[i] {
                var word = g[i]
                word.text = row.proposed
                word.end = row.end
                corrected.append(word)
                i = row.source_indices[1]
            } else {
                corrected.append(g[i])
                i += 1
            }
        }
        let sortedSuggestions = rows.enumerated().sorted {
            $0.element.start == $1.element.start ? $0.offset < $1.offset : $0.element.start < $1.element.start
        }.map(\.element)
        return (corrected, sortedSuggestions)
    }

    public static func assign(_ words: [PipelineWord], _ intervals: [DiarizationInterval]) -> [PipelineWord] {
        let sorted = intervals.enumerated().sorted {
            $0.element.start == $1.element.start ? $0.offset < $1.offset : $0.element.start < $1.element.start
        }.map(\.element)
        var labels: [Int: Int] = [:]
        return words.map { word in
            var totals: [Int: Double] = [:]
            var order: [Int] = []
            for seg in sorted {
                let overlap = min(word.end, seg.end) - max(word.start, seg.start)
                if overlap > 0 {
                    if totals[seg.speaker] == nil { order.append(seg.speaker) }
                    totals[seg.speaker, default: 0] += overlap
                }
            }
            var best = order.first ?? 0
            for speaker in order where totals[speaker]! > (totals[best] ?? 0) {
                best = speaker
            }
            if order.isEmpty && !sorted.isEmpty {
                let candidates = sorted.enumerated().flatMap { i, s in
                    [(abs(s.start - word.start), i), (abs(s.end - word.end), i)]
                }
                if let nearest = candidates.min(by: { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 < $1.0 }) {
                    best = sorted[nearest.1].speaker
                }
            }
            if labels[best] == nil { labels[best] = labels.count + 1 }
            var result = word
            result.speaker = labels[best]
            return result
        }
    }

    public static func groupTurns(_ words: [PipelineWord], _ externalBreaks: [Double] = []) -> [PipelineWord] {
        groupTurnIndices(words, externalBreaks: externalBreaks).map { indices in
            let group = indices.map { words[$0] }
            return PipelineWord(start: group[0].start, end: group.map(\.end).max()!,
                                text: group.map(\.text).joined(separator: " "), speaker: group[0].speaker)
        }
    }

    public static func groupTurnIndices(_ words: [PipelineWord]) -> [[Int]] {
        groupTurnIndices(words, externalBreaks: [])
    }

    private static func groupTurnIndices(_ words: [PipelineWord], externalBreaks: [Double]) -> [[Int]] {
        TranscriptParagraphs.groupWordIndices(words, speakerID: \.speaker, start: \.start, end: \.end,
                                              text: \.text, externalBreaks: externalBreaks)
    }

    public static func mergeTwoChannels(
        host: [PipelineWord],
        remote: [PipelineWord]
    ) -> [PipelineWord] {
        let hostSpeakers = Set(host.compactMap(\.speaker) + [1])
        let offset = hostSpeakers.max() ?? 1

        let remoteOffset = remote.map { $0.with(speaker: ($0.speaker ?? 1) + offset) }

        // Input ordinals break ties host-first.
        return groupTurns(host + remoteOffset)
    }
}
