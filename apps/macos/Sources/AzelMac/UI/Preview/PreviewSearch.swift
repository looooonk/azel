import SwiftUI

struct PreviewSearch: View {
    let root: String
    let choose: (PreviewFile) -> Void
    @State private var query = ""
    @State private var results: [WorkspaceSearchHit] = []
    @State private var searching = false
    @State private var searchID = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("Search in files", text: $query).textFieldStyle(.plain).padding(6)
                .modifier(PopupKeyboardControl(id: searchID, search: true))
                .onSubmit { if let first = results.first { choose(PreviewFile(url: first.url, line: first.line)) } }
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    if searching {
                        // Results from the previous query stay visible while it is refined.
                        if results.isEmpty { SearchSkeleton(rows: 4, context: true) }
                        else { ProgressView().controlSize(.small).padding(8) }
                    }
                    if !query.isEmpty && !searching && results.isEmpty { Text("No matches").foregroundStyle(.secondary).padding(8) }
                    ForEach(results) { hit in
                        SelectRow(title: hit.url.lastPathComponent, subtitle: hit.context) {
                            choose(PreviewFile(url: hit.url, line: hit.line))
                        }
                    }
                }
            }
        }.padding(8).frame(width: 340, height: 260)
        .task(id: query) {
            guard !query.isEmpty else { results = []; searching = false; return }
            searching = true
            do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
            let hits = await WorkspaceFileSearch.find(query, roots: [root], text: true)
            if !Task.isCancelled { results = hits; searching = false }
        }
    }
}
