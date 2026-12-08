import Foundation
import Testing
import MeetingCompanionCore
@testable import MeetingTranscriptionPipeline

@Suite("Window Stitching Tests")
struct WindowStitchingTests {

    private func w(_ start: Double, _ end: Double, _ text: String, speaker: Int? = nil) -> PipelineWord {
        PipelineWord(start: start, end: end, text: text, speaker: speaker)
    }

    private func win(_ start: Double, _ end: Double, isLast: Bool = false, _ words: [PipelineWord]) -> PipelineLogic.RecognizedWindow {
        PipelineLogic.RecognizedWindow(start: start, end: end, isLast: isLast, words: words)
    }

    // MARK: - 1. 1-word cross-seam duplicates, casing, and punctuation

    @Test func deduplicatesSingleWordWithColdStartShiftAndFalseCapital() {
        let a = win(0, 25, [
            w(23.80, 24.18, "ситуация"),
            w(24.20, 24.52, "возможна")
        ])
        let b = win(24, 49, isLast: true, [
            w(24.52, 24.80, "Возможна"),
            w(24.84, 25.24, "задержка")
        ])
        let stitched = PipelineLogic.stitchWindows([a, b])
        #expect(stitched.map(\.text) == ["ситуация", "возможна", "задержка"])
        #expect(stitched[1].start == 24.20)
        #expect(stitched[1].end == 24.52)
    }

    @Test func replacesFakeEndOfWindowPeriodWithRightContextComma() {
        let a = win(0, 25, [
            w(24.20, 24.40, "знаю"),
            w(24.40, 24.92, "почему.")
        ])
        let b = win(24, 49, isLast: true, [
            w(24.56, 25.20, "почему,"),
            w(25.16, 25.40, "вот")
        ])
        let stitched = PipelineLogic.stitchWindows([a, b])
        #expect(stitched.map(\.text) == ["знаю", "почему,", "вот"])
    }

    @Test func dropsFakePeriodAndTightensInflatedEndWhenRightContinues() {
        let a = win(0, 25, [
            w(24.36, 24.96, "такой.")
        ])
        let b = win(24, 49, isLast: true, [
            w(24.68, 24.80, "Такой"),
            w(24.84, 25.40, "вариант")
        ])
        let stitched = PipelineLogic.stitchWindows([a, b])
        #expect(stitched.map(\.text) == ["такой", "вариант"])
        #expect(stitched[0].start == 24.36)
        #expect(stitched[0].end == 24.80)
    }

    @Test func preservesRealPeriodWhenBothWindowsEmitIt() {
        let a = win(0, 25, [
            w(24.48, 25.00, "записать.")
        ])
        let b = win(24, 49, isLast: true, [
            w(24.72, 25.36, "записать."),
            w(25.50, 25.90, "Дальше")
        ])
        let stitched = PipelineLogic.stitchWindows([a, b])
        #expect(stitched.map(\.text) == ["записать.", "Дальше"])
    }

    @Test func deduplicatesShortWordShiftedPastItsOwnEndByColdStartDelay() {
        let a = win(0, 25, [
            w(24.12, 24.44, "случае"),
            w(24.48, 24.64, "к"),
            w(24.64, 24.80, "сожалению")
        ])
        let b = win(24, 49, isLast: true, [
            w(24.84, 24.96, "К"),
            w(24.96, 25.12, "сожалению"),
            w(25.20, 25.45, "нет")
        ])
        let stitched = PipelineLogic.stitchWindows([a, b])
        #expect(stitched.map(\.text) == ["случае", "к", "сожалению", "нет"])
    }

    @Test func preservesUncorroboratedSingleWordPositiveGapShiftAsRepeatTradeOff() {
        let a = win(0, 25, [
            w(24.12, 24.44, "случае"),
            w(24.48, 24.64, "к")
        ])
        let b = win(24, 49, isLast: true, [
            w(24.84, 24.96, "К"),
            w(25.00, 25.45, "сожалению")
        ])
        let stitched = PipelineLogic.stitchWindows([a, b])
        #expect(stitched.map(\.text) == ["случае", "к", "К", "сожалению"])
    }

