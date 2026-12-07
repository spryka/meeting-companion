import Foundation
import MeetingCompanionCore
import Testing
@testable import MeetingCompanionApp

@MainActor
struct TranscriptRowParityTests {
    @Test func onlyAdjacentMatchingRowsContinue() {
        typealias Row = TranscriptReviewWindowModel.Row
        let person = UUID()

        func row(_ id: String, name: String = "Анна", personID: UUID? = nil,
                 origin: String? = "automaticVoiceMatch", voice: String = "speaker-1",
                 source: TranscriptDocument.SourceID = .host, named: Bool = true) -> Row {
            Row(id: id, start: 0, name: name, text: id, speakerID: voice, sourceID: source,
                hasSavedName: named, nameOrigin: origin, personID: personID)
        }

        let rows = [
            row("first", personID: person),
            row("automatic-continuation", personID: person),
            row("trimmed-continuation", name: " Анна ", personID: person),
            row("manual", personID: person, origin: "manual"),
            row("namesake", personID: UUID(), origin: "manual"),
            row("return", personID: person),
            row("renamed", name: "Анна Л.", personID: person),
            row("other-voice", name: "Анна Л.", personID: person, voice: "speaker-2"),
            row("other-source", name: "Анна Л.", personID: person, voice: "speaker-2", source: .remote),
            row("unknown-identity", name: "Анна Л.", voice: "speaker-2", source: .remote),
            row("unknown-identity-continuation", name: "Анна Л.", voice: "speaker-2", source: .remote),
            row("legacy", origin: nil),
            row("legacy-continuation", origin: nil),
            row("unnamed-first", name: "Speaker 1", origin: nil, named: false),
            row("unnamed-second", name: "Speaker 1", origin: nil, named: false),
            row("manual-with-default-label", name: "Speaker 1", origin: nil)
        ]

        #expect(rows[2].name == " Анна ")
        #expect(TranscriptReviewWindowModel.continuationTurnIDs(in: rows) == [
            "automatic-continuation", "trimmed-continuation", "unknown-identity-continuation", "legacy-continuation", "unnamed-second"
        ])
    }

    @Test(arguments: [14.99, 15.0])
    func continuationPauseIsMeasuredFromPreviousEnd(gap: Double) {
        let rows: [TranscriptReviewWindowModel.Row] = [
            .init(id: "first", start: 0, name: "Анна", text: "До", hasSavedName: true, end: 10),
            .init(id: "next", start: 10 + gap, name: "Анна", text: "После", hasSavedName: true, end: 30)
        ]
        #expect(TranscriptReviewWindowModel.continuationTurnIDs(in: rows) == (gap < 15 ? ["next"] : []))
    }

    @Test(arguments: [16.05, 16.06])
    func continuationPauseToleratesBinaryFloatingPointError(nextStart: Double) {
        let rows: [TranscriptReviewWindowModel.Row] = [
            .init(id: "first", start: 0, name: "Анна", text: "До", hasSavedName: true, end: 1.06),
            .init(id: "next", start: nextStart, name: "Анна", text: "После", hasSavedName: true, end: 18)
        ]
        #expect(TranscriptReviewWindowModel.continuationTurnIDs(in: rows) == (nextStart == 16.05 ? ["next"] : []))
    }

    @Test func continuationTimecodeKeepsControlAttributesWhenItsTextIsHidden() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/MeetingCompanionApp/TranscriptReviewWindow.swift"),
                                encoding: .utf8)
        let rowStart = try #require(source.range(of: "private func transcriptTurn(")?.lowerBound)
        let rowEnd = try #require(source.range(of: "private func speakerOrigin(")?.lowerBound)
        let row = source[rowStart..<rowEnd]
        let labelStart = try #require(row.range(of: "Text(timecode)")?.lowerBound)
        let labelEnd = try #require(row.range(of: ".buttonStyle(.plain)")?.lowerBound)
        let timecodeLabel = row[labelStart..<labelEnd]
        #expect(row.contains("let showTimecode = !continuesSpeaker || showActions || highlighted"))
        for trigger in ["hoveredTurnID", "focusedControl?.turnID", "accessibilityControl?.turnID"] {
            #expect(row.contains(trigger + " == row.id"))
        }
        #expect(timecodeLabel.contains(".opacity(showTimecode ? 1 : 0)"))
        #expect(timecodeLabel.contains(".frame(width: narrow ? 44 : 48, height: 28, alignment: .leading)"))
        #expect(timecodeLabel.contains(".contentShape(Rectangle())"))
        #expect(row.contains(".disabled(!model.playbackEnabled)"))
        #expect(row.contains(".focused($focusedControl, equals: .timecode(row.id))"))
        #expect(row.contains(".accessibilityFocused($accessibilityControl, equals: .timecode(row.id))"))
        #expect(row.contains(".accessibilityLabel(\"Перейти к \" + timecode)"))
        #expect(row.contains("if continuesSpeaker {\n                HStack"))
        #expect(row.contains("turnText(row, announceSpeaker: true)"))
        #expect(row.contains(".accessibilityLabel(announceSpeaker ? \"\\(row.name). \\(row.text)\" : row.text)"))
    }

    @Test func editingTheMiddleTurnRecomputesBothBoundaries() async throws {
        let fixture = try SpeakerReviewFixture(voiceCount: 1, turnsPerVoice: 4)
        defer { fixture.close() }
        let edits = TranscriptEditsRepository(recordingDirectory: fixture.root)
        let assignment = TranscriptTurnOverride(displayName: "Анна", assignment: .init(
            personID: UUID(), origin: "automaticVoiceMatch"))
        _ = try edits.saveEdits(resultID: "v1", overrides: ["t0": assignment, "t1": assignment, "t2": assignment])
        let model = try await fixture.open(repository: edits)

        #expect(TranscriptReviewWindowModel.continuationTurnIDs(in: model.rows) == ["t1", "t2"])
        model.openVoiceReview(anchorTurnID: "t1")
        #expect(model.voiceDraft?.anchorTurnID == "t1" && model.voiceDraft?.scope == .group)
        model.updateVoiceName("Мария")
        #expect(model.voiceDraft?.preview?.affectedTurnsCount == 4)
        model.setVoiceScope(.single)
        #expect(model.voiceDraft?.preview?.affectedTurnIDs == ["t1"])
        model.confirmVoiceAssignment(try #require(model.voiceDraft))
        #expect(model.rows.map(\.name) == ["Анна", "Мария", "Анна", "Speaker 1"])
        #expect(TranscriptReviewWindowModel.continuationTurnIDs(in: model.rows).isEmpty)
    }
}
