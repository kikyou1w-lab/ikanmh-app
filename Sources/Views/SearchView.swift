import SwiftUI

struct SearchView: View {
    @State private var keyword = ""
    @State private var results: [BookCard] = []
    @State private var total = 0
    @State private var searched = false
    @State private var loading = false
    @State private var error: String?
    @State private var searchGeneration = 0
    @State private var history: [String] = UserDefaults.standard.stringArray(forKey: "ikanmh.search.history.v1") ?? []
    @FocusState private var searchFocused: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack {
                    TextField("请输入漫画名称、作者名", text: $keyword)
                        .textFieldStyle(.roundedBorder)
                        .submitLabel(.search)
                        .focused($searchFocused)
                        .onSubmit { search() }
                    Button("搜索") { search() }
                        .disabled(keyword.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .padding()
                Group {
                    if loading && results.isEmpty {
                        LoadingView()
                    } else if let error, results.isEmpty {
                        ErrorView(message: error) { search() }
                    } else if searched {
                        if results.isEmpty {
                            Text("没有找到相关漫画")
                                .foregroundColor(.secondary)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            ScrollView {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("共找到 \(total) 部相关漫画")
                                        .font(.subheadline)
                                        .foregroundColor(.secondary)
                                        .padding(.horizontal)
                                    LazyVGrid(
                                        columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())],
                                        spacing: 12
                                    ) {
                                        ForEach(results) { book in
                                            NavigationLink(value: book) { BookGridCard(book: book) }
                                                .buttonStyle(.plain)
                                        }
                                    }
                                    .padding(.horizontal)
                                }
                                .padding(.vertical)
                            }
                        }
                    } else if history.isEmpty {
                        Text("搜你想看的漫画")
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        // 搜索历史：本地存，点一条直接搜，可清空
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Text("搜索历史").font(.headline)
                                Spacer()
                                Button("清空") {
                                    history = []
                                    UserDefaults.standard.removeObject(forKey: "ikanmh.search.history.v1")
                                }
                                .font(.subheadline)
                            }
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 90), alignment: .leading)], alignment: .leading, spacing: 8) {
                                ForEach(history, id: \.self) { kw in
                                    Button(kw) {
                                        keyword = kw
                                        search()
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .lineLimit(1)
                                }
                            }
                            Spacer()
                        }
                        .padding()
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                }
            }
            .navigationTitle("搜索")
            .navigationDestination(for: BookCard.self) { book in
                BookDetailView(bookId: book.id)
            }
        }
    }

    private func search() {
        let kw = keyword.trimmingCharacters(in: .whitespaces)
        guard !kw.isEmpty else { return }
        searchFocused = false  // 点搜索就收键盘，结果区完整露出来
        history.removeAll { $0 == kw }
        history.insert(kw, at: 0)
        if history.count > 20 { history = Array(history.prefix(20)) }
        UserDefaults.standard.set(history, forKey: "ikanmh.search.history.v1")
        loading = true
        searched = true
        searchGeneration += 1
        let gen = searchGeneration
        Task {
            do {
                let res = try await IkanmhAPI.search(keyword: kw)
                guard gen == searchGeneration else { return }
                results = res.list.dedupedById
                total = res.total
                error = nil
            } catch {
                guard gen == searchGeneration else { return }
                self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
            if gen == searchGeneration { loading = false }
        }
    }
}