    @Test func deduplicatesWordStraddlingOverlapStartWithLongColdStartDelay() {
        let a = win(0, 25, [
            w(23.96, 24.76, "формулу")
        ])
        let b = win(24, 49, isLast: true, [
            w(24.60, 24.96, "Формулу"),
            w(25.08, 25.28, "как")
        ])
        let stitched = PipelineLogic.stitchWindows([a, b])
        #expect(stitched.map(\.text) == ["формулу", "как"])
        #expect(stitched[0].start == 23.96)
    }

    @Test func removesColdStartCapitalEvenWhenLeftWordStartedPastMidpoint() {
        let a = win(0, 25, [
            w(24.00, 24.28, "обычно"),
            w(24.28, 24.52, "её"),
            w(24.56, 24.96, "называют.")
        ])
        let b = win(24, 49, isLast: true, [
            w(24.72, 25.16, "Называют,"),
            w(25.12, 25.48, "да")
        ])
        let stitched = PipelineLogic.stitchWindows([a, b])
        #expect(stitched.map(\.text) == ["обычно", "её", "называют,", "да"])
    }

    @Test func preservesLegitimateSentenceStartAndAcronymsAcrossSeam() {
        let sentenceStartA = win(0, 25, [
            w(23.50, 24.00, "конец."),
            w(24.28, 24.44, "Мы"),
            w(24.48, 24.72, "хотим")
        ])
        let sentenceStartB = win(24, 49, isLast: true, [
            w(24.52, 24.56, "Мы"),
            w(24.60, 24.96, "хотим")
        ])
        #expect(PipelineLogic.stitchWindows([sentenceStartA, sentenceStartB]).map(\.text) == ["конец.", "Мы", "хотим"])

        let acronymA = win(0, 25, [
            w(24.04, 25.00, "ID.")
        ])
        let acronymB = win(24, 49, isLast: true, [
            w(24.76, 25.08, "ID"),
            w(25.20, 25.36, "и")
        ])
        #expect(PipelineLogic.stitchWindows([acronymA, acronymB]).map(\.text) == ["ID", "и"])

        // Partial-edge fallback also preserves all-caps acronyms (must not turn "API" into "aPI").
        let partialAcronymA = win(0, 25, [
            w(24.30, 24.70, "http")
        ])
        let partialAcronymB = win(24, 49, isLast: true, [
            w(24.40, 24.85, "HTTPS"),
            w(24.90, 25.20, "запрос")
        ])
        #expect(PipelineLogic.stitchWindows([partialAcronymA, partialAcronymB]).map(\.text) == ["HTTPS", "запрос"])
    }

    @Test func preservesClosingQuoteOnHandoffWord() {
        let leftQuoteA = win(0, 25, [
            w(24.20, 24.80, "слово.»")
        ])
        let leftQuoteB = win(24, 49, isLast: true, [
            w(24.50, 24.82, "Слово"),
            w(24.90, 25.20, "дальше")
        ])
        #expect(PipelineLogic.stitchWindows([leftQuoteA, leftQuoteB]).map(\.text) == ["слово.»", "дальше"])

        let rightQuoteA = win(0, 25, [
            w(24.20, 24.80, "«готово.")
        ])
        let rightQuoteB = win(24, 49, isLast: true, [
            w(24.50, 24.82, "Готово»."),
            w(24.90, 25.20, "Дальше")
        ])
        #expect(PipelineLogic.stitchWindows([rightQuoteA, rightQuoteB]).map(\.text) == ["«готово».", "Дальше"])

        let bothQuoteA = win(0, 25, [
            w(24.20, 24.80, "«готово».")
        ])
        let bothQuoteB = win(24, 49, isLast: true, [
            w(24.50, 24.82, "Готово»,")
        ])
        #expect(PipelineLogic.stitchWindows([bothQuoteA, bothQuoteB]).map(\.text) == ["«готово»,"])

        let bothPunctQuoteA = win(0, 25, [
            w(24.20, 24.60, "«готово.»")
        ])
        let bothPunctQuoteB = win(24, 49, isLast: true, [
            w(24.50, 24.85, "Готово»."),
            w(24.90, 25.30, "Дальше")
        ])
        #expect(PipelineLogic.stitchWindows([bothPunctQuoteA, bothPunctQuoteB]).map(\.text) == ["«готово».", "Дальше"])

        let rightPunctOnly = win(24, 49, isLast: true, [w(24.50, 24.85, "Готово.")])
        #expect(PipelineLogic.stitchWindows([bothPunctQuoteA, rightPunctOnly]).map(\.text) == ["«готово»."])

        let parenA = win(0, 25, [
            w(24.20, 24.80, "(пример.")
        ])
        let parenB = win(24, 49, isLast: true, [
            w(24.50, 24.82, "Пример),")
        ])
        #expect(PipelineLogic.stitchWindows([parenA, parenB]).map(\.text) == ["(пример),"])
    }

