import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// 竖屏章节阅读器：图片全部来自 API 返回的图片地址，逐张滚动加载；
/// 点按切换界面显隐；底部上一话 / 目录 / 下一话。黑色背景，无广告。
/// 图片走磁盘 + 内存缓存并预加载后面 10 张；打开时回到上次看到的位置；
/// 图片加载失败点一下重试。
struct ReaderView: View {
    var book: BookDetail
    var chapter: ChapterRef
    var startIndex: Int = 0

    @EnvironmentObject private var store: LibraryStore
    @State private var currentChapter: ChapterRef
    @State private var detail: ChapterDetail?
    @State private var error: String?
    @State private var loading = false
    @State private var chromeHidden = false
    @State private var showChapters = false
    @State private var currentIndex = 0
    @State private var lastSavedIndex = -1
    @State private var lastSavedAt = Date.distantPast
    @State private var restoreTarget: Int?
    @State private var didRestoreScroll = false
    @State private var showSettings = false
    // 阅读设置持久化：亮度（0.3~1，黑色遮罩实现，不改系统亮度）、翻页方式
    @AppStorage("ikanmh.reader.brightness") private var brightness: Double = 1.0
    @AppStorage("ikanmh.reader.pagingMode") private var pagingMode: String = "vertical"

    init(book: BookDetail, chapter: ChapterRef, startIndex: Int = 0) {
        self.book = book
        self.chapter = chapter
        self.startIndex = startIndex
        _currentChapter = State(initialValue: chapter)
        _restoreTarget = State(initialValue: startIndex > 0 ? startIndex : nil)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            Group {
                if loading && detail == nil {
                    ProgressView().tint(.white)
                } else if let detail, detail.images.isEmpty {
                    VStack(spacing: 12) {
                        Text("这一话暂时没有图片").foregroundColor(.white)
                        Button("重试") { Task { await load(force: true) } }
                            .buttonStyle(.bordered).tint(.white)
                    }
                } else if let detail {
                    if pagingMode == "horizontal" {
                        TabView(selection: $currentIndex) {
                            ForEach(Array(detail.images.enumerated()), id: \.offset) { index, url in
                                ReaderImage(
                                    url: url,
                                    prefetchURLs: Array(detail.images.dropFirst(index + 1).prefix(3))
                                )
                                .tag(index)
                            }
                        }
                        .tabViewStyle(.page(indexDisplayMode: .never))
                        // 分页滚动与系统侧滑返回抢左边缘手势会撕裂画面：
                        // 让分页手势等侧滑返回先判定，边缘滑动只触发返回。
                        .background(PopGesturePriorityFix())
                        .onTapGesture { chromeHidden.toggle() }
                        .onChange(of: currentIndex) { _ in saveProgress(force: false) }
                        .onAppear {
                            if let target = restoreTarget {
                                currentIndex = min(max(target, 0), max(detail.images.count - 1, 0))
                                restoreTarget = nil
                            }
                        }
                    } else {
                    ScrollViewReader { proxy in
                        ScrollView(showsIndicators: false) {
                            LazyVStack(spacing: 0) {
                                ForEach(Array(detail.images.enumerated()), id: \.offset) { index, url in
                                    ReaderImage(
                                        url: url,
                                        prefetchURLs: Array(detail.images.dropFirst(index + 1).prefix(10))
                                    )
                                    .id(index)
                                    .onAppear { onPageAppear(index) }
                                }
                            }
                        }
                        .onTapGesture { chromeHidden.toggle() }
                        .onAppear { restoreScroll(proxy: proxy, imageCount: detail.images.count) }
                        .onChange(of: detail.id) { _ in
                            restoreScroll(proxy: proxy, imageCount: detail.images.count)
                        }
                    }
                    }
                } else if let error {
                    VStack(spacing: 12) {
                        Text(error).foregroundColor(.white)
                        Button("重试") { Task { await load() } }
                            .buttonStyle(.bordered)
                            .tint(.white)
                    }
                }
            }
            Color.black.opacity(1 - brightness)
                .ignoresSafeArea()
                .allowsHitTesting(false)
        }
        // 内容全屏铺满、工具栏浮在上面：转场和显隐工具栏时安全区变化
        // 不再挤压阅读画面，避免侧滑返回时错位撕裂。
        .ignoresSafeArea()
        // 不要用 preferredColorScheme(.dark)：它切的是整个窗口，
        // 侧滑返回时上一页会被渲染成黑底再闪回白底（2026-12-12 录屏闪黑白）。
        // 只染阅读页自己的导航栏和底栏，上一页保持原样，过渡才干净。
        .toolbarBackground(Color.black, for: .navigationBar, .bottomBar)
        .toolbarBackground(.visible, for: .navigationBar, .bottomBar)
        .toolbarColorScheme(.dark, for: .navigationBar, .bottomBar)
        .background(InteractivePopControl(enabled: pagingMode != "horizontal"))
        .navigationTitle(detail?.title ?? currentChapter.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar(chromeHidden ? .hidden : .visible, for: .navigationBar)
        .toolbar(chromeHidden ? .hidden : .visible, for: .bottomBar)
        .toolbar {
            ToolbarItemGroup(placement: .bottomBar) {
                Button("上一话") { go(to: detail?.prev) }
                    .disabled(detail?.prev == nil)
                Spacer()
                Button("目录") { showChapters = true }
                Spacer()
                Button("下一话") { go(to: detail?.next) }
                    .disabled(detail?.next == nil)
                Spacer()
                Button("设置") { showSettings = true }
            }
        }
        .sheet(isPresented: $showSettings) {
            NavigationStack {
                Form {
                    Section("亮度") {
                        HStack {
                            Image(systemName: "sun.min")
                            Slider(value: $brightness, in: 0.3...1.0)
                            Image(systemName: "sun.max")
                        }
                    }
                    Section("翻页方式") {
                        Picker("翻页方式", selection: $pagingMode) {
                            Text("上下滚动").tag("vertical")
                            Text("左右翻页").tag("horizontal")
                        }
                        .pickerStyle(.segmented)
                    }
                }
                .navigationTitle("阅读设置")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { showSettings = false }
                    }
                }
            }
            .presentationDetents([.medium])
        }
        .sheet(isPresented: $showChapters) {
            ChapterListSheet(
                book: book,
                chapters: detail?.chapters ?? book.chapters,
                currentId: currentChapter.id
            ) { selected in
                showChapters = false
                go(to: selected)
            }
        }
        .task(id: currentChapter.id) { await load() }
        .onDisappear { saveProgress(force: true) }
    }

    private func go(to chapter: ChapterRef?) {
        guard let chapter else { return }
        // 目录里点当前话不重载，免得闪一下黑屏还丢阅读位置
        if chapter.id == currentChapter.id, detail != nil, error == nil { return }
        currentChapter = chapter
        detail = nil
        error = nil
        currentIndex = 0
        lastSavedIndex = -1
        lastSavedAt = .distantPast
        // 回到最初打开的那话时，回到上次保存的位置；其他话从头看。
        if chapter.id == self.chapter.id,
           let p = store.progress(for: book.id), p.chapterId == chapter.id {
            restoreTarget = p.pageIndex
        } else {
            restoreTarget = nil
        }
        didRestoreScroll = false
    }

    private func load(force: Bool = false) async {
        if !force, detail?.id == currentChapter.id { return }
        let requestedId = currentChapter.id
        loading = true
        defer { if requestedId == currentChapter.id { loading = false } }
        do {
            let d = try await IkanmhAPI.chapter(id: requestedId)
            // 快速切话时旧请求后回来，别把上一话内容盖到当前话
            guard requestedId == currentChapter.id else { return }
            detail = d
            error = nil
            warmUp(d)
            store.recordHistory(book: book, chapter: ChapterRef(id: d.id, title: d.title))
        } catch {
            guard requestedId == currentChapter.id else { return }
            self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// 章节一打开就并行预热：首屏 6 张高优先级先下，其余低优先级排队；
    /// 再顺手把下一章的图片列表和前 8 张图提前拉好，点「下一话」秒开
    /// （2026-12-12 老板反馈点进章节内容还转圈）。
    private func warmUp(_ d: ChapterDetail) {
        let urls = d.images.compactMap { URL(string: $0) }
        Task {
            for url in urls.prefix(6) {
                Task { _ = await ImageCache.shared.image(for: url) }
            }
            // 只预拉后面 30 张：一话上百张全预拉抢带宽又费流量，
            // 滚动时 ReaderImage 还会接着预拉后面的
            await ImageCache.shared.prefetch(urls: Array(urls.dropFirst(6).prefix(30)))
        }
        if let next = d.next {
            Task {
                // 等首屏图先下完再拉下一章，不抢当前章带宽
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard let nd = try? await IkanmhAPI.chapter(id: next.id) else { return }
                let nextURLs = nd.images.prefix(8).compactMap { URL(string: $0) }
                await ImageCache.shared.prefetch(urls: nextURLs)
            }
        }
    }

    // MARK: - 断点续看

    private func onPageAppear(_ index: Int) {
        currentIndex = index
        saveProgress(force: false)
    }

    /// index 变化且距上次保存超过 2 秒才写；退出阅读器时强制写一次。
    private func saveProgress(force: Bool) {
        // 章节没加载出来就退出时别写进度，免得把上次位置冲成第 1 张
        guard detail != nil else { return }
        guard currentIndex != lastSavedIndex else { return }
        let now = Date()
        guard force || now.timeIntervalSince(lastSavedAt) > 2 else { return }
        lastSavedIndex = currentIndex
        lastSavedAt = now
        store.saveProgress(
            bookId: book.id,
            chapterId: currentChapter.id,
            chapterTitle: currentChapter.title,
            pageIndex: currentIndex
        )
    }

    /// 打开一话后滚到上次看到的那张（LazyVStack 布局需要一点时间，分两次尝试）。
    private func restoreScroll(proxy: ScrollViewProxy, imageCount: Int) {
        guard !didRestoreScroll, let target = restoreTarget, imageCount > 0 else { return }
        let clamped = min(max(target, 0), imageCount - 1)
        guard clamped > 0 else { return }
        didRestoreScroll = true
        restoreTarget = nil
        Task {
            for delay in [350_000_000, 900_000_000] {
                do {
                    try await Task.sleep(nanoseconds: UInt64(delay))
                } catch {
                    return
                }
                proxy.scrollTo(clamped, anchor: .top)
            }
        }
    }
}

struct ReaderImage: View {
    var url: String
    var prefetchURLs: [String] = []

    var body: some View {
        CachedImage(url: url, prefetchURLs: prefetchURLs) { phase, retry in
            switch phase {
            case .success(let image):
                Image(uiImage: image).resizable().scaledToFit()
            case .failure:
                Button { retry() } label: {
                    Color(white: 0.12)
                        .frame(height: 400)
                        .overlay {
                            VStack(spacing: 8) {
                                Image(systemName: "exclamationmark.triangle")
                                    .foregroundColor(.gray)
                                Text("加载失败，点一下重试")
                                    .font(.subheadline)
                                    .foregroundColor(.gray)
                            }
                        }
                }
                .buttonStyle(.plain)
            case .empty:
                Color(white: 0.08)
                    .frame(height: 400)
                    .overlay { ProgressView().tint(.gray) }
            }
        }
        .frame(maxWidth: .infinity)
    }
}

/// 左右翻页（TabView 分页）时，分页滚动的拖动手势与系统侧滑返回
/// 同时响应左边缘滑动，两边各动一半，画面撕裂重叠。
/// 这里找到分页的 UIScrollView，让它的拖动手势等侧滑返回手势
/// 判定失败后才生效：从左边缘滑只触发返回，在别处滑正常翻页。
struct PopGesturePriorityFix: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        DispatchQueue.main.async {
            guard let nav = uiView.owningViewController?.navigationController,
                  let pop = nav.interactivePopGestureRecognizer else { return }
            pop.isEnabled = true
            for scrollView in uiView.owningViewController?.view.allScrollViews ?? []
            where scrollView.isPagingEnabled {
                scrollView.panGestureRecognizer.require(toFail: pop)
            }
        }
    }
}

