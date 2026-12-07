import Foundation

/// Reading and editing use the same saved text.
public struct TranscriptTextPresentation: Sendable {
    public let editableText: [String: String]
    public let readingText: [String: String]

    public init(document: TranscriptDocument, overrides: [String: TranscriptTurnOverride] = [:]) {
        let words = Dictionary(uniqueKeysWithValues: document.words.map { ($0.id, $0) })
        let original = Dictionary(uniqueKeysWithValues: document.turns.map { turn in
            (turn.id, turn.wordIDs.compactMap { words[$0]?.text }.joined(separator: " "))
        })
        var editable = original
        for turn in document.turns {
            if let text = overrides[turn.id]?.text { editable[turn.id] = text }
        }
        editableText = editable
        readingText = editable
    }
}