    // MARK: - 2. 2-word and 3-word cross-seam duplicates

    @Test func deduplicatesTwoWordAndHyphenatedOverlaps() {
        let twoWordA = win(0, 25, [
            w(24.20, 24.40, "тоже"),
            w(24.44, 25.00, "попадёт.")
        ])
        let twoWordB = win(24, 49, isLast: true, [
            w(24.60, 24.68, "Тоже"),
            w(24.68, 25.04, "попадёт"),
            w(25.12, 25.20, "в")
        ])
        #expect(PipelineLogic.stitchWindows([twoWordA, twoWordB]).map(\.text) == ["тоже", "попадёт", "в"])

        let hyphenA = win(0, 25, [
            w(24.36, 24.48, "на"),
            w(24.48, 24.76, "самом-то")
        ])
        let hyphenB = win(24, 49, isLast: true, [
            w(24.56, 24.68, "на"),
            w(24.72, 25.12, "самом-то"),
            w(25.16, 25.44, "деле")
        ])
        #expect(PipelineLogic.stitchWindows([hyphenA, hyphenB]).map(\.text) == ["на", "самом-то", "деле"])
    }

    @Test func deduplicatesThreePlusWordOverlapWithoutEatingRepeatedPhraseLaterInHead() {
        let a = win(0, 25, [
            w(23.68, 24.12, "баланса"),
            w(24.20, 24.32, "у"),
            w(24.32, 24.40, "нас"),
            w(24.40, 24.52, "не"),
            w(24.52, 25.00, "закончен.")
        ])
        let b = win(24, 49, isLast: true, [
            w(24.56, 24.60, "У"),
            w(24.60, 24.68, "нас"),
            w(24.72, 24.84, "не"),
            w(24.84, 25.28, "закончен,"),
            w(25.28, 25.40, "то"),
            w(25.40, 25.52, "у"),
            w(25.52, 25.60, "нас"),
            w(25.64, 26.10, "ошибка")
        ])
        let stitched = PipelineLogic.stitchWindows([a, b])
        #expect(stitched.map(\.text) == ["баланса", "у", "нас", "не", "закончен,", "то", "у", "нас", "ошибка"])
    }

    // MARK: - 3. Edge-truncated words and cold-start noise

    @Test func replacesTruncatedRightEdgeAfterExactAnchor() {
        let a = win(0, 25, [
            w(23.80, 24.44, "можно"),
            w(24.48, 24.80, "отдель")
        ])
        let b = win(24, 49, isLast: true, [
            w(24.40, 24.60, "Можно"),
            w(24.68, 25.28, "отдельную"),
            w(25.36, 25.72, "таблицу")
        ])
        let stitched = PipelineLogic.stitchWindows([a, b])
        #expect(stitched.map(\.text) == ["можно", "отдельную", "таблицу"])
    }

    @Test func replacesTruncatedRightEdgeWithoutExactAnchorViaPrefixFallback() {
        let a = win(0, 25, [
            w(24.48, 24.80, "отдель")
        ])
        let b = win(24, 49, isLast: true, [
            w(24.68, 25.28, "Отдельную"),
            w(25.36, 25.72, "таблицу")
        ])
        let stitched = PipelineLogic.stitchWindows([a, b])
        #expect(stitched.map(\.text) == ["отдельную", "таблицу"])
        #expect(stitched[0].start == 24.48)
        #expect(stitched[0].end == 25.28)
    }