private extension UIView {
    var owningViewController: UIViewController? {
        var responder: UIResponder? = self
        while let current = responder {
            if let vc = current as? UIViewController { return vc }
            responder = current.next
        }
        return nil
    }

    var allScrollViews: [UIScrollView] {
        var result: [UIScrollView] = []
        for sub in subviews {
            if let scroll = sub as? UIScrollView { result.append(scroll) }
            result.append(contentsOf: sub.allScrollViews)
        }
        return result
    }
}

struct ChapterListSheet: View {
    var book: BookDetail
    var chapters: [ChapterRef]
    var currentId: Int
    var onSelect: (ChapterRef) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
            List(chapters) { ch in
                Button {
                    onSelect(ch)
                } label: {
                    HStack {
                        Text(ch.title)
                        Spacer()
                        if ch.id == currentId {
                            Image(systemName: "checkmark")
                        }
                    }
                }
                .id(ch.id)
            }
            .onAppear {
                // 目录打开直接定位到当前话，几百话不用从头翻
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    proxy.scrollTo(currentId, anchor: .center)
                }
            }
            }
            .navigationTitle("\(book.title) · 目录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}


/// 左右翻页（TabView 分页滚动）时关掉系统侧滑返回：两个横向手势抢同一
/// 段滑动，画面会被撕成两半（2026-12-12 老板录屏）。竖向滚动模式不关。
/// 离开阅读页时恢复，避免影响其他页面。
struct InteractivePopControl: UIViewRepresentable {
    var enabled: Bool

    final class Coordinator {
        weak var nav: UINavigationController?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView { UIView() }

    func updateUIView(_ view: UIView, context: Context) {
        let coordinator = context.coordinator
        DispatchQueue.main.async {
            if let nav = view.owningNavigationController() {
                coordinator.nav = nav
            }
            coordinator.nav?.interactivePopGestureRecognizer?.isEnabled = enabled
        }
    }

    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) {
        // 视图拆除时响应链可能已断，用之前存下的导航控制器恢复侧滑返回
        DispatchQueue.main.async {
            coordinator.nav?.interactivePopGestureRecognizer?.isEnabled = true
        }
    }
}

private extension UIView {
    /// 沿响应链找到自己所在的视图控制器，再拿它的导航控制器
    /// （每个 Tab 各有一个 NavigationStack，不能从根视图乱找第一个）。
    func owningNavigationController() -> UINavigationController? {
        var responder: UIResponder? = self
        while let r = responder {
            if let vc = r as? UIViewController {
                return vc.navigationController
            }
            responder = r.next
        }
        return nil
    }
}
