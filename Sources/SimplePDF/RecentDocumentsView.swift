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
  var resumePoint: String? {
    if let epubPosition { return epubPosition.label }
    guard let page = position?.page, page >= 0, page < Int.max else { return nil }
    return "Page \(page + 1)"
  }
}

struct RecentDocumentsView: View {
  let rows: [FileRow]
  let shelf: Shelf
  let showsThumbnails: Bool
  let searching: Bool
  let openingPath: String?
  let downloading: Set<String>

  private func opening(_ row: FileRow) -> Bool {
    openingPath == row.id || (openingPath != nil && openingPath == row.cachedPath) || (shelf == .drive && downloading.contains(row.id))
  }
  private func subtitle(_ row: FileRow) -> String {
    let continuing = shelf == .recent && !searching && rows.first?.id == row.id && row.resumePoint != nil
    return [continuing ? "Continue Reading" : nil, row.openStatus, row.location].compactMap { $0 }.joined(separator: " · ")
  }
  @ViewBuilder private func preview(_ row: FileRow, width: CGFloat) -> some View {
    ZStack {
      if shelf == .drive && row.cachedPath == nil {
        Image(systemName: "doc.richtext").foregroundStyle(.secondary).frame(width: width)
      } else { RecentThumbnail(url: row.cachedPath.map { URL(fileURLWithPath: $0) } ?? row.url, width: width) }
      if opening(row) { ProgressView().controlSize(.small).accessibilityLabel("Opening " + row.name) }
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
      HStack {
        Text(title).font(.title3.bold())
        Text("\(files.count)").foregroundStyle(.secondary)
      }.padding(.top, 16).padding(.bottom, 8)
      if showsThumbnails {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 158), spacing: 16)], alignment: .leading, spacing: 18) {
          ForEach(files) { row in
            Button(action: row.action) {
              VStack(alignment: .leading, spacing: 6) {
                preview(row, width: 148)
                  .frame(maxWidth: .infinity)
                  .padding(.vertical, 8)
                  .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                Text(row.name).font(.body.weight(.medium)).lineLimit(2).truncationMode(.middle)
                Text(subtitle(row)).font(.caption).foregroundStyle(.secondary)
                if let point = row.resumePoint { Text(point).font(.caption) }
                Text(row.detail).font(.caption).foregroundStyle(.secondary)
              }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).help(row.name)
          }
        }
      } else {
        HStack(spacing: 10) {
          Text("Name").frame(maxWidth: .infinity, alignment: .leading)
          Text("Resume point").frame(width: 108, alignment: .leading)
          Text(shelf == .drive ? "Status" : "Last opened").frame(width: 106, alignment: .trailing)
        }.font(.caption).foregroundStyle(.secondary).padding(.bottom, 5)
        ForEach(files) { row in
          Divider()
          Button(action: row.action) {
            HStack(spacing: 10) {
              preview(row, width: 32)
              VStack(alignment: .leading, spacing: 3) {
                Text(row.name).font(.body.weight(.medium)).lineLimit(1).truncationMode(.middle)
                Text(subtitle(row))
                  .font(.caption).foregroundStyle(.secondary).lineLimit(1)
              }
              Spacer(minLength: 0)
              Text(row.resumePoint ?? "—").font(.caption).foregroundStyle(.secondary)
                .frame(width: 108, alignment: .leading)
              Text(row.detail).font(.caption).foregroundStyle(.secondary)
                .frame(width: 106, alignment: .trailing)
            }.padding(.vertical, 6).contentShape(Rectangle())
          }.buttonStyle(.plain).disabled(opening(row))
        }
      }
    }
  }
}

private struct RecentThumbnail: View {
  let url: URL
  let width: CGFloat
  @ViewState private var thumbnail: NSImage?

  var body: some View {
    Group {
      if let thumbnail {
        Image(nsImage: thumbnail).resizable().scaledToFit()
      } else {
        Image(systemName: url.isEPUB ? "book.closed" : "doc.richtext")
          .font(.system(size: width * 0.7)).foregroundStyle(.secondary)
      }
    }.frame(width: width, height: width * 1.3).accessibilityHidden(true)
      .task(id: url) {
        thumbnail = nil
        let size = CGSize(width: width * 2, height: width * 2.6)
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