    @Test func replacesHallucinatedSuffixWithoutExactAnchorViaPrefixFallback() {
        let a = win(0, 25, [
            w(24.44, 25.00, "минимальный.")
        ])
        let b = win(24, 49, isLast: true, [
            w(24.60, 25.00, "минимально"),
            w(25.12, 25.84, "нужное")
        ])
        let stitched = PipelineLogic.stitchWindows([a, b])
        #expect(stitched.map(\.text) == ["минимально", "нужное"])
    }

    @Test func discardsColdStartGarbageBeforeExactAnchor() {
        let a = win(0, 25, [
            w(23.76, 24.18, "проверка"),
            w(24.24, 24.34, "у"),
            w(24.32, 24.42, "нас"),
            w(24.48, 24.58, "не"),
            w(24.56, 25.00, "закончился.")
        ])
        let b = win(24, 49, isLast: true, [
            w(24.00, 24.10, "Если"),
            w(24.24, 24.34, "он"),
            w(24.32, 24.42, "у"),
            w(24.40, 24.50, "нас"),
            w(24.52, 24.62, "не"),
            w(24.64, 25.26, "закончен,")
        ])
        let stitched = PipelineLogic.stitchWindows([a, b])
        #expect(stitched.map(\.text) == ["проверка", "у", "нас", "не", "закончен,"])
    }

    @Test func doesNotCollapseDistinctShortPrefixWords() {
        let a = win(0, 25, [
            w(24.30, 24.65, "на")
        ])
        let b = win(24, 49, isLast: true, [
            w(24.52, 24.80, "наш"),
            w(24.82, 25.20, "сервис")
        ])
        let stitched = PipelineLogic.stitchWindows([a, b])
        #expect(stitched.map(\.text) == ["на", "наш", "сервис"])
    }

    @Test func doesNotReplaceFullLeftWordWithTruncatedRightPrefix() {
        let a = win(0, 25, [
            w(24.40, 24.90, "проверка")
        ])
        let b = win(24, 49, isLast: true, [
            w(24.56, 24.84, "Провер"),
            w(24.90, 25.30, "прошла")
        ])
        let stitched = PipelineLogic.stitchWindows([a, b])
        #expect(stitched.map(\.text) == ["проверка", "прошла"])
    }

    @Test func preservesUnmatchedWordsOnTheirSideOfMidpointAroundAnchor() {
        // Early anchor must not drop left-of-midpoint word ("не") absent from right window.
        let earlyA = win(0, 25, [
            w(24.04, 24.14, "мы"),
            w(24.24, 24.40, "не")
        ])
        let earlyB = win(24, 49, isLast: true, [
            w(24.08, 24.18, "Мы"),
            w(24.58, 24.98, "согласны")
        ])
        #expect(PipelineLogic.stitchWindows([earlyA, earlyB]).map(\.text) == ["мы", "не", "согласны"])

        // Mirror late anchor must not drop right-of-midpoint word ("не") absent from left window.
        let lateA = win(0, 25, [
            w(24.10, 24.30, "мы"),
            w(24.75, 24.95, "согласны"),
            w(24.95, 25.15, "да")
        ])
        let lateB = win(24, 49, isLast: true, [
            w(24.52, 24.70, "не"),
            w(24.76, 24.96, "Согласны"),
            w(24.96, 25.16, "да")
        ])
        #expect(PipelineLogic.stitchWindows([lateA, lateB]).map(\.text) == ["мы", "не", "согласны", "да"])

        // Tight 20ms pause across midpoint must still preserve left-tail negation.
        let tightPauseA = win(0, 25, [
            w(24.04, 24.14, "мы"),
            w(24.32, 24.50, "не")
        ])
        let tightPauseB = win(24, 49, isLast: true, [
            w(24.08, 24.18, "Мы"),
            w(24.52, 24.98, "согласны")
        ])
        #expect(PipelineLogic.stitchWindows([tightPauseA, tightPauseB]).map(\.text) == ["мы", "не", "согласны"])

        // A cold-start noise token overlapping anchor start must not abort earlier unmatched right-head words.
        let mirrorNoiseA = win(0, 25, [
            w(24.10, 24.30, "мы"),
            w(24.72, 24.96, "согласны")
        ])
        let mirrorNoiseB = win(24, 49, isLast: true, [
            w(24.52, 24.60, "не"),
            w(24.68, 24.78, "с"),
            w(24.76, 25.00, "Согласны")
        ])
        #expect(PipelineLogic.stitchWindows([mirrorNoiseA, mirrorNoiseB]).map(\.text) == ["мы", "не", "согласны"])
    }

