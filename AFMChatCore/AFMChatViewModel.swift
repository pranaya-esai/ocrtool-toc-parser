import AppKit
import Foundation
import FoundationModels
import Observation

enum ChatMessageRole: Sendable, Equatable {
    case user
    case assistant
}

enum ChatReasoningLevelOption: String, CaseIterable, Identifiable, Sendable {
    case automatic = "Auto"
    case light = "Light"
    case moderate = "Moderate"
    case deep = "Deep"

    var id: Self { self }

    var contextReasoningLevel: ContextOptions.ReasoningLevel? {
        switch self {
        case .automatic: nil
        case .light: .light
        case .moderate: .moderate
        case .deep: .deep
        }
    }
}

struct ChatMessage: Identifiable {
    let id: UUID
    let role: ChatMessageRole
    var text: String
    let timestamp: Date
    let attachedImageLabel: String?
    let attachedImageThumbnail: NSImage?
    var usage: SavedUsage?
    var elapsedSeconds: Double?
    var isStreaming: Bool
    var wasStopped: Bool
    var errorText: String?
    var suggestsNewChat: Bool

    init(
        id: UUID = UUID(),
        role: ChatMessageRole,
        text: String,
        timestamp: Date = Date(),
        attachedImageLabel: String? = nil,
        attachedImageThumbnail: NSImage? = nil,
        usage: SavedUsage? = nil,
        elapsedSeconds: Double? = nil,
        isStreaming: Bool = false,
        wasStopped: Bool = false,
        errorText: String? = nil,
        suggestsNewChat: Bool = false
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.timestamp = timestamp
        self.attachedImageLabel = attachedImageLabel
        self.attachedImageThumbnail = attachedImageThumbnail
        self.usage = usage
        self.elapsedSeconds = elapsedSeconds
        self.isStreaming = isStreaming
        self.wasStopped = wasStopped
        self.errorText = errorText
        self.suggestsNewChat = suggestsNewChat
    }
}

@Observable
@MainActor
final class AFMChatViewModel {
    var messages: [ChatMessage] = []
    var inputText: String = "" {
        didSet {
            if oldValue != inputText {
                scheduleDraftTokenEstimate()
            }
        }
    }
    var systemInstructions: String = AFMChatDefaults.systemPrompt {
        didSet {
            if oldValue != systemInstructions {
                scheduleInstructionTokenEstimate()
            }
        }
    }
    var temperature: Double = AFMChatDefaults.defaultTemperature
    var reasoningLevel: ChatReasoningLevelOption = .automatic

    var attachedImage: NSImage?
    var attachedImageName: String?

    var isGenerating: Bool = false
    var errorMessage: String?
    var suggestsNewChatOnError: Bool = false
    var lastUsage: SavedUsage?
    var transcriptTokenCount: Int = 0
    var draftTokenCount: Int = 0
    var instructionTokenCount: Int = 0

    @ObservationIgnored
    private var session: LanguageModelSession?
    @ObservationIgnored
    private var generationTask: Task<Void, Never>?
    @ObservationIgnored
    private var activeGenerationID: UUID?
    @ObservationIgnored
    private var draftTokenTask: Task<Void, Never>?
    @ObservationIgnored
    private var instructionTokenTask: Task<Void, Never>?

    init() {
        scheduleInstructionTokenEstimate()
    }

    var hasActiveSession: Bool {
        session != nil || !messages.isEmpty
    }

    var displayedContextTokenCount: Int {
        let base = session == nil ? instructionTokenCount : transcriptTokenCount
        return base + draftTokenCount
    }

    func canSend(diagnostics: ModelDiagnostics) -> Bool {
        guard !isGenerating, diagnostics.isAvailable else { return false }
        let hasText = !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasImage = attachedImage != nil && diagnostics.supportsVision
        return hasText || hasImage
    }

