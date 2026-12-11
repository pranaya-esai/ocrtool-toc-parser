import Foundation
import FoundationModels

/// Defaults for the standalone on-device AFM Core chat workspace.
enum AFMChatDefaults {
    static let systemPrompt = """
    You are a helpful, concise assistant running locally on Apple Foundation Models.
    Follow the user's instructions carefully. When an image is attached, examine it closely to answer the prompt.
    """

    static let defaultTemperature: Double = 0.7
}

/// Pure, UI-free prompt composer and token-estimation helpers for AFM Core chat.
enum AFMChatPromptComposer {
    nonisolated static func compose(
        userMessage: String,
        hasImageAttachment: Bool
    ) -> String {
        let trimmedUser = userMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedUser.isEmpty {
            return trimmedUser
        }
        return hasImageAttachment ? "Analyze the attached image." : ""
    }

    nonisolated static func tokenCount(forText text: String) async -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 0 }
        return try? await SystemLanguageModel.default.tokenCount(for: Prompt(trimmed))
    }

    nonisolated static func tokenCount(forInstructions instructions: String) async -> Int? {
        let trimmed = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 0 }
        return try? await SystemLanguageModel.default.tokenCount(for: Instructions(trimmed))
    }

    nonisolated static func tokenCount(for transcript: Transcript) async -> Int? {
        try? await SystemLanguageModel.default.tokenCount(for: Array(transcript))
    }
}

/// User-facing error summary and recovery hint for AFM Core chat turns.
struct AFMChatErrorPresentation: Sendable, Equatable {
    let message: String
    let suggestsNewChat: Bool
}

/// Maps `FoundationModels` and cancellation errors into actionable chat messages.
enum AFMChatErrorMapper {
    nonisolated static func map(_ error: Error, isCancelled: Bool = false) -> AFMChatErrorPresentation {
        if isCancelled || error is CancellationError {
            return AFMChatErrorPresentation(message: "Response stopped.", suggestsNewChat: false)
        }

        if let sessionError = error as? LanguageModelSession.Error {
            switch sessionError {
            case .concurrentRequests:
                return AFMChatErrorPresentation(
                    message: "AFM Core is already responding to another request. Wait for it to finish or stop it first.",
                    suggestsNewChat: false
                )
            case .transcriptMutationWhileResponding:
                return AFMChatErrorPresentation(
                    message: "The conversation cannot be modified while a response is in progress.",
                    suggestsNewChat: false
                )
            @unknown default:
                return AFMChatErrorPresentation(
                    message: sessionError.localizedDescription,
                    suggestsNewChat: false
                )
            }
        }

        if let modelError = error as? LanguageModelError {
            switch modelError {
            case .contextSizeExceeded(let info):
                return AFMChatErrorPresentation(
                    message: "Context window exceeded (\(info.tokenCount) / \(info.contextSize) tokens). Shorten the input or start a new chat.",
                    suggestsNewChat: true
                )
            case .rateLimited(let info):
                if let resetDate = info.resetDate {
                    let formatted = resetDate.formatted(date: .omitted, time: .shortened)
                    return AFMChatErrorPresentation(
                        message: "AFM Core is temporarily rate-limited (resets around \(formatted)).",
                        suggestsNewChat: false
                    )
                }
                return AFMChatErrorPresentation(
                    message: "AFM Core is temporarily rate-limited. Please wait and try again.",
                    suggestsNewChat: false
                )
            case .guardrailViolation:
                return AFMChatErrorPresentation(
                    message: "Request was blocked by Apple Foundation Models safety guardrails.",
                    suggestsNewChat: false
                )
            case .refusal:
                return AFMChatErrorPresentation(
                    message: "AFM Core declined to fulfill this request.",
                    suggestsNewChat: false
                )
            case .unsupportedCapability(let info):
                return AFMChatErrorPresentation(
                    message: "Active model does not support a requested capability: \(info.debugDescription)",
                    suggestsNewChat: false
                )
            case .unsupportedTranscriptContent:
                return AFMChatErrorPresentation(
                    message: "The attached content is not supported in this model session.",
                    suggestsNewChat: false
                )
            case .unsupportedGenerationGuide:
                return AFMChatErrorPresentation(
                    message: "A generation guide constraint is not supported by the active model.",
                    suggestsNewChat: false
                )
            case .unsupportedLanguageOrLocale:
                return AFMChatErrorPresentation(
                    message: "The prompt language or locale is not supported by the active model.",
                    suggestsNewChat: false
                )
            case .timeout:
                return AFMChatErrorPresentation(
                    message: "The model request timed out. Please try again.",
                    suggestsNewChat: false
                )
            @unknown default:
                return AFMChatErrorPresentation(
                    message: modelError.localizedDescription,
                    suggestsNewChat: false
                )
            }
        }

        return AFMChatErrorPresentation(
            message: error.localizedDescription,
            suggestsNewChat: false
        )
    }
}