    // MARK: - 4. Legitimate repeated speech

    @Test func preservesLegitimateRepeatedSpeechWhenBothWindowsHearBothInstances() {
        let a = win(0, 25, [
            w(24.20, 24.68, "ага,"),
            w(24.68, 24.96, "ага.")
        ])
        let b = win(24, 49, isLast: true, [
            w(24.48, 24.80, "Ага,"),
            w(24.80, 25.04, "ага"),
            w(25.20, 25.50, "вот")
        ])
        #expect(PipelineLogic.stitchWindows([a, b]).map(\.text) == ["ага,", "ага", "вот"])

        let repeatA = win(0, 25, [
            w(24.00, 24.48, "перевод,"),
            w(24.50, 24.96, "перевод")
        ])
        let repeatB = win(24, 49, isLast: true, [
            w(24.12, 24.60, "Перевод,"),
            w(24.62, 25.08, "перевод")
        ])
        #expect(PipelineLogic.stitchWindows([repeatA, repeatB]).map(\.text) == ["перевод,", "перевод"])
    }

    @Test func preservesFirstRepeatWhenRightWindowOnlyHearsSecondInstance() {
        let a = win(0, 25, [
            w(24.05, 24.35, "да,"),
            w(24.45, 24.75, "да")
        ])
        let b = win(24, 49, isLast: true, [
            w(24.55, 24.85, "Да"),
            w(24.90, 25.30, "дальше")
        ])
        let stitched = PipelineLogic.stitchWindows([a, b])
        #expect(stitched.map(\.text) == ["да,", "да", "дальше"])
    }

    @Test func preservesSeparatedLegitimateRepeatsAcrossSeam() {
        let a = win(0, 25, [
            w(24.08, 24.48, "угу.")
        ])
        let b = win(24, 49, isLast: true, [
            w(24.88, 25.24, "угу,"),
            w(25.30, 25.60, "понял")
        ])
        let stitched = PipelineLogic.stitchWindows([a, b])
        #expect(stitched.map(\.text) == ["угу.", "угу,", "понял"])
    }

    @Test func leavesMidWindowRepeatsUntouched() {
        let a = win(0, 25, isLast: true, [
            w(10.00, 10.20, "да,"),
            w(10.20, 10.40, "да"),
            w(10.50, 10.70, "так,"),
            w(10.70, 10.90, "так,"),
            w(10.92, 11.15, "так")
        ])
        #expect(PipelineLogic.stitchWindows([a]).map(\.text) == ["да,", "да", "так,", "так,", "так"])
    }

    @Test func preservesFastNonOverlappingSingleWordRepeatAcrossMidpoint() {
        let singleA = win(0, 25, [
            w(24.28, 24.40, "да,")
        ])
        let singleB = win(24, 49, isLast: true, [
            w(24.56, 24.68, "Да")
        ])
        #expect(PipelineLogic.stitchWindows([singleA, singleB]).map(\.text) == ["да,", "Да"])

        // Even a 40ms positive gap across midpoint must not collapse an uncorroborated single-word repeat.
        let tightGapA = win(0, 25, [
            w(24.28, 24.48, "да,")
        ])
        let tightGapB = win(24, 49, isLast: true, [
            w(24.52, 24.68, "Да")
        ])
        #expect(PipelineLogic.stitchWindows([tightGapA, tightGapB]).map(\.text) == ["да,", "Да"])

        // An overlapping anchor with near-zero shift must not extend into an inconsistent-shift gap repeat.
        let mixedA = win(0, 25, [
            w(24.00, 24.20, "слово"),
            w(24.28, 24.40, "да")
        ])
        let mixedB = win(24, 49, isLast: true, [
            w(24.02, 24.22, "Слово"),
            w(24.56, 24.68, "да")
        ])
        #expect(PipelineLogic.stitchWindows([mixedA, mixedB]).map(\.text) == ["слово", "да", "да"])
    }

    // MARK: - 5. All 3 ASR model assembly paths

