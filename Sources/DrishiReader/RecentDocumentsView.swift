import PDFKit
import SwiftUI
import QuickLookThumbnailing

extension Entry {
  var lastUsed: Date {
    max(opened, Date(timeIntervalSince1970: epubPosition?.readAt ?? position?.readAt ?? 0))
  }
}

private extension FileRow {
  var url: URL { URL(fileURLWithPath: id) }

}

struct RecentDocumentsView: View {
  let rows: [FileRow]
  let shelf: Shelf
  let showsThumbnails: Bool
  let edit: (FileRow) -> Void
  let remove: (FileRow) -> Void
  let openingPath: String?
  let downloading: Set<String>

  private func opening(_ row: FileRow) -> Bool {
    openingPath == row.id || (openingPath != nil && openingPath == row.cachedPath) || (shelf == .drive && downloading.contains(row.id))
  }
  @ViewBuilder private func authorLine(_ row: FileRow) -> some View {
    if !row.authors.isEmpty {
      Text(row.authors.formatted(.list(type: .and))).font(.subheadline).foregroundStyle(.secondary)
    }
  }

  @ViewBuilder private func preview(_ row: FileRow, width: CGFloat, fillsCover: Bool = false) -> some View {
    ZStack {
      if shelf == .drive && row.cachedPath == nil {
        Image(systemName: "doc.richtext").foregroundStyle(.secondary).frame(width: width)
      } else { RecentThumbnail(url: row.cachedPath.map { URL(fileURLWithPath: $0) } ?? row.url, width: width, fillsCover: fillsCover) }
      if opening(row) { ProgressView().controlSize(.small).accessibilityLabel("Opening " + row.displayTitle) }
    }
  }

  @ViewBuilder private func documentActions(_ row: FileRow) -> some View {
    if shelf != .drive { Button("Edit Library Details…") { edit(row) } }
    if shelf != .drive || row.cachedPath != nil {
      Button("Remove from Library", role: .destructive) { remove(row) }
    }
  }

  @ViewBuilder private func detailsMenu(_ row: FileRow) -> some View {
    if shelf != .drive || row.cachedPath != nil {
      Menu { documentActions(row) } label: {
        Image(systemName: "ellipsis").frame(width: 26, height: 24).contentShape(Rectangle())
      }
      .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
      .background(.regularMaterial, in: Capsule())
      .accessibilityLabel("More options for " + row.displayTitle)
      .help("More options for " + row.displayTitle)
    }
  }

  var body: some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 0) {
        section("PDFs", files: rows.filter { !$0.url.isEPUB })
        section("EPUBs", files: rows.filter { $0.url.isEPUB })
      }.padding(.horizontal, 20).padding(.vertical, 14)
    }.background(Color(nsColor: .textBackgroundColor)).disabled(openingPath != nil)
  }

  @ViewBuilder private func section(_ title: String, files: [FileRow]) -> some View {
    if !files.isEmpty {
      Text(title).font(.title3.bold()).padding(.top, 16).padding(.bottom, 8)
      if showsThumbnails {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 156, maximum: 156), spacing: 16, alignment: .topLeading)], alignment: .leading, spacing: 18) {
          ForEach(files) { row in
            Button(action: row.action) {
              VStack(alignment: .leading, spacing: 6) {
                preview(row, width: 156, fillsCover: true)
                  .frame(width: 156, height: 208)
                  .clipShape(RoundedRectangle(cornerRadius: 4))
                Text(row.displayTitle).font(.body.weight(.medium)).lineLimit(2).truncationMode(.middle)
                authorLine(row)
                if shelf == .drive { Text(row.detail).font(.caption).foregroundStyle(.secondary) }
                else {
                  Text([row.metadata.pages.map { "\($0) pages" }, "Opened " + row.detail].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
                }
              }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).help(row.displayTitle)
              .contextMenu { documentActions(row) }
              .overlay(alignment: .topTrailing) { detailsMenu(row).padding(5) }
          }
        }
      } else {
        HStack(spacing: 10) {
          Text("Name").frame(maxWidth: .infinity, alignment: .leading)
          if shelf != .drive { Text("Pages").frame(width: 60, alignment: .trailing) }
          Text(shelf == .drive ? "Status" : "Last opened").frame(width: 106, alignment: .trailing)
          if shelf != .drive { Color.clear.frame(width: 26, height: 1) }
        }.font(.caption).foregroundStyle(.secondary).padding(.bottom, 5)
        ForEach(files) { row in
          Divider()
          HStack(spacing: 10) {
            Button(action: row.action) {
              HStack(spacing: 10) {
                preview(row, width: 32)
                VStack(alignment: .leading, spacing: 3) {
                  Text(row.displayTitle).font(.body.weight(.medium)).lineLimit(1).truncationMode(.middle)
                  authorLine(row)
                }
                Spacer(minLength: 0)
                if shelf != .drive { Text(row.metadata.pages.map(String.init) ?? "—").font(.caption).frame(width: 60, alignment: .trailing) }
                Text(row.detail).font(.caption).foregroundStyle(.secondary)
                  .frame(width: 106, alignment: .trailing)
              }.padding(.vertical, 6).contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(opening(row))
              .contextMenu { documentActions(row) }
            detailsMenu(row)
          }
        }
      }
    }
  }
}

private struct RecentThumbnail: View {
  let url: URL
  let width: CGFloat
  let fillsCover: Bool
  private var height: CGFloat { fillsCover ? width * 4 / 3 : width * 1.3 }
  @ViewState private var thumbnail: NSImage?

  var body: some View {
    Group {
      if let thumbnail {
        Image(nsImage: thumbnail).resizable().aspectRatio(contentMode: fillsCover ? .fill : .fit)
      } else {
        Image(systemName: url.isEPUB ? "book.closed" : "doc.richtext")
          .font(.system(size: width * 0.7)).foregroundStyle(.secondary)
      }
    }.frame(width: width, height: height).accessibilityHidden(true)
      .task(id: url) {
        thumbnail = nil
        let size = CGSize(width: width * 2, height: height * 2)
        let image: NSImage?
        if url.isEPUB {
          let request = QLThumbnailGenerator.Request(fileAt: url, size: size, scale: 1, representationTypes: .thumbnail)
          image = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).nsImage
        } else {
          image = await Task.detached(priority: .utility) {
            guard let pdf = PDFDocument(url: url), !pdf.isLocked else { return nil as NSImage? }
            return pdf.page(at: 0)?.thumbnail(of: size, for: .cropBox)
          }.value
        }
        if !Task.isCancelled { thumbnail = image }
      }
  }
}
