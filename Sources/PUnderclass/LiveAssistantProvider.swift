import Foundation

enum LiveAssistantProvider: String, CaseIterable, Identifiable, Sendable {
    case openAI
    case gemini

    var id: String { rawValue }

    var title: String {
        switch self {
        case .openAI:
            "OpenAI"
        case .gemini:
            "Google Gemini"
        }
    }

    var model: String {
        switch self {
        case .openAI:
            LiveAssistantConfiguration.production.model
        case .gemini:
            LiveAssistantConfiguration.gemini37Flash.model
        }
    }

    var reasoningDescription: String {
        switch self {
        case .openAI:
            "low reasoning · Priority"
        case .gemini:
            "medium thinking"
        }
    }

    var keyName: String {
        switch self {
        case .openAI:
            "OpenAI API key"
        case .gemini:
            "Gemini API key"
        }
    }
}

enum InterviewAnswerModel: String, CaseIterable {
    case luna, sol, astra

    var title: String {
        switch self {
        case .luna: "GPT-5.6 Luna"
        case .sol: "GPT-6.2 Sol"
        case .astra: "GPT-6.3 Astra"
        }
    }

    var configuration: LiveAssistantConfiguration {
        switch self {
        case .luna: .production
        case .sol: .recall
        case .astra: LiveAssistantConfiguration(
            model: "gpt-6.3-astra", reasoningEffort: .low, serviceTier: "priority"
        )
        }
    }

    static func preferenceKey(for mode: AssistantAnswerMode) -> String {
        "PUnderclass.InterviewAnswerModel.\(mode.rawValue)"
    }

    static func stored(
        for mode: AssistantAnswerMode, defaults: UserDefaults = .standard
    ) -> Self {
        let value = defaults.string(forKey: preferenceKey(for: mode)) ?? ""
        return Self(rawValue: value) ?? (mode == .recall ? .sol : .luna)
    }
}
