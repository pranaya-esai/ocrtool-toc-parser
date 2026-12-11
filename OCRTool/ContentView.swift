import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @State private var viewModel = OCRDiagnosticsViewModel()
    @State private var chatViewModel = AFMChatViewModel()
    @State private var workspaceMode: WorkspaceMode = .ocrDiagnostics
    @State private var isShowingInputImporter = false
    @State private var isShowingFolderImporter = false
    @State private var isShowingResumeImporter = false
    @State private var isSystemPromptExpanded = false
    @State private var selectedTab: OutputTab = .finalResponse

    private enum WorkspaceMode: String, CaseIterable, Identifiable {
        case ocrDiagnostics = "OCR Diagnostics"
        case afmChat = "AFM Chat"

        var id: Self { self }
    }

    private enum OutputTab: String, CaseIterable, Identifiable {
        case finalResponse = "LLM Response"
        case rawToolOutput = "Raw OCRTool Output"
        case toolAndUsage = "Tool Calls & Usage"
        case combinedDocument = "Combined Document"

        var id: Self { self }
    }

    private var visibleTabs: [OutputTab] {
        if viewModel.isMultipageMode {
            return OutputTab.allCases
        }
        return [.finalResponse, .rawToolOutput, .toolAndUsage]
    }

    var body: some View {
        VStack(spacing: 0) {
            diagnosticsHeader
            Divider()
            Group {
                switch workspaceMode {
                case .ocrDiagnostics:
                    HSplitView {
                        leftPane
                            .frame(minWidth: 380, idealWidth: 440, maxHeight: .infinity)
                            .clipped()
                        rightPane
                            .frame(minWidth: 480, idealWidth: 580, maxHeight: .infinity)
                            .clipped()
                    }
                case .afmChat:
                    AFMChatView(
                        chatViewModel: chatViewModel,
                        diagnostics: viewModel.diagnostics,
                        isOCRRunning: viewModel.isRunning
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 960, minHeight: 680)
        .onAppear {
            viewModel.refreshDiagnostics()
        }
        .onChange(of: viewModel.isMultipageMode) { _, isMultipage in
            if !isMultipage && selectedTab == .combinedDocument {
                selectedTab = .finalResponse
            }
        }
        .fileImporter(
            isPresented: $isShowingInputImporter,
            allowedContentTypes: [.image, .pdf, .folder],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                if !urls.isEmpty {
                    viewModel.selectInputs(urls: urls)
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
        .fileImporter(
            isPresented: $isShowingResumeImporter,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first {
                    viewModel.openAndResumeBundle(at: url)
                }
            case .failure(let error):
                viewModel.errorMessage = error.localizedDescription
            }
        }
        .sheet(isPresented: $viewModel.isPromptingPDFPassword) {
            pdfPasswordSheet
        }
    }

    private var pdfPasswordSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Unlock Protected PDF")
                .font(.headline)
            Text("'\(viewModel.pendingLockedPDFName)' is password-protected. Enter the password to open it for OCR extraction.")
                .font(.callout)
                .foregroundStyle(.secondary)
            SecureField("PDF Password", text: $viewModel.pdfPasswordInput)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    viewModel.submitPDFPassword()
                }
            HStack {
                Spacer()
                Button("Cancel") {
                    viewModel.cancelPDFPasswordPrompt()
                }
                Button("Unlock") {
                    viewModel.submitPDFPassword()
                }
                .buttonStyle(.borderedProminent)
                .disabled(viewModel.pdfPasswordInput.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 380)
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

            Picker("Workspace", selection: $workspaceMode) {
                ForEach(WorkspaceMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 240)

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
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Button("Select Input…") {
                    isShowingInputImporter = true
                }
                .disabled(viewModel.isRunning)

                Button("Resume…") {
                    isShowingResumeImporter = true
                }
                .disabled(viewModel.isRunning)
                .help("Open an existing extraction bundle folder to inspect or resume")

                Spacer()

                HStack(spacing: 8) {
                    if viewModel.canResumeActiveBundle {
                        Button {
                            viewModel.resumeActiveBundle(retryFailed: false)
                        } label: {
                            Label("Resume (\(viewModel.pendingPagesCount))", systemImage: "play.fill")
                        }
                        .buttonStyle(.borderedProminent)
                    } else {
                        Button {
                            viewModel.startOCR()
                        } label: {
                            if viewModel.isRunning {
                                ProgressView()
                                    .controlSize(.small)
                                    .padding(.trailing, 4)
                            }
                            Text(runButtonLabel)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!viewModel.hasInputLoaded || viewModel.isRunning)
                    }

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

            if let source = viewModel.documentSource {
                HStack(spacing: 8) {
                    Text(source.displayName)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if source.isMultipage {
                        Text("\(source.pages.count)/\(source.totalSourcePages) pages")
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.quaternary, in: Capsule())
                    }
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

            if viewModel.isMultipageMode {
                multipageControls
            }

            preprocessingControls

            previewAndQueueSection

            if !viewModel.isMultipageMode {
                HStack(spacing: 8) {
                    Text("Page / Ref")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    TextField("Optional (e.g. 7 or Appendix-A)", text: $viewModel.pageReference)
                        .textFieldStyle(.roundedBorder)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Custom Prompt (Optional)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                TextField("Leave blank to use default OCR extraction", text: $viewModel.optionalCustomPrompt, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...2)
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
                .frame(height: 95)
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

    private var runButtonLabel: String {
        if viewModel.isRunning {
            return "Extracting…"
        }
        if viewModel.isMultipageMode {
            return "Run \(viewModel.pageStates.count) Pages"
        }
        return "Run OCRTool"
    }

    private var multipageControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Pages")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                TextField("All (or e.g. 1-5, 47-50)", text: $viewModel.pageRangeInput)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .disabled(viewModel.isRunning)
                    .onSubmit {
                        viewModel.applyPageRangeFilter()
                    }
                Button("Apply") {
                    viewModel.applyPageRangeFilter()
                }
                .controlSize(.small)
                .disabled(viewModel.isRunning)

                Picker("Scale", selection: $viewModel.pdfRenderScale) {
                    Text("1.0×").tag(1.0)
                    Text("1.5×").tag(1.5)
                    Text("2.0×").tag(2.0)
                    Text("2.5×").tag(2.5)
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 74)
                .disabled(viewModel.isRunning)
                .help("PDF rasterization scale (2.0× = 144 DPI)")
            }

            HStack(spacing: 12) {
                Toggle("Continuity", isOn: $viewModel.enableContinuityBridge)
                    .help("Carry active heading, split clause, and table schema across consecutive pages")
                Toggle("Auto-Tile", isOn: $viewModel.enableAutoTiling)
                    .help("Slice oversized pages automatically if context window is exceeded")
                Toggle("Loop Guard", isOn: $viewModel.guardRepetitionLoops)
                    .help("Detect and retry degenerative repetition loops")
                Spacer()
                Toggle("Follow", isOn: $viewModel.followRunningPage)
                    .help("Auto-select the currently extracting page")
            }
            .font(.caption2)
            .toggleStyle(.checkbox)
            .controlSize(.small)
        }
        .padding(8)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
    }

    private var previewAndQueueSection: some View {
        Group {
            if viewModel.isMultipageMode {
                HStack(spacing: 8) {
                    pageQueueList
                        .frame(width: 168)
                    imagePreviewBox
                }
                .frame(maxWidth: .infinity, minHeight: 170, maxHeight: .infinity)
            } else {
                imagePreviewBox
                    .frame(maxWidth: .infinity, minHeight: 150, maxHeight: .infinity)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            guard !providers.isEmpty else { return false }
            Task {
                var droppedURLs: [URL] = []
                for provider in providers {
                    if let url = await loadDroppedURL(from: provider) {
                        droppedURLs.append(url)
                    }
                }
                guard !droppedURLs.isEmpty else { return }
                await MainActor.run {
                    viewModel.selectInputs(urls: droppedURLs)
                }
            }
            return true
        }
    }

    private func loadDroppedURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                continuation.resume(returning: url)
            }
        }
    }

    private var pageQueueList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 3) {
                ForEach(viewModel.pageStates) { state in
                    let isSelected = viewModel.selectedQueuePageNumber == state.pageNumber
                    Button {
                        viewModel.inspectQueuePage(state.pageNumber)
                    } label: {
                        HStack(spacing: 6) {
                            pageStatusIcon(state.status)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("Page \(state.pageNumber)")
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                                if let tokens = state.totalTokens, let elapsed = state.elapsedSeconds {
                                    Text("\(tokens)t • \(String(format: "%.1fs", elapsed))")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .monospacedDigit()
                                } else if let err = state.errorMessage, state.status == .failed {
                                    Text(err)
                                        .font(.caption2)
                                        .foregroundStyle(.red)
                                        .lineLimit(1)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(isSelected ? Color.accentColor.opacity(0.18) : Color.clear)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(6)
        }
        .background(Color(nsColor: .textBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(.separator, lineWidth: 1)
        )
    }

    @ViewBuilder
    private func pageStatusIcon(_ status: PageRunStatus) -> some View {
        switch status {
        case .pending:
            Image(systemName: "circle")
                .font(.caption2)
                .foregroundStyle(.secondary)
        case .running:
            ProgressView()
                .controlSize(.mini)
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(.caption2)
                .foregroundStyle(.green)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption2)
                .foregroundStyle(.red)
        }
    }

    private var imagePreviewBox: some View {
        Group {
            if let image = viewModel.displayedImage {
                ScrollView([.horizontal, .vertical]) {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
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
                    "No Input Selected",
                    systemImage: "doc.badge.plus",
                    description: Text("Click “Select Input…” or drop a PDF, folder, or image(s) here.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
            }
        }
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
                Toggle("Auto-save output", isOn: $viewModel.autoSaveEnabled)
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
                    ForEach(visibleTabs) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)

                Spacer()

                if viewModel.result != nil || !viewModel.combinedMarkdownText.isEmpty || viewModel.activeBundleURL != nil {
                    Button("Reveal") {
                        viewModel.revealSavedFile()
                    }
                    .controlSize(.small)

                    Menu("Export") {
                        if viewModel.result != nil {
                            Button("Export Page Markdown (.md)…") {
                                viewModel.exportSingleFile(format: .markdown)
                            }
                            Button("Export Page JSON (.json)…") {
                                viewModel.exportSingleFile(format: .json)
                            }
                            Divider()
                            Button("Export Page Pair to Folder (.md + .json)…") {
                                viewModel.exportPairToFolder()
                            }
                        }
                        if !viewModel.combinedMarkdownText.isEmpty {
                            if viewModel.result != nil {
                                Divider()
                            }
                            Button("Export Combined Document (.md)…") {
                                viewModel.exportCombinedMarkdown()
                            }
                        }
                    }
                    .controlSize(.small)
                }
            }

            if viewModel.isMultipageMode && (viewModel.isRunning || viewModel.completedPagesCount > 0 || viewModel.failedPagesCount > 0) {
                multipageProgressBanner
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

            rightPaneContent
        }
        .padding(16)
    }

    private var multipageProgressBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                ProgressView(
                    value: Double(viewModel.completedPagesCount),
                    total: Double(max(1, viewModel.pageStates.count))
                )
                if !viewModel.isRunning && viewModel.failedPagesCount > 0 && viewModel.activeBundleURL != nil {
                    Button("Retry Failed (\(viewModel.failedPagesCount))") {
                        viewModel.resumeActiveBundle(retryFailed: true)
                    }
                    .controlSize(.small)
                }
            }

            HStack(spacing: 8) {
                Text("\(viewModel.completedPagesCount) / \(viewModel.pageStates.count) completed")
                if viewModel.failedPagesCount > 0 {
                    Text("• \(viewModel.failedPagesCount) failed")
                        .foregroundStyle(.red)
                }
                Text("• \(viewModel.cumulativeTokensUsed) tokens")
                if let eta = viewModel.estimatedRemainingDescription {
                    Text("• ~\(eta) left")
                }
                Spacer()
                if let detail = viewModel.activityDetailMessage {
                    Text(detail)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .monospacedDigit()
        }
        .padding(8)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private var rightPaneContent: some View {
        if selectedTab == .combinedDocument {
            if viewModel.combinedMarkdownText.isEmpty {
                ContentUnavailableView(
                    "No Combined Document Yet",
                    systemImage: "doc.richtext",
                    description: Text("As pages finish extracting, the stitched Markdown document appears here.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                textOutputView(viewModel.combinedMarkdownText)
            }
        } else if let result = viewModel.result {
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
            case .combinedDocument:
                EmptyView()
            }
        } else if viewModel.isRunning {
            VStack(spacing: 12) {
                ProgressView()
                Text(viewModel.activityDetailMessage ?? "Running on-device LanguageModelSession + OCRTool…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView(
                "Ready to Run",
                systemImage: "text.viewfinder",
                description: Text("Select an image, PDF, or folder, optionally adjust page range or prompt, and click Run.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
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
                            Text("Source").foregroundStyle(.secondary)
                            Text("\(result.extraction.imageName) (\(result.extraction.imageDimensions ?? "unknown"))")
                        }
                        if let pageNo = result.extraction.pageNumber, let total = result.extraction.totalPages {
                            GridRow {
                                Text("Document Page").foregroundStyle(.secondary)
                                Text("\(pageNo) of \(total)")
                            }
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
