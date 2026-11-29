public enum DiarizationModel: String, Codable, Sendable {
    case nemotron
    case community1
    case ediar

    public var title: String {
        switch self {
        case .nemotron: "Nemotron"
        case .community1: "Pyannote Community-1"
        case .ediar: "eDIAR"
        }
    }

    public var speakerLimit: Int? { self == .nemotron ? 8 : nil }
}

public enum RecognitionPipeline: String, CaseIterable, Sendable {
    case gigaamV3 = "gigaam-v3"
    case gigaamV3Parakeet = "gigaam-v3-parakeet"
    case multilingualV2RuEn = "gigaam-multilingual-v2-ru-en"
    case multilingualV2RuEnEDIAR = "gigaam-multilingual-v2-ru-en-ediar"

    public var title: String {
        switch self {
        case .gigaamV3: "GigaAM v3"
        case .gigaamV3Parakeet: "GigaAM v3 + Parakeet"
        case .multilingualV2RuEn: "GigaAM Multilingual-v2 ru-en"
        case .multilingualV2RuEnEDIAR: Self.multilingualV2RuEn.title + " + eDIAR"
        }
    }

    public var recognitionModel: String {
        usesMultilingual ? Self.multilingualV2RuEn.title : Self.gigaamV3.title
    }

    public var usesMultilingual: Bool {
        switch self {
        case .multilingualV2RuEn, .multilingualV2RuEnEDIAR: true
        case .gigaamV3, .gigaamV3Parakeet: false
        }
    }
    public var usesParakeet: Bool { self == .gigaamV3Parakeet }
    public var diarizationModel: DiarizationModel {
        switch self {
        case .multilingualV2RuEnEDIAR: .ediar
        default: .nemotron
        }
    }

    public var modelTitles: [String] {
        switch self {
        case .multilingualV2RuEnEDIAR: [diarizationModel.title, "Nemotron", "WeSpeaker", recognitionModel]
        case .gigaamV3Parakeet: [diarizationModel.title, recognitionModel, "Parakeet"]
        default: [diarizationModel.title, recognitionModel]
        }
    }
}