    @Test func gigaamV3AssembleWindowAndStitchEliminatesSeamDuplicate() throws {
        func token(_ id: Int, _ piece: String, frame: Int) -> ASRToken {
            let time = Double(frame) * 0.04
            return ASRToken(id: id, piece: piece, start: time, end: time + 0.1, frame: frame)
        }
        let win0Tokens = [
            token(1, "▁про", frame: 606),
            token(2, "вер", frame: 608),
            token(3, "ка.", frame: 612),
        ]
        let win1Tokens = [
            token(1, "▁Про", frame: 13),
            token(2, "вер", frame: 15),
            token(3, "ка,", frame: 17),
            token(4, "▁дальше", frame: 24),
        ]
        let w0 = win(0, 25, try PipelineLogic.assembleWindow(win0Tokens, start: 0, end: 25))
        let w1 = win(24, 49, isLast: true, try PipelineLogic.assembleWindow(win1Tokens, start: 24, end: 49))
        let stitched = PipelineLogic.stitchWindows([w0, w1])
        #expect(stitched.map(\.text) == ["проверка,", "дальше"])
        #expect(abs(stitched[0].start - 24.24) < 0.000_001)
        #expect(abs(stitched[0].end - 24.58) < 0.000_001)
    }

    @Test func parakeetAssembleWindowStitchAndCascadeEliminatesSeamDuplicate() throws {
        // Parakeet tokens have frame == 0, preserving explicit token.end.
        let gigaam = PipelineLogic.stitchWindows([
            win(0, 25, [w(23.70, 24.10, "делаем"), w(24.24, 24.52, "rollbek")]),
            win(24, 49, isLast: true, [w(24.52, 24.80, "Rollbek"), w(24.84, 25.10, "сразу")])
        ])
        let donorTokens0 = [
            ASRToken(id: 1, piece: " дела", start: 23.70, end: 23.90),
            ASRToken(id: 2, piece: "ем", start: 23.90, end: 24.10),
            ASRToken(id: 3, piece: " roll", start: 24.22, end: 24.38),
            ASRToken(id: 4, piece: "back", start: 24.38, end: 24.52)
        ]
        let donorTokens1 = [
            ASRToken(id: 3, piece: " Roll", start: 0.50, end: 0.66),
            ASRToken(id: 4, piece: "back", start: 0.66, end: 0.82),
            ASRToken(id: 5, piece: " сразу", start: 0.84, end: 1.12)
        ]
        let donor = PipelineLogic.stitchWindows([
            win(0, 25, try PipelineLogic.assembleWindow(donorTokens0, start: 0, end: 25)),
            win(24, 49, isLast: true, try PipelineLogic.assembleWindow(donorTokens1, start: 24, end: 49))
        ])
        #expect(donor.map(\.text) == ["делаем", "rollback", "сразу"])
        let (corrected, _) = PipelineLogic.cascade(gigaam, donor)
        #expect(corrected.map(\.text) == ["делаем", "rollback", "сразу"])
    }

