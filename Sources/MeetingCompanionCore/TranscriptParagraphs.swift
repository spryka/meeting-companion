import Foundation

/// Groups new transcripts by utterance, preserving word ownership and overlaps.
public enum TranscriptParagraphs {
    package static let headerContinuationGap = 15.0

    private static let sentencePause = 1.5
    private static let unpunctuatedPause = 5.0
    private static let sentenceDuration = 15.0
    private static let paragraphLimit = 30.0
    private static let unpunctuatedHardCap = 40.0
    private static let timeEpsilon = 1e-9

    private static func reaches(_ value: Double, _ threshold: Double) -> Bool {
        value + timeEpsilon >= threshold
    }

    private static func exceeds(_ value: Double, _ threshold: Double) -> Bool {
        value - timeEpsilon > threshold
    }

    package static func continuesHeader(gap: Double) -> Bool {
        !reaches(gap, headerContinuationGap)
    }

    private struct Unit {
        var indices: [Int]
        var maxEnd: Double
        let mustStartTurn: Bool

        var first: Int { indices[0] }
        var last: Int { indices[indices.count - 1] }
    }

    public static func endsSentence(_ text: String) -> Bool {
        let closing = CharacterSet(charactersIn: "\"'»”’“)]} ").union(.whitespacesAndNewlines)
        let stripped = text.trimmingCharacters(in: closing)
        return [".", "!", "?", "…"].contains { stripped.hasSuffix($0) }
    }

    public static func groupWordIndices(
        _ words: [TranscriptDocument.Word],
        sourceBySpeaker: [String: TranscriptDocument.SourceID] = [:]
    ) -> [[Int]] {
        groupWordIndices(words, speakerID: \.speakerID, start: \.start, end: \.end, text: \.text,
                         sourceBySpeaker: sourceBySpeaker)
    }

    package static func groupWordIndices<Word, SpeakerID: Hashable>(
        _ words: [Word],
        speakerID: KeyPath<Word, SpeakerID>,
        start: KeyPath<Word, Double>,
        end: KeyPath<Word, Double>,
        text: KeyPath<Word, String>,
        sourceBySpeaker: [SpeakerID: TranscriptDocument.SourceID] = [:],
        externalBreaks: [Double] = []
    ) -> [[Int]] {
        guard !words.isEmpty else { return [] }
        let ordered = words.indices.sorted { lhs, rhs in
            (words[lhs][keyPath: start], lhs) < (words[rhs][keyPath: start], rhs)
        }
        let indicesBySpeaker = Dictionary(grouping: ordered) { words[$0][keyPath: speakerID] }
        let allStarts = ordered.map { words[$0][keyPath: start] }
        let startsBySpeaker = indicesBySpeaker.mapValues { $0.map { words[$0][keyPath: start] } }

        func otherSpeakerSpoke(excluding speaker: SpeakerID, from lower: Double, to upper: Double) -> Bool {
            guard lower < upper else { return false }
            let ownStarts = startsBySpeaker[speaker] ?? []
            let totalInGap = lowerBound(allStarts, upper) - lowerBound(allStarts, lower)
            let ownInGap = lowerBound(ownStarts, upper) - lowerBound(ownStarts, lower)
            return totalInGap - ownInGap > 0
        }

        func hasTurnYield(_ speaker: SpeakerID, _ maxEnd: Double, _ nextStart: Double) -> Bool {
            reaches(nextStart - maxEnd, sentencePause) && otherSpeakerSpoke(excluding: speaker, from: maxEnd, to: nextStart)
        }

        func hasExternalBreak(from firstStart: Double, to nextStart: Double) -> Bool {
            externalBreaks.contains { $0 > firstStart && $0 <= nextStart }
        }

        var units: [Unit] = []
        for (speaker, indices) in indicesBySpeaker {
            let first = indices[0]
            var unit = Unit(indices: [first], maxEnd: words[first][keyPath: end], mustStartTurn: false)
            for index in indices.dropFirst() {
                let firstStart = words[unit.first][keyPath: start]
                let nextStart = words[index][keyPath: start]
                let nextEnd = words[index][keyPath: end]
                let gap = nextStart - unit.maxEnd
                let projectedEnd = max(unit.maxEnd, nextEnd)
                let duration = projectedEnd - firstStart
                let previousText = words[unit.last][keyPath: text]
                let forcedTurnStart = hasTurnYield(speaker, unit.maxEnd, nextStart)
                    || hasExternalBreak(from: firstStart, to: nextStart)
                if forcedTurnStart || endsSentence(previousText) || reaches(gap, unpunctuatedPause)
                    || exceeds(duration, unpunctuatedHardCap)
                    || (exceeds(duration, paragraphLimit) && (reaches(gap, 0.6) || [",", ";", ":"].contains { previousText.hasSuffix($0) })) {
                    units.append(unit)
                    unit = Unit(indices: [index], maxEnd: nextEnd, mustStartTurn: forcedTurnStart)
                } else {
                    unit.indices.append(index)
                    unit.maxEnd = projectedEnd
                }
            }
            units.append(unit)
        }

        func readingOrder(_ unit: Unit) -> (Double, Int, Int) {
            let word = words[unit.first]
            let sourceRank = sourceBySpeaker[word[keyPath: speakerID]] == .host ? 0 : 1
            return (word[keyPath: start], sourceRank, unit.first)
        }
        units.sort { readingOrder($0) < readingOrder($1) }

        var turns: [[Int]] = []
        var turn = units[0]
        for next in units.dropFirst() {
            let firstWord = words[turn.first]
            let speaker = firstWord[keyPath: speakerID]
            let turnStart = firstWord[keyPath: start]
            let nextWord = words[next.first]
            let nextStart = nextWord[keyPath: start]
            let mergedEnd = max(turn.maxEnd, next.maxEnd)
            let gap = nextStart - turn.maxEnd
            let ended = endsSentence(words[turn.last][keyPath: text])
            if speaker != nextWord[keyPath: speakerID] || next.mustStartTurn
                || hasExternalBreak(from: turnStart, to: nextStart) || hasTurnYield(speaker, turn.maxEnd, nextStart)
                || reaches(gap, ended ? sentencePause : unpunctuatedPause)
                || (ended && reaches(turn.maxEnd - turnStart, sentenceDuration))
                || exceeds(mergedEnd - turnStart, paragraphLimit) {
                turns.append(turn.indices)
                turn = next
            } else {
                turn.indices.append(contentsOf: next.indices)
                turn.maxEnd = mergedEnd
            }
        }
        turns.append(turn.indices)
        return turns
    }

    private static func lowerBound(_ values: [Double], _ target: Double) -> Int {
        var low = 0
        var high = values.count
        while low < high {
            let middle = low + (high - low) / 2
            if values[middle] < target {
                low = middle + 1
            } else {
                high = middle
            }
        }
        return low
    }
}
