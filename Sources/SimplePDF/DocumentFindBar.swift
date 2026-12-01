import SwiftUI

struct DocumentFindBar: View {
  let result: String
  let search: (String) -> Void
  let step: (Int) -> Void
  let close: () -> Void
  @ViewState private var query = ""
  @FocusState private var focused: Bool

  var body: some View {
    HStack {
      TextField("Find in document", text: $query).focused($focused)
        .onSubmit { search(query) }
      Text(result).font(.caption).foregroundStyle(.secondary)
      Button("Previous") { step(-1) }
      Button("Next") { step(1) }
      Button("Done", action: close)
    }.padding(8).onAppear { focused = true }.onExitCommand(perform: close)
  }
}
