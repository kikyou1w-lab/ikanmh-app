import SwiftUI

struct LibraryView: View { // 构建51排队被取消，重新触发
    static let tags = ["全部", "青春", "性感", "长腿", "多人", "御姐", "巨乳", "新婚", "媳妇",
                       "暧昧", "清纯", "调教", "少妇", "风骚", "同居", "淫乱", "好友", "女神",
                       "诱惑", "偷情", "出轨", "正妹", "家教"]
    static let areas = [("全部", -1), ("韩国", 1), ("日本", 2), ("台湾", 3)]
    static let ends = [("全部", -1), ("连载", 0), ("完结", 1)]

    @State private var tag = "全部"
    @State private var area = -1
    @State private var end = -1
    @State private var books: [BookCard] = []
    @State private var page = 1
    @State private var totalPages = 1
    @State private var loading = false
    @State private var loadingMore = false
    @State private var error: String?
    // 下一页提前拉好放这，滑到底续载时直接用，不用等网络
    // （2026-12-11 录屏：点加载更多要等约 5 秒）
    @State private var prefetched: [Int: BookListResponse] = [:]
    @State private var prefetchKey = ""
    @State private var prefetchTask: Task<BookListResponse?, Never>?
    // 每次换筛选/刷新递增：旧请求回来时对不上号就丢弃，
    // 免得快速切换标签时旧结果盖掉新结果
    @State private var generation = 0

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Self.tags, id: \.self) { t in
                            Button(t) { selectTag(t) }
                                .buttonStyle(.bordered)
                                .tint(tag == t ? .accentColor : .gray)
                                .controlSize(.small)
                        }
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 6)
                }
                HStack(spacing: 16) {
                    Picker("地区", selection: $area) {
                        ForEach(Self.areas, id: \.1) { Text($0.0).tag($0.1) }
                    }
                    .pickerStyle(.segmented)
                    Picker("进度", selection: $end) {
                        ForEach(Self.ends, id: \.1) { Text($0.0).tag($0.1) }
                    }
                    .pickerStyle(.segmented)
                }
                .padding(.horizontal)
                .padding(.bottom, 6)
                .onChange(of: area) { _ in reload() }
                .onChange(of: end) { _ in reload() }

                Group {
                    if loading && books.isEmpty {
                        LoadingView()
                    } else if let error, books.isEmpty {
                        ErrorView(message: error) { reload() }
                    } else if books.isEmpty && !loading {
                        Text("没有符合条件的漫画")
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ScrollView {
                            LazyVGrid(
                                columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())],
                                spacing: 10
                            ) {
                                ForEach(books) { book in
                                    NavigationLink(value: book) { BookGridCard(book: book) }
                                        .buttonStyle(.plain)
                                }
                                // 续载触发点必须放在 LazyVGrid 里：放在网格外是非懒加载视图，
                                // 进书库 onAppear 就触发、还会连环续载，请求一慢就一直转圈
                                // （2026-12-12 老板实测滑到底一直「加载中…」）
                                if page < totalPages {
                                    Group {
                                        if let error {
                                            // 自动重试一次仍失败才露手动重试，避免无限重试
                                            Button("加载失败，点此重试") {
                                                self.error = nil
                                                Task { await loadMore() }
                                            }
                                        } else {
                                            // 滑到底自动续载下一页，不用再点「加载更多」
                                            HStack(spacing: 8) {
                                                ProgressView()
                                                Text("加载中…").foregroundColor(.secondary)
                                            }
                                            .id(page)  // 每页换身份：底部还露着时也能继续自动续载
                                            .onAppear { Task { await loadMore() } }
                                        }
                                    }
                                    .gridCellColumns(4)
                                    .padding(.vertical, 12)
                                }
                            }
                            .padding()
                        }
                        .refreshable { await refresh() }
                    }
                }
            }
            .navigationTitle("书库")
            .navigationDestination(for: BookCard.self) { book in
                BookDetailView(bookId: book.id)
            }
            // .task 在从详情页返回时也会重新执行：已有数据就别 reload，
            // 否则已加载的页被清掉、列表滚回最顶部（2026-12-11 老板录屏反馈）
            .task { if books.isEmpty { reload() } }
        }
    }

    /// 下拉刷新：回到第 1 页重新拉（等拉完转圈才停）
    private func refresh() async {
        generation += 1
        page = 1
        totalPages = 1
        prefetched = [:]
        prefetchTask?.cancel()
        prefetchTask = nil
        error = nil
        await loadPage(1, replace: true)
    }

    private func selectTag(_ t: String) {
        tag = t
        reload()
    }

    private var filterKey: String { "\(tag)|\(area)|\(end)" }

    private func reload() {
        generation += 1
        page = 1
        totalPages = 1
        books = []
        prefetched = [:]
        prefetchTask?.cancel()
        prefetchTask = nil
        error = nil
        Task { await loadPage(1, replace: true) }
    }

    private func loadMore() async {
        guard page < totalPages, !loadingMore else { return }
        let gen = generation
        loadingMore = true
        defer { loadingMore = false }
        let next = page + 1
        // 预拉还在路上就等它，别再发一个重复请求抢带宽、把等待拉长
        if prefetchKey == filterKey, prefetched[next] == nil, let task = prefetchTask {
            _ = await task.value
        }
        guard gen == generation else { return }
        if prefetchKey == filterKey, let res = prefetched[next] {
            prefetched[next] = nil
            books = (books + res.list).dedupedById
            page = res.page
            totalPages = res.total_pages
            error = nil
            prefetchNext()
            return
        }
        await loadPage(next, replace: false)
    }

    /// 当前页出完就后台预拉下一页（同时也把服务端分页缓存捂热）
    private func prefetchNext() {
        guard page < totalPages else { return }
        let next = page + 1
        guard prefetched[next] == nil else { return }
        let key = filterKey
        let t = tag, a = area, e = end
        prefetchKey = key
        prefetchTask = Task {
            let res = try? await IkanmhAPI.booklist(tag: t, area: a, end: e, page: next)
            if let res, key == filterKey {
                prefetched[next] = res
                // 下一页封面也提前下好，滑到底直接出图不转圈
                let covers = res.list.compactMap { URL(string: $0.cover) }
                Task { await ImageCache.shared.prefetch(urls: covers, maxPixelSize: 480) }
            }
            return res
        }
    }

    private func loadPage(_ p: Int, replace: Bool, attempt: Int = 0) async {
        let gen = generation
        if replace { loading = true } else { loadingMore = true }
        defer { if gen == generation { loading = false; loadingMore = false } }
        do {
            let res = try await IkanmhAPI.booklist(tag: tag, area: area, end: end, page: p)
            guard gen == generation else { return }
            books = replace ? res.list.dedupedById : (books + res.list).dedupedById
            page = res.page
            totalPages = res.total_pages
            error = nil
            prefetchNext()
        } catch {
            guard gen == generation else { return }
            // 续载失败自动重试一次，仍失败才露手动重试按钮，不无限转圈
            if !replace, attempt < 1 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                await loadPage(p, replace: replace, attempt: attempt + 1)
                return
            }
            self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }
}
