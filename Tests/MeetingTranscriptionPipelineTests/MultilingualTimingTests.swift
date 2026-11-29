import Testing
@testable import MeetingTranscriptionPipeline

@Suite struct MultilingualTimingTests {
    @Test func latePunctuationPreservesTextAndSpokenEnd() throws {
        let words = try multilingualWords([0, 1, 2, 3], frames: [33, 35, 37, 623],
                                          pieces: ["▁", "сло", "во", "."], step: 0.04)
        let word = try #require(words.first)
        #expect(words.count == 1)
        #expect(word.text == "слово.")
        #expect(word.start == 33 * 0.04)
        #expect(word.end == 38 * 0.04)
    }

    @Test func nearbyPunctuationAndSeparatedSpokenPiecesKeepTheirFrames() throws {
        let words = try multilingualWords([0, 1, 2, 3, 4], frames: [2, 55, 58, 60, 81],
                                          pieces: ["▁сло", "во", "!", "▁да", "?"], step: 0.04)
        #expect(words.map(\.text) == ["слово!", "да?"])
        #expect(words.map(\.end) == [59 * 0.04, 61 * 0.04])
    }
}
