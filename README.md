# Drishi Reader for macOS

Drishi Reader (formerly SimplePDF) is a local-first reader from Forty Seven Apps for macOS 14 and later. AppKit and SwiftUI provide the interface, Apple PDFKit displays and selects text, and the shared Rust library in `Core` writes all document revisions using lopdf. The library has no Apple framework dependencies.

## Run

Building the Mac app requires access to the private [drishi-ai](https://github.com/rajatjain/drishi-ai) repository. Check it out as `drishi-ai` beside this repository. Build with a current macOS SDK, Swift 6, and stable Rust/Cargo. The official Rust toolchain distributed through rustup supports the app’s macOS 14 deployment target.

```sh
Scripts/build-app.sh
open "$HOME/Applications/Drishi Reader.app"
```

Quit older builds before opening Drishi Reader. On first launch it moves the SimplePDF library into the Drishi Reader folder and transfers settings to the new preferences domain. Libraries with cached Drive files keep a compatibility link for saved file paths. Reader also moves existing page renders to `~/Library/Caches/Drishi Reader/Renders-v1` when that cache does not already exist.

The script installs the app in `~/Applications`. To retain a consistent signing identity across installs, put your code-signing certificate name or fingerprint on one line in `.signing-identity` at the repository root. Git ignores this machine-local file. With no file, builds use ad-hoc signing. If a configured certificate is unavailable, signing fails before the installer replaces the app.

Run the regression suite with `Scripts/test.sh`. Its loopback network tests use Python 3, Node.js, and curl. For independent reader checks, run `python3 Scripts/verify-pdf.py` with PyMuPDF, qpdf, and Poppler installed.

## Local EPUB reading

Open a local EPUB from Finder, Open File (⌘O), or Home. EPUB and PDF documents share the same windows and tabs. The EPUB sidebar has **Contents** for chapter navigation and **Appearance** for font, text size, alignment (publisher default, left, center, right, or justified), and scrolling or paginated layout. With focus in the book, ↑, ←, and Page Up go back one screen. ↓, →, and Page Down go forward. Scroll mode keeps one line of overlap. Paginate mode gives each page a visible edge and uses a short curl for next and previous. It keeps the page controls visible and respects macOS Reduce Motion. **Aa** opens Appearance and **⌘F** searches the book. Fixed-layout books retain their publisher typography. With reading-position memory enabled, reopening the same edition restores the passage on this Mac. The reader bundles Drishi Feed’s epub.js and JSZip rendering stack and works offline. DRM-protected books are unsupported.

## Reading and editing

- Launching Drishi Reader restores the previous windows, selected tabs, and saved reading positions. Files that have moved or become unavailable are skipped.
- Restored tabs load their PDF when selected. A matching saved page preview can appear while the live reader opens. The Pages sidebar renders visible thumbnails on demand. Missing, damaged, and older-format thumbnails rebuild automatically from the saved PDF. Drishi Reader keeps up to 128 MiB of renders in its local cache and skips disk caching for encrypted documents and unsaved edits.
- **⌘T** opens Home in a new tab. **⌘N** opens Home in a separate window. Clicking a cover or list row opens the document in the current Home tab. Home groups PDFs and EPUBs in both views. Home shows authors from PDF or EPUB metadata beneath the library title, plus PDF page count and last-opened date. Use the **•••** menu on a cover or list row and choose **Edit Library Details…** to change its title or authors on this Mac. Click the author field to browse names, type to narrow the list, and press Return to select. Each author has a separate chip. Right-click a chip to edit or reorder it. Clearing the author list restores the file metadata. Library search matches titles, filenames, and authors. **••• → Remove from Library** hides the document from all shelves and closes its tabs. Opening the original file again restores its library details and reading position. **Open File… (⌘O)** also uses the current Home tab. From a reader, **⌘O** opens another document alongside it. Opening a PDF that is already open focuses its existing tab. The **Home** (house) button or **⌘L** opens Home alongside the current PDF or EPUB.
- Hover near the bottom center of the reading pane for navigation and zoom. The chevrons and Left/Right keys turn pages. In Fit Page, Page Up and Page Down fit the whole destination page. Up/Down scroll in continuous view and turn pages in single-page view. The View menu also offers reading history. Press **⌘G**, type a page number, and press Return to jump. **View → Fit Page (⌘1)** keeps the whole page fitted as the window resizes and shows its current zoom in the toolbar. **View → Actual Size (⌘2)** selects a fixed 100% zoom. Check **View → Always Show Reading Controls** to keep the controls visible in PDF and EPUB Scroll mode. Uncheck it to restore the five-second auto-hide in those views. The same preference is available in **Settings → View**. **⌘F** searches the document.
- Click the camera to copy the full PDF page as an image. Open the arrow beside it for **Save Page as PNG…**. Click the dashed rectangle in the toolbar to **Select Area**. Drag a rectangle on one page, adjust its corners, then choose **Copy Image** or **Save as PNG…**. Click × or the dashed rectangle again to cancel. Screenshots use the original page colours at any zoom and are processed locally.
- Select text and click **Highlight**, **Underline**, or **Strikethrough** to apply a mark. The dot beside each tool shows its remembered color. Click the dot to change that tool’s color while keeping the text selected. Choose a preset or click the rainbow dot to open the custom picker. Drag around the ring to choose a hue and inside the square to adjust saturation and brightness, or enter a six-digit hex color. Click **Apply** to use it. Clicking an existing mark opens the same labeled tools with its current type selected, plus comment and delete actions. Recoloring a mark also sets the default for that tool across documents and relaunches.
- Use **Add Text** or **Add Image**, drag the new object to move it, and drag its lower-right handle to resize it. Double-click added text to edit it.
- Drop a page, PDF, or image between thumbnails. Within the same PDF a page moves. Across windows a page is copied. Photos fit the adjacent page’s dimensions. Use a thumbnail’s context menu to delete a page.
- The **Pages** sidebar allows free scrolling. On a page turn, it recenters the selected thumbnail when its midpoint leaves the middle half of the visible list.
- In **Bookmarks**, the footer shows the current reading page. Selection follows nested destinations, highlighting a visible ancestor inside a collapsed branch. Search by title to reveal matches and their parent bookmarks. Clear the search to restore the expanded branches. Destination page numbers appear beside titles. Use **Add Bookmark…** to create an entry or the context menu to rename, reorder, nest, retarget, or delete it.
- **⌘S** writes edits to the PDF. A small cobalt dot marks unsaved edits in the title and tab. **⌘Z** undoes an edit and **⇧⌘Z** redoes it before saving. Deleting a highlight created since the last save clears the dot when it cancels the last outstanding edit. Closing prompts to save, discard, or keep editing.
- Settings offers system, light, and dark color modes, four Drishi Feed palettes, and native toolbar appearances. Liquid Glass requires macOS 26 or later. The selection tools, annotation editor, and bottom reading controls share the window appearance. Regular uses a solid surface. Liquid Glass uses native glass. macOS controls system sheets and accessibility effects. Dark page rendering is display-only and affects embedded images.

## Ask AI about a PDF or EPUB

Click **Ask AI** (sparkles) in the document toolbar. Choose an installed Codex connection on first use or in **Settings → AI**. Both connections use ChatGPT sign-in. Run `codex login` in Terminal if needed. Use **Details → Locate** for a trusted executable outside the usual paths. Claude Code detection is informational only. There is no automatic fallback to another connection or an API key.

Select PDF text and click **Ask AI** beside the annotation tools to attach the passage and its page number. Press Return to send or Shift-Return for a new line. Three backticks open a code block where Return inserts a line break. Type three more backticks to exit or press ⌘Return to send from inside the block. Surround inline code with single backticks.

Choose **Brief** or **Detailed** beside Send or in AI Settings. The app remembers the choice for questions and summaries. Extract Text always requests the full transcription.

A new chat automatically uses the current PDF page or the visible part of an EPUB. Selecting PDF text, a rectangle or EPUB text limits the context to that selection. Click the compact title above the question to preview the source. The page follows navigation until the first question or quick action. Follow-ups keep that snapshot. Attaching another source starts a fresh chat. Opening the panel alone sends no article or page to the AI provider.

Drag the left edge of Ask AI to resize it. The app remembers your preferred width. Double-click the divider to restore automatic sizing. While Ask AI is open, **Fit Page** shows one page at a time. Closing Ask AI or leaving Fit Page restores your chosen scrolling layout.

- Attach the current page, a range of up to 100 pages, a selected rectangle or a clipboard image. Click an attachment to preview it or × to remove it. Page attachments use embedded text where available and PNGs for textless pages. Select an area for diagrams or poor text layers. The combined request limit is 20 images, 32 MiB of image data and 500,000 bytes of text including history and formatting. Models may impose smaller limits.
- **Summarise** and **Extract Text** in the camera selection palette send that rectangle immediately after setup. **Ask AI** just attaches it. From the sidebar, quick actions or a question (Return) use all pinned attachments. Click a response's source to return to the first page of that source.
- The connection menu changes the current chat. A switch can include full history, edited local excerpts, or attachments only. Earlier turns remain visible locally. The selected sharing boundary also applies to follow-ups. Start a new chat for unrelated questions. Removing attachments does not remove text already quoted in chat.
- Drishi stores chats and pinned snapshots locally in **AI Chats** in the app support directory, keyed by file path. These files are unencrypted and separate from the PDF and Drive sync. Use the history menu to reopen or delete a chat. Encrypted PDFs use temporary chats. Closing the panel does not cancel an active request. Use **Stop** to cancel.

Codex sends questions, selected context and included history to OpenAI. Subscription usage applies. The app starts a fresh ephemeral Codex session for each turn with read-only restrictions. It does not give Codex the original PDF path. App Server is experimental. The shared Swift package and integration notes are in [drishi-ai](https://github.com/rajatjain/drishi-ai).

## Connect Google Drive

Local PDFs work without setup. To enable Google sign-in for your own build, enable the Drive API in your Google Cloud project, configure its OAuth consent screen, and download a **Desktop app** OAuth client JSON. Bundle this configuration at build time. Readers then select Sign in with Google and continue in their browser. Builds without a bundled client support local reading and display Drive as unavailable.

```sh
GOOGLE_DESKTOP_CONFIG=/path/to/desktop-client.json Scripts/build-app.sh
```

The app opens Google’s sign-in page using a loopback callback and PKCE. It stores the refresh token in macOS Keychain. The Drive file browser requests Drive access to list and edit existing PDFs, plus the app-data scope for private reading positions. A publicly distributed OAuth client may require Google verification. Sign-out disconnects sync and keeps the local cache. Previously opened Drive PDFs remain accessible through Home.

## Offline and sync behavior

Preferences use `app.drishi.reader`. The existing Drive Keychain service and PDF annotation identifiers are preserved. The local library lives under `~/Library/Application Support/Drishi Reader`. Drive documents have a working PDF, a baseline, and sync metadata in separate directories keyed by account and Drive file ID. A saved working file that differs from its baseline is a durable pending upload. The app checks open Drive documents periodically and retries pending work on launch and while running.

Before uploading to a real PDF, the app tests a deliberately stale write on a temporary file in its private app-data folder. The server must reject the upload with HTTP 412. Uploads of actual documents use the ETag returned by the Drive v2 files resource. If the server ignores the condition, the app preserves the local edit and reports the issue. Use **Google Drive → Refresh** or **File → Sync Now** to retry.

Concurrent edits are reconciled against the saved baseline. The merge matches page content and geometry, identifies app-created annotations by a persistent PDF dictionary key, and checks bookmark destinations. It can combine independent edits, including markup on a page shifted by a page insertion. Ambiguous matches, incompatible structure changes, or overlapping edits bring up two previews and a choice of versions. A PDF with unsaved in-window edits is refreshed after save or discard.

## Incremental PDF saves

**Save** appends PDF objects, cross-reference information, and a trailer that points to the previous revision. On APFS the app clones the existing file, checks the exact base bytes, writes and flushes the new suffix, then atomically replaces the working file. Other filesystems can require a local copy. The editor still parses the working document in memory. Encrypted documents can be opened with PDFKit and currently support reading only. Incremental revisions retain earlier file contents, including deleted pages.

Highlights, underlines, and strikeouts are standard markup annotations with selection coordinates, colors, identifiers, and appearance streams. Bookmarks use the PDF outline tree. Text/image annotations, thumbnail insertions, and conflict merges use the same writer. The core exposes a C interface in `Sources/CDrishiReader/include/core.h` so another native app can call it.

When a page is deleted, bookmarks, internal links and named destinations move to the next surviving page (the previous page when deleting the last one). Moving a page keeps its original destinations. Copied internal links retain targets included in the copy; a link to an unselected source page becomes inactive in the copy. Imported AcroForm fields retain their hierarchy and values, with numbered names for collisions. Unsupported XFA, signature, calculation and incompatible resource cases fail the import before it changes the working PDF.

Library updates that encounter a SQLite lock stay available to the reader, are journaled locally and retried in the background and on restart. A reader without local navigation resumes at a newer remote position on a later sync.

## Low-bandwidth Google Drive saves

The default Drive client publishes the complete PDF after each explicit save. To send only the revision from the device, configure the included Google Apps Script. The script reads the current PDF inside Google, verifies its length and checksum, appends the revision, and writes the complete file to Drive with an ETag precondition. The file stays readable by other apps after every successful save. The script keeps no separate document database.

1. Create a standalone Apps Script project in the same standard Google Cloud project as the desktop OAuth client. Enable the Apps Script API there.
2. Use `Cloud/DriveRevision/Code.gs` and its `appsscript.json` manifest. Deploy as an **API executable**. The supplied manifest limits execution to the deploying user.
3. Add the deployment ID as `drishi_reader_delta_deployment` (older configurations can still use `simplepdf_delta_deployment`) inside the existing `installed` object of the desktop OAuth client JSON. Sign in with that configuration so Google grants the script’s external-request scope. Existing direct-sync credentials continue to work.
4. In **Settings → Google Drive**, the session counter reports HTTP request bodies and headers, including metadata, sync token refreshes, and the conditional-write check. Local-only editing sends zero document bytes.

The client sends an exact-prefix append of up to 1 MiB to the script. Above a 32 MiB base it sends the suffix and a SHA-256 digest per 4 MiB range. The script reads and verifies those ranges inside Google and uses a resumable upload. It first tests a concurrent overwrite during finalization on its own disposable file. A server that fails that check never receives a resumable write to the user's PDF. Update the API executable to the version that includes `appendLargeRevision` and the app-data scope.

Large direct uploads and full-file fallbacks from delta mode stay queued on the Mac. The Drive library and Google Drive settings show the filename, size, and a one-revision upload button. **Sync Now** retries delta sync. Only the full-upload button authorizes a full transfer for that file and remote version. Reading-position sync is independent of a queued full upload. Script deployment and OAuth authorization are per Google project. See [Google’s executable deployment requirements](https://developers.google.com/apps-script/api/how-tos/execute) and [scripts.run](https://developers.google.com/apps-script/api/reference/rest/v1/scripts/run).

## Reproducing the transfer measurement

`Scripts/test.sh` runs the production Swift sync client over HTTP to a loopback server. For delta uploads, it executes the shipped Apps Script code with local implementations of Google's runtime APIs. The server records the bytes received and checks the complete PDF after each save. The first save includes a token refresh and the stale-write probe. The second reuses the token. The test prints HTTP body and header bytes separately and checks that an intervening server edit wins a stale write.

## Portable reading state

Each device owns a versioned JSON record per Drive file in Google's private app-data folder. The record contains `version`, `document` (Drive file ID), `device` (installation ID), and `position`. Position stores a zero-based page index, a page fingerprint, x and y fractions in unrotated PDF crop-box coordinates, and `readAt` in Unix seconds. The largest reading timestamp wins independently of upload time, subject to device clock accuracy. Both client platforms must use OAuth clients from the same Google Cloud project for shared app data. Local-only documents have no Drive record.

The Cobalt Spread icon has separate sky-blue and book layers in `Artwork/DrishiReader.icon`. The build renders a Mac-grid ICNS and compiles the layered asset when Xcode’s icon tools are available. The portable PNG and shared light/dark palettes live in `Sources/DrishiReader/Resources`.

Cobalt Spread is the Finder and default Dock icon. The empty Home screen shows the same artwork. In Settings → Appearance, **Match Dock icon to app palette** tints the running Dock icon for Ink & Paper, Eucalyptus, or Apricot. Blue and System use the Original Sky artwork in both Regular and Liquid Glass.

A replacement build published at the running app’s path makes an **Update ready** arrow appear in the document and library toolbars. Restart reopens the PDF windows and tabs after the usual unsaved-edit prompts. This detects locally installed builds.
