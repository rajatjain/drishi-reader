# Drishi Reader

Drishi Reader is a local-first PDF and EPUB reader for macOS 14 and later.
Read the relevant README section and the nearest implementation and tests
before changing behavior.

## Design patterns

- Put document and workspace actions in the existing tab bar. Use
  `WorkspaceTabActions` for actions such as exporting the active PDF page
  or switching appearance. Use `ReadingPane` for page navigation and zoom.
  Use `MarkupPalette` for actions on selected text or an annotation.
- Route a document action through the window that owns the control.
  A camera click should export the current page of that window’s PDF,
  including when several documents are open.
- Follow the existing AppKit and SwiftUI boundaries. AppKit owns window
  grouping, responder behavior, and PDFKit interaction. SwiftUI composes
  the tab actions and settings. Extend the component that already owns
  the behavior before introducing another controller or view model.
- Give each preference one source of truth. A toolbar shortcut and its
  Settings control should use the same stored preference and apply path.
- Keep document content, reader presentation, and exported output distinct.
  Render a full-page PNG from the PDF page and its display box. Preserve
  page rotation and original colors across zoom levels and reading themes.
  Route edits that change the PDF through the existing Rust revision writer.
- Reuse the shared toolbar surfaces, typography, and appearance handling.
  Give icon-only actions a tooltip and an accessibility label describing
  the action. Keep newer macOS materials behind availability checks.
- In AppKit notification handlers, check the state change that matters.
  For example, rebuilding a material can shift a clip origin by one backing
  pixel. A palette anchored to text should survive that alignment shift and
  dismiss when the reader actually scrolls away.

## Test patterns

- Put regression coverage beside the closest existing behavior. Start with
  `ReadingPaneTests` for reader controls, `LiveMarkupTests` for annotation
  interactions, and `IncrementalTests` or `PreservationTests` for PDF writes.
- Use Swift Testing. Use `@MainActor` for AppKit and PDFKit UI interactions,
  `#require` for prerequisites, and `#expect` for observable outcomes.
- Give each test its own temporary documents and store. Use an isolated
  `UserDefaults` suite for preference tests. Close windows and clean up
  temporary files and preferences with `defer`.
- Exercise the production path that could break. For a palette bug, select
  text in a real reader, click the color control, and verify the swatches
  remain usable. Calling the color-setting method alone misses dismissal,
  hit-testing, and responder bugs.
- For exports, inspect the saved artifact. A useful PNG fixture has two
  distinguishable pages, an offset crop box, and a mark near an edge.
  Export page two while zoomed in and check its dimensions, orientation,
  and edge content. This catches both wrong-page and viewport-only exports.
- For asynchronous UI work, finish reader setup before interacting and
  wait for a specific observable condition with a deadline. For rendering
  checks, compare decoded dimensions and pixels when file metadata or
  compression can vary.
- Reproduce a reported regression before fixing it. Keep the assertion
  that exposed it. Add cases for the inputs that exercise the failure,
  such as rotation for export or a material change for the palette.

## Verification

- Run the affected tests while iterating. Use `Scripts/test.sh` for the
  regression suite. It builds the Rust core and configures Swift Testing
  for the installed toolchain.
- For PDF writer changes, use `Scripts/verify-pdf.py` when independent
  validation with other PDF readers and tools is relevant.
- Report which checks passed, failed, or stalled. Distinguish a passing
  focused test from a passing full suite.
- `Scripts/build-app.sh` signs and installs the release in `~/Applications`.
  Use it when an installed build is requested.
