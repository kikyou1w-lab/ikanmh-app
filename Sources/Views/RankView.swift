import SwiftUI

struct RankView: View {
    @State private var rank: RankResponse?
    @State private var selected: RankKey = .newBooks
    @State private var error: String?
    @State private var loading = false

    var body: some View {
        NavigationStack {
            Group {
                if loading && rank == nil {
                    LoadingView()
                } else if let rank {
                    VStack(spacing: 0) {
                        Picker("榜单", selection: $selected) {
                            ForEach(RankKey.allCases) { key in
                                Text(key.rawValue).tag(key)
                            }
                        }
                        .pickerStyle(.segmented)
                        .padding()
                        if rank.list(for: selected).isEmpty {
                            VStack(spacing: 12) {
                                Text("这个榜单暂时没有数据").foregroundColor(.secondary)
                                Button("刷新") { Task { await load(force: true) } }
                                    .buttonStyle(.bordered)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                        List(rank.list(for: selected)) { item in
                            NavigationLink(value: BookCard(id: item.id, title: item.title, cover: item.cover)) {
                                HStack(spacing: 12) {
                                    Text("\(item.rank)")
                                        .font(.headline)
                                        .foregroundColor(item.rank <= 3 ? .red : .secondary)
                                        .frame(width: 24)
                                    BookCoverView(url: item.cover)
                                        .frame(width: 48)
                                    Text(item.title)
                                        .lineLimit(2)
                                }
                            }
                        }
                        .listStyle(.plain)
                        .refreshable { await load(force: true) }
                        }
                    }
                } else if let error {
                    ErrorView(message: error) { Task { await load() } }
                } else {
                    LoadingView()
                }
            }
            .navigationTitle("排行")
            .navigationDestination(for: BookCard.self) { book in
                BookDetailView(bookId: book.id)
            }
            .task { await load() }
        }
    }

    private func load(force: Bool = false) async {
        if rank != nil && !force { return }
        loading = true
        defer { loading = false }
        do {
            rank = try await IkanmhAPI.rank()
            error = nil
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }
}
