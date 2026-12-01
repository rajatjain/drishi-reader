import PDFKit
import SwiftUI

extension Entry {
  var lastUsed: Date {
    max(opened, Date(timeIntervalSince1970: epubPosition?.readAt ?? position?.readAt ?? 0))
  }
}

struct RecentDocumentsView: View {
  let first: FileRow
  let others: ArraySlice<FileRow>
  let searching: Bool
  let openingPath: String?

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 0) {
        if searching {
          compactRow(first)
        } else {
          ResumeDocumentView(row: first, opening: openingPath == first.id).id(first.id).padding(.vertical, 12)
        }
        if !others.isEmpty {
          Divider().padding(.vertical, 8)
          ForEach(others) { row in compactRow(row) }
        }
      }
      .padding(24)
      .frame(maxWidth: .infinity, alignment: .leading)
    }.background(Color(nsColor: .textBackgroundColor)).disabled(openingPath != nil)
  }

  private func compactRow(_ row: FileRow) -> some View {
    Button(action: row.action) {
      HStack(spacing: 10) {
        Image(systemName: "doc.richtext").font(.title2).foregroundStyle(.secondary)
        VStack(alignment: .leading, spacing: 3) {
          Text(row.name).lineLimit(1).truncationMode(.middle)
          Text(metadata(row)).font(Font(InterfaceFont.secondary)).foregroundStyle(.secondary)
        }
        Spacer()
        Text(row.detail).font(Font(InterfaceFont.secondary)).foregroundStyle(.secondary)
      }.padding(.vertical, 8).contentShape(Rectangle())
    }.buttonStyle(.plain)
  }
}

private func metadata(_ row: FileRow, count: Int? = nil) -> String {
  var parts = [row.location]
  if let epub = row.epubPosition { parts.append(epub.label) }
  if let index = row.position?.page, index >= 0, index < Int.max {
    let number = index + 1
    if let count, count >= number {
      parts.append("Page \(number) of \(count)")
    } else {
      parts.append("Page \(number)")
    }
  }
  if let status = row.openStatus { parts.append(status) }
  return parts.joined(separator: " · ")
}

private struct ResumeDocumentView: View {
  let row: FileRow
  let opening: Bool
  @ViewState private var cover: NSImage?
  @ViewState private var count: Int?

  var body: some View {
    HStack(spacing: 22) {
      Group {
        if let cover {
          Image(nsImage: cover).resizable().scaledToFit().shadow(color: .black.opacity(0.13), radius: 2, y: 1)
        } else {
          Image(systemName: "doc.richtext").font(.system(size: 42)).foregroundStyle(.secondary)
        }
      }.frame(width: 110, height: 144).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 7) {
        Text(row.name).font(.title2.weight(.semibold)).lineLimit(2).truncationMode(.middle)
        Text(metadata(row, count: count)).font(Font(InterfaceFont.secondary)).foregroundStyle(.secondary)
        Button(action: row.action) {
          HStack(spacing: 6) {
            if opening { ProgressView().controlSize(.small) }
            Text(opening ? "Opening…" : (row.position == nil && row.epubPosition == nil ? "Open" : "Resume"))
          }
        }
          .font(Font(InterfaceFont.action)).buttonStyle(.borderedProminent).padding(.top, 4)
      }
    }
    .task(id: row.id) {
      let url = URL(fileURLWithPath: row.id)
      guard !url.isEPUB else { return }
      let result = await Task.detached(priority: .utility) { () -> (NSImage, Int)? in
        guard let doc = PDFDocument(url: url), !doc.isLocked, let first = doc.page(at: 0) else { return nil }
        return (first.thumbnail(of: NSSize(width: 220, height: 288), for: .cropBox), doc.pageCount)
      }.value
      guard !Task.isCancelled else { return }
      cover = result?.0
      count = result?.1
    }
  }
}
