import SwiftUI

struct PreviewSearch: View {
    let root: String
    let choose: (PreviewFile) -> Void
    @State private var query = ""
    @State private var results: [WorkspaceSearchHit] = []
    private struct Request: Equatable {
        let root: String
        let query: String
    }
    @State private var loaded: Request?
    @State private var submitted: Request?
    private var request: Request { Request(root: root, query: query) }
    @State private var searchID = UUID()

    var body: some View {
        let current = request
        let searching = !query.isEmpty && loaded != current
        VStack(alignment: .leading, spacing: 6) {
            TextField("Search in files", text: $query).textFieldStyle(.plain).padding(6)
                .modifier(PopupKeyboardControl(id: searchID, search: true))
                .onSubmit {
                    guard !query.isEmpty else { return }
                    if loaded == request { openFirst() }
                    else { submitted = request }
                }
            if !query.isEmpty {
                Divider()
                PopupScrollView(limit: 205) {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        if searching {
                            // Results from the previous query stay visible while it is refined.
                            if results.isEmpty { SearchSkeleton(rows: 4, context: true) }
                            else { LoadingOrbit().padding(8) }
                        }
                        if !searching && results.isEmpty { Text("No matches").foregroundStyle(.secondary).padding(8) }
                        ForEach(results) { hit in
                            SelectRow(title: hit.url.lastPathComponent, subtitle: hit.context) {
                                guard loaded == request else { return }
                                choose(PreviewFile(url: hit.url, line: hit.line))
                            }.disabled(searching)
                        }
                    }
                }
            }
        }.padding(8).frame(width: 340)
        .task(id: current) {
            guard !Task.isCancelled else { return }
            if submitted != current { submitted = nil }
            guard !current.query.isEmpty else { results = []; loaded = nil; return }
            do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
            let hits = await WorkspaceFileSearch.find(current.query, roots: [current.root], text: true)
            guard !Task.isCancelled, request == current else { return }
            results = hits
            loaded = current
            if submitted == current {
                submitted = nil
                openFirst()
            }
        }
    }

    private func openFirst() {
        if let first = results.first { choose(PreviewFile(url: first.url, line: first.line)) }
    }
}
