import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @State private var viewModel = OCRDiagnosticsViewModel()
    @State private var isShowingImageImporter = false
    @State private var isShowingFolderImporter = false
    @State private var isSystemPromptExpanded = false
    @State private var selectedTab: OutputTab = .finalResponse

    private enum OutputTab: String, CaseIterable, Identifiable {
        case finalResponse = "LLM Response"
        case rawToolOutput = "Raw OCRTool Output"
        case toolAndUsage = "Tool Calls & Usage"

        var id: Self { self }
    }

    var body: some View {
        VStack(spacing: 0) {
            diagnosticsHeader
            Divider()
            HSplitView {
                leftPane
                    .frame(minWidth: 340, idealWidth: 400, maxHeight: .infinity)
                    .clipped()
                rightPane
                    .frame(minWidth: 460, idealWidth: 560, maxHeight: .infinity)
                    .clipped()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 900, minHeight: 640)
        .onAppear {
            viewModel.refreshDiagnostics()
        }
        .fileImporter(
            isPresented: $isShowingImageImporter,
            allowedContentTypes: [.image],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first {
                    viewModel.selectImage(url: url)
                }
            case .failure(let error):
                viewModel.errorMessage = error.localizedDescription
            }
        }
        .fileImporter(
            isPresented: $isShowingFolderImporter,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first {
                    viewModel.selectOutputFolder(url: url)
                }
            case .failure(let error):
                viewModel.errorMessage = error.localizedDescription
            }
        }
    }

    private var diagnosticsHeader: some View {
        HStack(spacing: 12) {
            Image(systemName: "doc.text.viewfinder")
                .font(.title2)
                .foregroundStyle(.tint)

            VStack(alignment: .leading, spacing: 2) {
                Text("AFM OCRTool Diagnostics")
                    .font(.headline)
                Text("Variant: \(viewModel.diagnostics.variantName) • Context: \(viewModel.diagnostics.contextSize) tokens • \(viewModel.diagnostics.availabilityDescription)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            capabilityBadge("Vision", enabled: viewModel.diagnostics.supportsVision)
            capabilityBadge("Tools", enabled: viewModel.diagnostics.supportsToolCalling)
            capabilityBadge("Guided", enabled: viewModel.diagnostics.supportsGuidedGeneration)
            capabilityBadge("Reasoning", enabled: viewModel.diagnostics.supportsReasoning)

            Button {
                viewModel.refreshDiagnostics()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .help("Refresh SystemLanguageModel diagnostics")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func capabilityBadge(_ title: String, enabled: Bool) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(enabled ? Color.green : Color.secondary.opacity(0.4))
                .frame(width: 7, height: 7)
            Text(title)
                .font(.caption.weight(.medium))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.quaternary.opacity(0.6), in: Capsule())
    }

    private var leftPane: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button("Select Image…") {
                    isShowingImageImporter = true
                }

                Spacer()

                HStack(spacing: 8) {
                    Button {
                        viewModel.startOCR()
                    } label: {
                        if viewModel.isRunning {
                            ProgressView()
                                .controlSize(.small)
                                .padding(.trailing, 4)
                        }
                        Text(viewModel.isRunning ? "Extracting…" : "Run OCRTool")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(viewModel.selectedImageURL == nil || viewModel.isRunning)

                    Button(role: .destructive) {
                        viewModel.stopOCR()
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)
                    .disabled(!viewModel.isRunning)
                    .help("Stop the running OCR extraction")
                }
            }

            if let url = viewModel.selectedImageURL {
                HStack {
                    Text(url.lastPathComponent)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    if let dims = viewModel.imageDimensions {
                        if viewModel.preprocessingMode != .none,
                           let processedDims = viewModel.processedImageDimensions,
                           processedDims != dims {
                            Text("\(dims) → \(processedDims)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Text(dims)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            preprocessingControls

            Group {
                if let image = viewModel.displayedImage {
                    ScrollView([.horizontal, .vertical]) {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: .infinity)
                    }
                    .frame(maxWidth: .infinity, minHeight: 140, maxHeight: .infinity)
                    .background(Color(nsColor: .textBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(.separator, lineWidth: 1)
                    )
                    .overlay(alignment: .topTrailing) {
                        if viewModel.isPreprocessing && viewModel.previewImage == nil {
                            HStack(spacing: 6) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Applying filter…")
                                    .font(.caption2.weight(.medium))
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(.regularMaterial, in: Capsule())
                            .padding(8)
                        }
                    }
                } else {
                    ContentUnavailableView(
                        "No Image Selected",
                        systemImage: "photo.badge.plus",
                        description: Text("Click “Select Image…” or drop an image (such as documents/testImage1.png) here.")
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
                }
            }
            .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                guard let provider = providers.first else { return false }
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in
                        viewModel.selectImage(url: url)
                    }
                }
                return true
            }

            HStack(spacing: 8) {
                Text("Page / Ref")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                TextField("Optional (e.g. 7 or Appendix-A)", text: $viewModel.pageReference)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Custom Prompt (Optional)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                TextField("Leave blank to use default OCR extraction", text: $viewModel.optionalCustomPrompt, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...3)
            }

            DisclosureGroup(isExpanded: $isSystemPromptExpanded) {
                ScrollView(.vertical) {
                    Text(OCRPromptDefaults.systemPrompt)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(height: 110)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
                .padding(.top, 4)
            } label: {
                HStack {
                    Text("Built-in System Prompt")
                        .font(.caption.weight(.medium))
                    Spacer()
                    if let tokens = viewModel.systemPromptTokenCount {
                        Text("\(tokens) tokens")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            outputPersistenceControls
        }
        .padding(16)
    }

    private var preprocessingControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Toggle("Pre-processing", isOn: $viewModel.isPreprocessingEnabled)
                    .font(.caption.weight(.medium))
                    .toggleStyle(.switch)
                    .controlSize(.small)

                if viewModel.isPreprocessing {
                    ProgressView()
                        .controlSize(.mini)
                }

                Spacer()

                if viewModel.isPreprocessingEnabled {
                    Picker("Preview", selection: $viewModel.showPreprocessedPreview) {
                        Text("Original").tag(false)
                        Text("Live Filter").tag(true)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .frame(width: 150)
                }
            }

            if viewModel.isPreprocessingEnabled {
                Picker("Filter", selection: $viewModel.activeFilterPreset) {
                    Text("Clarity").tag(ImagePreprocessingMode.clarity)
                    Text("Ink Suppression").tag(ImagePreprocessingMode.inkSuppression)
                    Text("Clarity + Ink").tag(ImagePreprocessingMode.clarityAndInkSuppression)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
            }

            if viewModel.preprocessingMode.usesInkSuppression {
                HStack(spacing: 8) {
                    Text("Ink Fade")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Slider(value: $viewModel.stampSuppressionStrength, in: 0.50...1.0, step: 0.01)
                        .controlSize(.small)
                    Text("\(Int((viewModel.stampSuppressionStrength * 100).rounded()))%")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 34, alignment: .trailing)
                }
            }
        }
        .padding(8)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
    }

    private var outputPersistenceControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Toggle("Auto-save output (.md + .json)", isOn: $viewModel.autoSaveEnabled)
                    .font(.caption)
                Spacer()
                Button("Folder…") {
                    isShowingFolderImporter = true
                }
                .controlSize(.small)
                if viewModel.customOutputFolderURL != nil {
                    Button("Reset") {
                        viewModel.resetOutputFolderToDefault()
                    }
                    .controlSize(.small)
                }
            }
            Text("Save location: \(viewModel.effectiveOutputFolderLabel)")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(8)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
    }

    private var rightPane: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Picker("Output", selection: $selectedTab) {
                    ForEach(OutputTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)

                Spacer()

                if viewModel.result != nil {
                    Button("Reveal") {
                        viewModel.revealSavedFile()
                    }
                    .controlSize(.small)

                    Menu("Export") {
                        Button("Export Markdown (.md)…") {
                            viewModel.exportSingleFile(format: .markdown)
                        }
                        Button("Export JSON (.json)…") {
                            viewModel.exportSingleFile(format: .json)
                        }
                        Divider()
                        Button("Export Both to Folder (.md + .json)…") {
                            viewModel.exportPairToFolder()
                        }
                    }
                    .controlSize(.small)
                }
            }

            if let saveStatus = viewModel.saveStatusMessage {
                Label(saveStatus, systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            if let errorMessage = viewModel.errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .font(.callout)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            }

            if let result = viewModel.result {
                switch selectedTab {
                case .finalResponse:
                    textOutputView(result.extraction.finalResponse)
                case .rawToolOutput:
                    if result.extraction.rawToolOutputs.isEmpty {
                        ContentUnavailableView(
                            "No OCRTool Output",
                            systemImage: "wrench.and.screwdriver",
                            description: Text("The model did not invoke OCRTool for this prompt.")
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        textOutputView(result.extraction.rawToolOutputs.joined(separator: "\n\n---\n\n"))
                    }
                case .toolAndUsage:
                    toolAndUsageView(result)
                }
            } else if viewModel.isRunning {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Running on-device LanguageModelSession + OCRTool…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView(
                    "Ready to Run",
                    systemImage: "text.viewfinder",
                    description: Text("Select an image, optionally enter a Page / Ref or custom prompt, and click “Run OCRTool”.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(16)
    }

    private func textOutputView(_ text: String) -> some View {
        ScrollView {
            Text(text)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
        }
        .background(Color(nsColor: .textBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(.separator, lineWidth: 1)
        )
    }

    private func toolAndUsageView(_ result: OCRRunResult) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                GroupBox("Reference & Usage") {
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                        GridRow {
                            Text("Source Image").foregroundStyle(.secondary)
                            Text("\(result.extraction.imageName) (\(result.extraction.imageDimensions ?? "unknown"))")
                        }
                        GridRow {
                            Text("Pre-processing").foregroundStyle(.secondary)
                            Text(formattedPreprocessing(for: result.extraction))
                        }
                        if let processedDims = result.extraction.processedImageDimensions,
                           processedDims != result.extraction.imageDimensions {
                            GridRow {
                                Text("Processed Size").foregroundStyle(.secondary)
                                Text(processedDims)
                            }
                        }
                        GridRow {
                            Text("Page / Ref").foregroundStyle(.secondary)
                            Text(result.extraction.pageReference ?? "n/a")
                        }
                        GridRow {
                            Text("Elapsed").foregroundStyle(.secondary)
                            Text(result.elapsedDescription)
                        }
                        GridRow {
                            Text("Input Tokens").foregroundStyle(.secondary)
                            Text("\(result.extraction.usage.inputTokens) (cached: \(result.extraction.usage.cachedInputTokens))")
                        }
                        GridRow {
                            Text("Output Tokens").foregroundStyle(.secondary)
                            Text("\(result.extraction.usage.outputTokens) (reasoning: \(result.extraction.usage.reasoningTokens))")
                        }
                        GridRow {
                            Text("Total Tokens").foregroundStyle(.secondary)
                            Text("\(result.extraction.usage.totalTokens) / \(result.extraction.contextSize)")
                        }
                        if let mdURL = result.savedMarkdownURL {
                            GridRow {
                                Text("Saved File").foregroundStyle(.secondary)
                                Text(mdURL.path)
                                    .font(.caption)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
                }

                GroupBox("Tool Calls (\(result.extraction.toolCalls.count))") {
                    if result.extraction.toolCalls.isEmpty {
                        Text("No tool calls recorded.")
                            .foregroundStyle(.secondary)
                            .padding(6)
                    } else {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(result.extraction.toolCalls) { call in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("\(call.toolName)  (\(call.id))")
                                        .font(.caption.weight(.semibold))
                                    Text(call.argumentsJSON)
                                        .font(.system(.caption, design: .monospaced))
                                        .textSelection(.enabled)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(8)
                                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
                            }
                        }
                        .padding(6)
                    }
                }
            }
        }
    }

    private func formattedPreprocessing(for extraction: SavedOCRExtraction) -> String {
        guard let rawMode = extraction.preprocessingMode else {
            return ImagePreprocessingMode.none.displayName
        }
        let resolved = ImagePreprocessingMode.fromStored(rawMode)
        let label = resolved?.displayName ?? rawMode
        if resolved?.usesInkSuppression == true, let strength = extraction.stampSuppressionStrength {
            return "\(label) (\(Int((strength * 100).rounded()))%)"
        }
        return label
    }
}

#Preview {
    ContentView()
}