    @Test func multilingualPlaceWindowValidatesAndStitches() throws {
        let placed0 = try PipelineLogic.placeWindow([
            w(24.10, 24.45, "быстрый"),
            w(24.45, 24.95, "поиск.")
        ], start: 0, end: 25)
        let placed1 = try PipelineLogic.placeWindow([
            w(0.55, 0.90, "Поиск,"),
            w(0.95, 1.40, "результат")
        ], start: 24, end: 49)
        let stitched = PipelineLogic.stitchWindows([
            win(0, 25, placed0),
            win(24, 49, isLast: true, placed1)
        ])
        #expect(stitched.map(\.text) == ["быстрый", "поиск,", "результат"])

        #expect(throws: PipelineError.self) {
            _ = try PipelineLogic.placeWindow([w(1.0, 0.8, "битый")], start: 0, end: 25)
        }
        #expect(throws: PipelineError.self) {
            _ = try PipelineLogic.placeWindow([w(0.0, 26.0, "длинный")], start: 0, end: 25)
        }
    }

    // MARK: - 6. Monotonic timestamps, masked gaps, single/short windows, normalization guards

    @Test func enforcesMonotonicStartAndValidDocumentWhenRightWindowHasNegativeJitter() throws {
        let a = win(0, 25, [
            w(24.38, 24.44, "первый"),
            w(24.45, 24.65, "второй")
        ])
        // Negative jitter pushes anchor and following word earlier than previous emitted start.
        let b = win(24, 49, isLast: true, [
            w(24.30, 24.55, "Второй"),
            w(24.35, 24.60, "третий")
        ])
        let stitched = PipelineLogic.stitchWindows([a, b])
        #expect(stitched.map(\.text) == ["первый", "второй", "третий"])
        for i in 1..<stitched.count {
            #expect(stitched[i].start >= stitched[i - 1].start)
        }
        for word in stitched {
            #expect(word.start >= 0 && word.start <= word.end)
        }

        // Verify TranscriptDocument validation accepts the stitched words.
        let channel = PipelineRunner.ChannelAudio(
            id: .host,
            originalURL: URL(fileURLWithPath: "/unused/h.wav"),
            recognitionURL: URL(fileURLWithPath: "/unused/h.wav"),
            originalRelPath: "raw/m.host_record.wav",
            recognitionRelPath: "raw/m.host_record.wav",
            sha256: "unused",
            frameCount: 49 * 16000,
            duration: 49,
            gigaamWords: stitched.map { $0.with(speaker: 1) },
            finalWords: stitched.map { $0.with(speaker: 1) },
            correctionStatus: .disabled
        )
        let doc = try PipelineRunner.assembleDocument(
            channels: [channel],
            resultID: "res_mono",
            aec: .init(requested: false, outcome: .disabled),
            playback: .init(status: .unavailable, mixPath: nil),
            additionalWarnings: [.init(code: "playback_mix_failed", sourceID: nil, message: "Synthetic text-only publication")]
        )
        #expect(doc.words.map(\.text) == ["первый", "второй", "третий"])
    }

    @Test func maskedMiddleWindowFallsBackToMidpointEdgesOnNonOverlappingGaps() {
        // Window 0 [0, 25] and Window 2 [48, 60] (Window 1 [24, 49] masked out by diarization).
        let w0 = win(0, 25, [
            w(24.10, 24.40, "внутри"),
            w(24.50, 24.90, "хвост")
        ])
        let w2 = win(48, 60, isLast: true, [
            w(48.10, 48.40, "голова"),
            w(48.50, 49.00, "дальше")
        ])
        let stitched = PipelineLogic.stitchWindows([w0, w2])
        #expect(stitched.map(\.text) == ["внутри", "дальше"])
    }

    @Test func singleWindowAndShortTrailingWindowWorkCleanly() {
        let single = win(0, 12, isLast: true, [
            w(0.10, 0.40, "привет"),
            w(11.60, 11.95, "пока")
        ])
        #expect(PipelineLogic.stitchWindows([single]).map(\.text) == ["привет", "пока"])

        let w0 = win(0, 25, [w(24.20, 24.55, "конец")])
        let w1 = win(24, 25.3, isLast: true, [w(24.52, 24.85, "Конец"), w(24.90, 25.25, "встречи")])
        #expect(PipelineLogic.stitchWindows([w0, w1]).map(\.text) == ["конец", "встречи"])
    }

    @Test func normalizationMatchesYoWithYeWithoutMergingShortIAndI() {
        let yoA = win(0, 25, [w(24.20, 24.56, "всё")])
        let yeB = win(24, 49, isLast: true, [w(24.56, 24.88, "Все"), w(24.92, 25.30, "готово")])
        #expect(PipelineLogic.stitchWindows([yoA, yeB]).map(\.text) == ["всё", "готово"])

        let iyA = win(0, 25, [w(24.20, 24.56, "мой")])
        let iB = win(24, 49, isLast: true, [w(24.50, 24.78, "мои"), w(24.82, 25.20, "файлы")])
        #expect(PipelineLogic.stitchWindows([iyA, iB]).map(\.text) == ["мой", "мои", "файлы"])
    }

    @Test func purePunctuationTokensDoNotCreateSpuriousAnchors() {
        let a = win(0, 25, [
            w(24.10, 24.40, "слово"),
            w(24.42, 24.48, "—")
        ])
        let b = win(24, 49, isLast: true, [
            w(24.50, 24.55, "—"),
            w(24.60, 24.90, "дальше")
        ])
        // Pure punctuation has empty seamKey, so no anchor is created; midpoint split keeps [<24.5] and [>=24.5].
        let stitched = PipelineLogic.stitchWindows([a, b])
        #expect(stitched.map(\.text) == ["слово", "—", "—", "дальше"])
    }

    @Test func preservesWordsWhenOneAdmittedOverlappingWindowIsEmpty() {
        let leftOnly = [
            win(0, 25, [w(24.68, 24.92, "нет")]),
            win(24, 49, isLast: true, [])
        ]
        #expect(PipelineLogic.stitchWindows(leftOnly).map(\.text) == ["нет"])

        let rightOnly = [
            win(0, 25, []),
            win(24, 49, isLast: true, [w(24.20, 24.40, "нет")])
        ]
        #expect(PipelineLogic.stitchWindows(rightOnly).map(\.text) == ["нет"])
    }

    @Test func distinguishesNumbersWithInternalSeparatorsInSeamKey() {
        let commaA = win(0, 25, [w(24.20, 24.40, "1,5")])
        let commaB = win(24, 49, isLast: true, [w(24.56, 24.80, "15")])
        #expect(PipelineLogic.stitchWindows([commaA, commaB]).map(\.text) == ["1,5", "15"])

        let colonA = win(0, 25, [w(24.20, 24.62, "10:30")])
        let colonB = win(24, 49, isLast: true, [w(24.56, 24.80, "1030")])
        #expect(PipelineLogic.stitchWindows([colonA, colonB]).map(\.text) == ["10:30", "1030"])

        let sameA = win(0, 25, [w(24.20, 24.56, "1,5,")])
        let sameB = win(24, 49, isLast: true, [w(24.44, 24.80, "1,5")])
        #expect(PipelineLogic.stitchWindows([sameA, sameB]).map(\.text) == ["1,5"])
    }

    @Test func doesNotPrefixMergeDistinctNumbersAcrossMidpoint() {
        let decimalA = win(0, 25, [w(24.32, 24.72, "12345,6")])
        let decimalB = win(24, 49, isLast: true, [w(24.56, 24.84, "123456")])
        #expect(PipelineLogic.stitchWindows([decimalA, decimalB]).map(\.text) == ["12345,6", "123456"])

        let prefixA = win(0, 25, [w(24.32, 24.72, "12345")])
        let prefixB = win(24, 49, isLast: true, [w(24.56, 24.84, "123456")])
        #expect(PipelineLogic.stitchWindows([prefixA, prefixB]).map(\.text) == ["12345", "123456"])
    }

    @Test(arguments: [
        ("−5", "5", ["−5", "5"]),
        ("+5", "5", ["+5", "5"]),
        ("-5", "+5", ["-5", "+5"]),
        ("−5", "-5", ["−5"]),
    ])
    func preservesNumericSignsAtTheSeam(left: String, right: String, expected: [String]) {
        let a = win(0, 25, [w(24.24, 24.60, left)])
        let b = win(24, 49, isLast: true, [w(24.56, 24.80, right)])
        #expect(PipelineLogic.stitchWindows([a, b]).map(\.text) == expected)
    }

    @Test func mergesTwoWordColdStartGapWhenSecondWordElongates() {
        let a = win(0, 25, [
            w(24.20, 24.44, "если"),
            w(24.48, 24.64, "всё")
        ])
        let b = win(24, 49, isLast: true, [
            w(24.64, 24.84, "Если"),
            w(24.88, 25.20, "всё"),
            w(25.24, 25.76, "хорошо")
        ])
        let stitched = PipelineLogic.stitchWindows([a, b])
        #expect(stitched.map(\.text) == ["если", "всё", "хорошо"])
    }

    @Test func discardsColdStartArtifactAfterMidpointThatOverlapsLeftAnchor() {
        let a = win(0, 25, [
            w(24.30, 24.44, "ну"),
            w(24.46, 24.64, "как")
        ])
        let b = win(24, 49, isLast: true, [
            w(24.52, 24.56, "к"),
            w(24.60, 24.74, "Как"),
            w(24.78, 25.10, "дела")
        ])
        let stitched = PipelineLogic.stitchWindows([a, b])
        #expect(stitched.map(\.text) == ["ну", "как", "дела"])
    }
}
