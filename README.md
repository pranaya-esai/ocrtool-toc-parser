# ocrtool-toc-parser (AFM OCRTool Diagnostics)

A macOS SwiftUI diagnostics app and standalone Swift CLI tool for evaluating Apple Foundation Models (`SystemLanguageModel`) paired with `OCRTool` (`getText`) and `Vision` on document images. It extracts structured Markdown content, inspects raw `OCRTool` transcripts and token usage, and exports paired `.md` + `.json` artifacts.

---

## Features

- **Live Model Diagnostics**: Displays active `SystemLanguageModel.default` variant, context window size, availability status, and capability badges (`Vision`, `Tools`, `Guided`, `Reasoning`).
- **Image Input**: File picker (`⌘O` / **Select Image…**) or drag-and-drop image preview with pixel dimensions.
- **Prompt & Page Tracking**: Built-in concise system prompt (with live token count), optional `Page / Ref` tagging, and optional custom instruction appending.
- **Three-Tab Inspector**:
  - **LLM Response**: Final structured Markdown output from `LanguageModelSession`.
  - **Raw OCRTool Output**: Raw `getText` tool output captured from `response.transcriptEntries`.
  - **Tool Calls & Usage**: Timing, input/cached/output/reasoning/total token counts, and serialized tool call arguments.
- **Auto-Save & Export**: Automatically writes paired `.md` (with YAML frontmatter) and `.json` files to `App Documents/OCRExtractions` or a user-selected folder (persisted via security-scoped bookmarks), plus manual **Reveal** and **Export** actions.
- **CLI Runner**: Standalone `scripts/ocr_test.swift` script for headless testing and batch runs from Terminal.

---

## Requirements

- **macOS**: `27.0` or newer (`MACOSX_DEPLOYMENT_TARGET = 27.0`)
- **Xcode**: Xcode with **Swift 6.0**
- **Apple Foundation Models**: On-device `SystemLanguageModel.default` available with `.vision` capability enabled

---

## Project Structure

```text
afmOCRTool/
├── OCRTool.xcodeproj/              # Xcode project & shared OCRTool scheme
├── OCRTool/
│   ├── OCRToolApp.swift            # SwiftUI app entry point
│   ├── ContentView.swift           # Split-view UI, diagnostics header, tabs, export menus
│   ├── OCRDiagnosticsRunner.swift  # ModelDiagnostics & OCRDiagnosticsViewModel
│   ├── OCRExtractionStore.swift    # Prompt defaults, Codable models, Markdown/JSON persistence
│   ├── OCRTool.entitlements        # App Sandbox + user-selected read/write file access
│   └── Assets.xcassets/            # App icon and accent color
├── OCRToolTests/
│   └── OCRToolTests.swift          # Swift Testing suite (supported Vision OCR languages)
└── scripts/
    └── ocr_test.swift              # Standalone Swift CLI OCR diagnostics runner
```

> **Note:** Local `documents/` and `outputs/` directories are ignored by `.gitignore`.

---

## Getting Started (macOS App)

1. **Clone the repository and open the project:**
   ```bash
   git clone https://github.com/pranaya-esai/ocrtool-toc-parser.git
   cd ocrtool-toc-parser
   open OCRTool.xcodeproj
   ```
2. **Build and run:**
   - Select the `OCRTool` scheme in Xcode and press `⌘R`.
3. **Run an extraction:**
   - Confirm the top bar shows `Available` and **Vision** is active (green).
   - Click **Select Image…** or drop an image file onto the preview pane.
   - Optionally enter a **Page / Ref** (e.g., `7` or `Appendix-A`) and a **Custom Prompt**.
   - Click **Run OCRTool**.
4. **Inspect & save:**
   - Switch between **LLM Response**, **Raw OCRTool Output**, and **Tool Calls & Usage**.
   - By default, **Auto-save output (.md + .json)** saves to `App Documents/OCRExtractions` inside the sandbox container. Click **Folder…** to choose a custom output directory, or **Reveal** / **Export** to inspect or save files manually.

---

## CLI Usage (`scripts/ocr_test.swift`)

Run the standalone Swift script directly from Terminal:

```bash
swift scripts/ocr_test.swift [image_path] [--page <ref>] [--prompt <optional_text>] [--out-dir <dir>] [--no-save]
```

### Options

| Flag | Description | Default |
| :--- | :--- | :--- |
| `[image_path]` | Path to the input image (relative to CWD or absolute) | `documents/testImage1.png` |
| `--page`, `-p` | Page or reference label appended to the output filename (`_p<ref>`) | *(none)* |
| `--prompt` | Additional instruction appended to the default extraction trigger | *(none)* |
| `--out-dir`, `-o` | Output directory for `.md` and `.json` files | `outputs` |
| `--no-save` | Print diagnostics and extraction to stdout without writing files | `false` |
| `--help`, `-h` | Print CLI usage and exit | — |

### Examples

```bash
# Run against the default image and save to outputs/
swift scripts/ocr_test.swift

# Run on a specific image with a page reference and custom instruction
swift scripts/ocr_test.swift documents/page7.png --page 7 --prompt "Focus on the table of contents."

# Print results without saving files
swift scripts/ocr_test.swift documents/page7.png --no-save
```

---

## Output Format

Each saved run produces two files named `<yyyyMMdd_HHmmss>_<image_stem>[_p<page>].md` and `.json`:

- **Markdown (`.md`)**: Includes YAML frontmatter (`id`, `created_at`, `page_reference`, `image_name`, `image_path`, `image_dimensions`, `model_variant`, `context_size`, `elapsed_seconds`, `tokens_input`, `tokens_output`, `tokens_total`, `custom_prompt`), the **Extracted Content** section, and the **Raw OCRTool Output (`getText`)** block.
- **JSON (`.json`)**: Pretty-printed, sorted-key ISO-8601 serialization of `SavedOCRExtraction` containing full token usage, tool call records, raw tool outputs, and the final response.

---

## Running Tests

Run the test suite in Xcode with `⌘U`, or from Terminal:

```bash
xcodebuild test -project OCRTool.xcodeproj -scheme OCRTool
```
