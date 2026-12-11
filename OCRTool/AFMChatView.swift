import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct AFMChatView: View {
    @Bindable var chatViewModel: AFMChatViewModel
    let diagnostics: ModelDiagnostics
    let isOCRRunning: Bool

    @State private var isShowingSettingsPopover = false
    @State private var isShowingImageImporter = false
    @State private var copiedMessageID: UUID?

    private var contextMeterFraction: Double {
        let limit = max(1, diagnostics.contextSize)
        return min(1.0, Double(chatViewModel.displayedContextTokenCount) / Double(limit))
    }

    private var contextMeterColor: Color {
        if contextMeterFraction >= 0.95 {
            return .red
        }
        if contextMeterFraction >= 0.80 {
            return .orange
        }
        return .secondary
    }

    var body: some View {
        VStack(spacing: 0) {
            chatToolbar
            Divider()
            transcriptArea
            Divider()
            composerArea
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            handleDroppedProviders(providers)
        }
        .fileImporter(
            isPresented: $isShowingImageImporter,
            allowedContentTypes: [.image],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first {
                    chatViewModel.attachImage(from: url, diagnostics: diagnostics)
                }
            case .failure(let error):
                chatViewModel.errorMessage = error.localizedDescription
                chatViewModel.suggestsNewChatOnError = false
            }
        }
    }

    private var chatToolbar: some View {
        HStack(spacing: 10) {
            Label("Session: \(diagnostics.variantName)", systemImage: "bubble.left.and.bubble.right")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

            Text("• \(chatViewModel.displayedContextTokenCount) / \(diagnostics.contextSize) tokens")
                .font(.caption.monospacedDigit())
                .foregroundStyle(contextMeterColor)
                .help(chatViewModel.draftTokenCount > 0
                    ? "Includes ~\(chatViewModel.draftTokenCount) draft input tokens"
                    : "Active session token usage")

            Spacer()

            Button {
                isShowingSettingsPopover.toggle()
            } label: {
                Label("Instructions & Options", systemImage: "slider.horizontal.3")
                    .font(.caption)
            }
            .controlSize(.small)
            .popover(isPresented: $isShowingSettingsPopover, arrowEdge: .bottom) {
                chatSettingsPopover
            }

            Button {
                chatViewModel.newChat()
            } label: {
                Label("New Chat", systemImage: "square.and.pencil")
                    .font(.caption)
            }
            .controlSize(.small)
            .disabled(!chatViewModel.hasActiveSession && chatViewModel.inputText.isEmpty && chatViewModel.attachedImage == nil)
            .keyboardShortcut("k", modifiers: .command)
            .help("Clear conversation and reset session context (⌘K)")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.2))
    }

    private var chatSettingsPopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("AFM Core Chat Settings")
                    .font(.headline)
                Spacer()
                Button("Reset Default") {
                    chatViewModel.resetSystemInstructionsToDefault()
                }
                .controlSize(.small)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("System Instructions")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                TextEditor(text: $chatViewModel.systemInstructions)
                    .font(.system(.caption, design: .monospaced))
                    .frame(height: 110)
                    .padding(4)
                    .background(Color(nsColor: .textBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(.separator, lineWidth: 1)
                    )
                if chatViewModel.hasActiveSession {
                    HStack {
                        Text("Applies when starting a new chat.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Apply & New Chat") {
                            chatViewModel.newChat()
                            isShowingSettingsPopover = false
                        }
                        .controlSize(.mini)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Temperature")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(String(format: "%.2f", chatViewModel.temperature))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Slider(value: $chatViewModel.temperature, in: 0.0...1.0, step: 0.05)
                    .controlSize(.small)
            }

            if diagnostics.supportsReasoning {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Reasoning Effort")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Picker("Reasoning", selection: $chatViewModel.reasoningLevel) {
                        ForEach(ChatReasoningLevelOption.allCases) { option in
                            Text(option.rawValue).tag(option)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                }
            }
        }
        .padding(16)
        .frame(width: 380)
    }

    private var transcriptArea: some View {
        Group {
            if chatViewModel.messages.isEmpty {
                emptyStateView
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            ForEach(chatViewModel.messages) { message in
                                messageRow(message)
                            }
                            Color.clear
                                .frame(height: 1)
                                .id("chat-bottom-anchor")
                        }
                        .padding(16)
                    }
                    .onChange(of: chatViewModel.messages.count) { _, _ in
                        scrollToBottom(proxy: proxy)
                    }
                    .onChange(of: chatViewModel.messages.last?.text) { _, _ in
                        scrollToBottom(proxy: proxy)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func scrollToBottom(proxy: ScrollViewProxy) {
        withAnimation(.easeOut(duration: 0.15)) {
            proxy.scrollTo("chat-bottom-anchor", anchor: .bottom)
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 12) {
            ContentUnavailableView(
                "Chat with \(diagnostics.variantName)",
                systemImage: "sparkles.rectangle.stack",
                description: Text("Send a message, instruction, or image below to start an on-device conversation.")
            )

            if !diagnostics.isAvailable {
                Label("SystemLanguageModel is currently unavailable: \(diagnostics.availabilityDescription)", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private func messageRow(_ message: ChatMessage) -> some View {
        HStack {
            if message.role == .user {
                Spacer(minLength: 80)
                userBubble(message)
            } else {
                assistantBubble(message)
                Spacer(minLength: 80)
            }
        }
    }

    private func userBubble(_ message: ChatMessage) -> some View {
        VStack(alignment: .trailing, spacing: 8) {
            if let thumbnail = message.attachedImageThumbnail {
                HStack(spacing: 6) {
                    Image(nsImage: thumbnail)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 48, height: 48)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    if let imageLabel = message.attachedImageLabel {
                        Text(imageLabel)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }

            Text(message.text)
                .font(.body)
                .textSelection(.enabled)
                .frame(alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.accentColor.opacity(0.25), lineWidth: 1)
        )
        .frame(maxWidth: 640, alignment: .trailing)
    }

    private func assistantBubble(_ message: ChatMessage) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(diagnostics.variantName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if message.isStreaming {
                    ProgressView()
                        .controlSize(.mini)
                }
                Spacer()
                if !message.text.isEmpty && !message.isStreaming {
                    Button {
                        copyToPasteboard(message.text, messageID: message.id)
                    } label: {
                        Label(
                            copiedMessageID == message.id ? "Copied" : "Copy",
                            systemImage: copiedMessageID == message.id ? "checkmark" : "doc.on.doc"
                        )
                        .font(.caption2)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            }

            if message.text.isEmpty && message.isStreaming {
                Text("Thinking…")
                    .font(.body)
                    .foregroundStyle(.secondary)
            } else if !message.text.isEmpty {
                Text(message.text)
                    .font(.body)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if let errorText = message.errorText {
                HStack(spacing: 8) {
                    Label(errorText, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                    if message.suggestsNewChat {
                        Spacer()
                        Button("New Chat") {
                            chatViewModel.newChat()
                        }
                        .controlSize(.small)
                    }
                }
            } else if message.wasStopped {
                Text("Stopped by user")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else if let usage = message.usage {
                HStack(spacing: 8) {
                    Text("\(usage.outputTokens) output tokens")
                    Text("• \(usage.totalTokens) total")
                    if let elapsed = message.elapsedSeconds {
                        Text("• \(String(format: "%.1fs", elapsed))")
                    }
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(.separator, lineWidth: 1)
        )
        .frame(maxWidth: 720, alignment: .leading)
    }

    private var composerArea: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let errorMessage = chatViewModel.errorMessage {
                HStack(spacing: 8) {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                    Spacer()
                    if chatViewModel.suggestsNewChatOnError {
                        Button("New Chat") {
                            chatViewModel.newChat()
                        }
                        .controlSize(.small)
                    }
                    Button {
                        chatViewModel.errorMessage = nil
                        chatViewModel.suggestsNewChatOnError = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            }

            if let attachedImage = chatViewModel.attachedImage {
                HStack(spacing: 8) {
                    Image(nsImage: attachedImage)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 36, height: 36)
                        .clipShape(RoundedRectangle(cornerRadius: 6))

                    Text(chatViewModel.attachedImageName ?? "Attached Image")
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Button {
                        chatViewModel.clearAttachedImage()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Remove attached image")
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
            }

            HStack(alignment: .bottom, spacing: 8) {
                Button {
                    isShowingImageImporter = true
                } label: {
                    Image(systemName: "photo.badge.plus")
                        .font(.title3)
                }
                .buttonStyle(.bordered)
                .disabled(!diagnostics.supportsVision || chatViewModel.isGenerating)
                .help(diagnostics.supportsVision
                    ? "Attach an image (or drag & drop / paste with ⌘V)"
                    : "Active model does not support .vision image attachments")

                ZStack(alignment: .topLeading) {
                    if chatViewModel.inputText.isEmpty {
                        Text("Message \(diagnostics.variantName)… (Return to send, Shift+Return for newline)")
                            .font(.body)
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 3)
                            .allowsHitTesting(false)
                    }

                    ChatInputTextView(
                        text: $chatViewModel.inputText,
                        onSubmit: {
                            guard chatViewModel.canSend(diagnostics: diagnostics) else { return }
                            chatViewModel.sendMessage(isOCRRunning: isOCRRunning)
                        },
                        onPasteImage: { image, name in
                            chatViewModel.attachImage(image, name: name, diagnostics: diagnostics)
                        }
                    )
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(.separator, lineWidth: 1)
                )

                if chatViewModel.isGenerating {
                    Button(role: .destructive) {
                        chatViewModel.stopGenerating()
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)
                } else {
                    Button {
                        chatViewModel.sendMessage(isOCRRunning: isOCRRunning)
                    } label: {
                        Label("Send", systemImage: "arrow.up.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!chatViewModel.canSend(diagnostics: diagnostics))
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.bar)
    }

    private func handleDroppedProviders(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else { return false }
        Task {
            let url: URL? = await withCheckedContinuation { continuation in
                _ = provider.loadObject(ofClass: URL.self) { loadedURL, _ in
                    continuation.resume(returning: loadedURL)
                }
            }
            guard let url else { return }
            let isImage = UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true
            guard isImage else {
                await MainActor.run {
                    chatViewModel.errorMessage = "Only image files can be attached in chat."
                    chatViewModel.suggestsNewChatOnError = false
                }
                return
            }
            await MainActor.run {
                chatViewModel.attachImage(from: url, diagnostics: diagnostics)
            }
        }
        return true
    }

    private func copyToPasteboard(_ text: String, messageID: UUID) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedMessageID = messageID
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if copiedMessageID == messageID {
                copiedMessageID = nil
            }
        }
    }
}
