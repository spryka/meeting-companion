public enum EchoCancellationMode: String, Codable, Sendable, CaseIterable {
    case off, auto, on
}

public struct MuteSampleRange: Codable, Equatable, Sendable {
    public let startFrame: Int64
    public let endFrame: Int64

    public init(startFrame: Int64, endFrame: Int64) {
        self.startFrame = startFrame
        self.endFrame = endFrame
    }

    public static func validated(_ ranges: [Self]?, hostFrames: Int64) -> [Self]? {
        guard let ranges else { return nil }
        var previousEnd: Int64 = 0
        for range in ranges {
            guard range.startFrame >= previousEnd, range.startFrame < range.endFrame,
                  range.endFrame <= hostFrames else { return nil }
            previousEnd = range.endFrame
        }
        return ranges
    }
}