    func attachImage(from url: URL, diagnostics: ModelDiagnostics) {
        guard diagnostics.supportsVision else {
            errorMessage = "Active model (\(diagnostics.variantName)) does not support .vision image attachments."
            suggestsNewChatOnError = false
            return
        }

        let didAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }

        guard let image = NSImage(contentsOf: url) else {
            errorMessage = "Could not load image '\(url.lastPathComponent)'."
            suggestsNewChatOnError = false
            return
        }

        errorMessage = nil
        suggestsNewChatOnError = false
        attachedImage = image
        attachedImageName = url.lastPathComponent
    }

    func attachImage(_ image: NSImage, name: String = "Pasted Image", diagnostics: ModelDiagnostics) {
        guard diagnostics.supportsVision else {
            errorMessage = "Active model (\(diagnostics.variantName)) does not support .vision image attachments."
            suggestsNewChatOnError = false
            return
        }
        errorMessage = nil
        suggestsNewChatOnError = false
        attachedImage = image
        attachedImageName = name
    }

    func clearAttachedImage() {
        attachedImage = nil
        attachedImageName = nil
    }

    func sendMessage(isOCRRunning: Bool = false) {
        guard !isGenerating else { return }

        let latestDiagnostics = ModelDiagnostics.current()
        guard latestDiagnostics.isAvailable else {
            errorMessage = "SystemLanguageModel is not available: \(latestDiagnostics.availabilityDescription)"
            suggestsNewChatOnError = false
            return
        }

        if isOCRRunning {
            errorMessage = "OCR extraction is currently running on SystemLanguageModel. Wait for it to finish or stop it before sending a chat message."
            suggestsNewChatOnError = false
            return
        }

        let pendingImage = latestDiagnostics.supportsVision ? attachedImage : nil
        let pendingImageName = pendingImage != nil ? (attachedImageName ?? "Attached Image") : nil
        let attachedCGImage = pendingImage.flatMap(cgImage(from:))
        if pendingImage != nil && attachedCGImage == nil {
            errorMessage = "Could not extract image data from the attached image."
            suggestsNewChatOnError = false
            return
        }

        let promptText = AFMChatPromptComposer.compose(
            userMessage: inputText,
            hasImageAttachment: attachedCGImage != nil
        )
        guard !promptText.isEmpty else { return }

        errorMessage = nil
        suggestsNewChatOnError = false

        let userMessage = ChatMessage(
            role: .user,
            text: promptText,
            attachedImageLabel: pendingImageName,
            attachedImageThumbnail: pendingImage
        )
        let assistantMessageID = UUID()
        let assistantPlaceholder = ChatMessage(
            id: assistantMessageID,
            role: .assistant,
            text: "",
            isStreaming: true
        )

        messages.append(userMessage)
        messages.append(assistantPlaceholder)

        inputText = ""
        attachedImage = nil
        attachedImageName = nil

        let activeSession = ensureSession()
        let generationID = UUID()
        activeGenerationID = generationID
        isGenerating = true

        let options = GenerationOptions(temperature: temperature)
        let contextOptions = ContextOptions(reasoningLevel: reasoningLevel.contextReasoningLevel)

        generationTask = Task { [weak self] in
            guard let self else { return }
            let clock = ContinuousClock()
            let start = clock.now
            var latestUsage: LanguageModelSession.Usage?

            do {
                let stream = activeSession.streamResponse(options: options, contextOptions: contextOptions) {
                    promptText
                    if let attachedCGImage {
                        Attachment(attachedCGImage).label("input_image")
                    }
                }

                for try await snapshot in stream {
                    try Task.checkCancellation()
                    guard self.activeGenerationID == generationID else { return }
                    latestUsage = snapshot.usage
                    self.transcriptTokenCount = snapshot.usage.totalTokenCount
                    self.updateMessage(id: assistantMessageID) { msg in
                        msg.text = snapshot.content
                    }
                }

                try Task.checkCancellation()
                guard self.activeGenerationID == generationID else { return }

                let elapsed = start.duration(to: clock.now)
                let elapsedSeconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                let finalUsage = latestUsage ?? activeSession.usage
                let savedUsage = SavedUsage(
                    inputTokens: finalUsage.input.totalTokenCount,
                    cachedInputTokens: finalUsage.input.cachedTokenCount,
                    outputTokens: finalUsage.output.totalTokenCount,
                    reasoningTokens: finalUsage.output.reasoningTokenCount,
                    totalTokens: finalUsage.totalTokenCount
                )

                self.lastUsage = savedUsage
                self.updateMessage(id: assistantMessageID) { msg in
                    msg.isStreaming = false
                    msg.usage = savedUsage
                    msg.elapsedSeconds = elapsedSeconds
                }

                if let count = await AFMChatPromptComposer.tokenCount(for: activeSession.transcript) {
                    guard self.activeGenerationID == generationID else { return }
                    self.transcriptTokenCount = count
                } else {
                    self.transcriptTokenCount = savedUsage.totalTokens
                }
            } catch {
                guard self.activeGenerationID == generationID else { return }
                let mapped = AFMChatErrorMapper.map(error, isCancelled: Task.isCancelled)
                self.updateMessage(id: assistantMessageID) { msg in
                    msg.isStreaming = false
                    if Task.isCancelled || error is CancellationError {
                        msg.wasStopped = true
                        if msg.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            msg.text = "Response stopped."
                        }
                    } else {
                        msg.errorText = mapped.message
                        msg.suggestsNewChat = mapped.suggestsNewChat
                    }
                }
                if let count = await AFMChatPromptComposer.tokenCount(for: activeSession.transcript) {
                    guard self.activeGenerationID == generationID else { return }
                    self.transcriptTokenCount = count
                }
            }

            if self.activeGenerationID == generationID {
                self.isGenerating = false
                self.generationTask = nil
                self.activeGenerationID = nil
            }
        }
    }

    func stopGenerating() {
        guard isGenerating else { return }
        generationTask?.cancel()
    }

    func newChat() {
        generationTask?.cancel()
        generationTask = nil
        activeGenerationID = nil
        isGenerating = false
        session = nil
        messages = []
        lastUsage = nil
        transcriptTokenCount = 0
        errorMessage = nil
        suggestsNewChatOnError = false
    }

    func resetSystemInstructionsToDefault() {
        systemInstructions = AFMChatDefaults.systemPrompt
    }

    private func ensureSession() -> LanguageModelSession {
        if let existing = session {
            return existing
        }
        let trimmedInstructions = systemInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
        let created = LanguageModelSession(
            model: .default,
            tools: [],
            instructions: trimmedInstructions.isEmpty ? nil : trimmedInstructions
        )
        created.transcriptErrorHandlingPolicy = .revertTranscript
        session = created
        return created
    }

    private func scheduleDraftTokenEstimate() {
        draftTokenTask?.cancel()
        let text = inputText
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            draftTokenCount = 0
            return
        }
        draftTokenTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let count = await AFMChatPromptComposer.tokenCount(forText: trimmed) ?? 0
            guard !Task.isCancelled, let self else { return }
            self.draftTokenCount = count
        }
    }

    private func scheduleInstructionTokenEstimate() {
        instructionTokenTask?.cancel()
        let trimmed = systemInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            instructionTokenCount = 0
            return
        }
        instructionTokenTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let count = await AFMChatPromptComposer.tokenCount(forInstructions: trimmed) ?? 0
            guard !Task.isCancelled, let self else { return }
            self.instructionTokenCount = count
        }
    }

    private func updateMessage(id: UUID, update: (inout ChatMessage) -> Void) {
        guard let idx = messages.firstIndex(where: { $0.id == id }) else { return }
        update(&messages[idx])
    }

    private func cgImage(from nsImage: NSImage) -> CGImage? {
        var proposedRect = NSRect(origin: .zero, size: nsImage.size)
        return nsImage.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil)
    }
}
