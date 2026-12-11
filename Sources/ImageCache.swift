import SwiftUI
import CryptoKit
import ImageIO
#if canImport(UIKit)
import UIKit
#endif

/// 图片缓存：内存 NSCache + 磁盘 Caches/ikanmh-images。
/// 2026-12-12 老板反馈章节页慢、问缓存能不能放大：磁盘 500MB→1GB，
/// 内存 100MB/300 张→256MB/800 张；解码时按显示尺寸降采样（封面 480px、
/// 章节图 1600px），内存里不再塞原图，滚动和翻页都轻一截。
/// 只存图片，不碰其他数据；下载失败不写入缓存。
actor ImageCache {
    static let shared = ImageCache()

    private let memory = NSCache<NSString, UIImage>()
    private let maxDiskBytes: Int64 = 1024 * 1024 * 1024
    private var inFlight: [String: Task<Data?, Never>] = [:]
    /// 磁盘占用估算：启动时扫一次，之后增删时维护。
    /// 以前每写一张图就全目录扫描一遍算大小，缓存文件一多反而拖慢加载。
    private var diskBytes: Int64 = -1

    /// 专用会话：同域名并发连接拉到 16（系统默认 6），章节首屏几张图
    /// 能真正并行下；不用系统 URLCache，自己这层磁盘缓存说了算。
    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 16
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 60
        return URLSession(configuration: config)
    }()

    private let directory: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        let dir = caches.appendingPathComponent("ikanmh-images", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private init() {
        memory.totalCostLimit = 256 * 1024 * 1024
        memory.countLimit = 800
    }

    /// 先内存，再磁盘，都没有就下载；同一 URL 同一时间只下一个。
    /// maxPixelSize 是解码降采样的最大边长（封面小、章节图大，分开缓存）。
    /// priority 高的（首屏/正在看的）先下，预加载的排后面不抢带宽。
    func image(for url: URL, maxPixelSize: Int = 1600, priority: Float = URLSessionTask.highPriority) async -> UIImage? {
        let key = "\(url.absoluteString)#\(maxPixelSize)"
        if let cached = memory.object(forKey: key as NSString) {
            return cached
        }
        // 磁盘读+解码放后台并行做：以前都在 actor 里串行执行，
        // 一屏封面逐张排队解码，滚动时明显卡顿
        let diskImage = await Task.detached(priority: .userInitiated) { [directory] in
            Self.loadAndDecode(url: url, directory: directory, maxPixelSize: maxPixelSize)
        }.value
        if let img = diskImage {
            memory.setObject(img, forKey: key as NSString, cost: Self.cost(of: img))
            return img
        }
        let flightKey = url.absoluteString
        if let existing = inFlight[flightKey] {
            guard let data = await existing.value,
                  let img = await Self.decodeDetached(data, maxPixelSize: maxPixelSize) else { return nil }
            memory.setObject(img, forKey: key as NSString, cost: Self.cost(of: img))
            return img
        }
        let session = self.session
        let task = Task<Data?, Never> {
            // 图片失败自动重试：最多 3 次、单次超时 20 秒，仍失败才显示点按重试
            for attempt in 0..<3 {
                if attempt > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(attempt) * 1_000_000_000)
                }
                if let data = await Self.download(session: session, url: url, priority: priority) {
                    return data
                }
            }
            return nil
        }
        inFlight[flightKey] = task
        guard let data = await task.value else {
            inFlight[flightKey] = nil
            return nil
        }
        inFlight[flightKey] = nil
        storeToDisk(url, data: data)
        guard let img = await Self.decodeDetached(data, maxPixelSize: maxPixelSize) else { return nil }
        memory.setObject(img, forKey: key as NSString, cost: Self.cost(of: img))
        return img
    }

    /// 后台预加载一批 URL（低优先级），已在内存/磁盘或正在下的直接跳过。
    /// 每批最多 6 张并行：以前一股脑全发出去，几十个预加载任务抢带宽，
    /// 正在看的那张反而变慢。
    func prefetch(urls: [URL], maxPixelSize: Int = 1600) async {
        var pending: [URL] = []
        for url in urls {
            let key = "\(url.absoluteString)#\(maxPixelSize)"
            if memory.object(forKey: key as NSString) != nil { continue }
            if inFlight[url.absoluteString] != nil { continue }
            if FileManager.default.fileExists(atPath: fileURL(for: url).path) { continue }
            pending.append(url)
        }
        var start = 0
        while start < pending.count {
            let chunk = Array(pending[start..<min(start + 6, pending.count)])
            await withTaskGroup(of: Void.self) { group in
                for url in chunk {
                    group.addTask {
                        _ = await self.image(for: url, maxPixelSize: maxPixelSize,
                                             priority: URLSessionTask.lowPriority)
                    }
                }
            }
            start += 6
        }
    }

    // MARK: - 下载与解码

    private static func download(session: URLSession, url: URL, priority: Float) async -> Data? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        return await withCheckedContinuation { continuation in
            let task = session.dataTask(with: request) { data, response, _ in
                guard let data,
                      let http = response as? HTTPURLResponse,
                      200..<300 ~= http.statusCode else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: data)
            }
            task.priority = priority
            task.resume()
        }
    }

    /// 按最大边长降采样解码：章节原图常有两三千像素宽，屏幕只要约 1300，
    /// 直接解原图又慢又吃内存。降采样后显示效果不变。
    private nonisolated static func decodeDetached(_ data: Data, maxPixelSize: Int) async -> UIImage? {
        await Task.detached(priority: .userInitiated) { decode(data, maxPixelSize: maxPixelSize) }.value
    }

    private nonisolated static func loadAndDecode(url: URL, directory: URL, maxPixelSize: Int) -> UIImage? {
        let hash = SHA256.hash(data: Data(url.absoluteString.utf8))
        let name = hash.map { String(format: "%02x", $0) }.joined()
        let file = directory.appendingPathComponent(name)
        guard let data = try? Data(contentsOf: file) else { return nil }
        if let values = try? file.resourceValues(forKeys: [.contentModificationDateKey]),
           let date = values.contentModificationDate,
           Date().timeIntervalSince(date) > 86400 {
            try? FileManager.default.setAttributes(
                [.modificationDate: Date()], ofItemAtPath: file.path)
        }
        return decode(data, maxPixelSize: maxPixelSize)
    }

    private nonisolated static func decode(_ data: Data, maxPixelSize: Int) -> UIImage? {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, options as CFDictionary) else {
            return UIImage(data: data)
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
            return UIImage(data: data)
        }
        return UIImage(cgImage: cg)
    }

    private static func cost(of image: UIImage) -> Int {
        guard let cg = image.cgImage else { return 1024 * 1024 }
        return cg.width * cg.height * 4
    }

    // MARK: - 磁盘

    private func fileURL(for url: URL) -> URL {
        let hash = SHA256.hash(data: Data(url.absoluteString.utf8))
        let name = hash.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name)
    }

    private func storeToDisk(_ url: URL, data: Data) {
        do {
            let file = fileURL(for: url)
            let oldSize = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            try data.write(to: file, options: .atomic)
            if diskBytes >= 0 {
                diskBytes += Int64(data.count - oldSize)
            }
            pruneIfNeeded()
        } catch {
            // 写缓存失败不影响显示，忽略。
        }
    }

    /// 磁盘超 1GB 时按修改时间从最旧的开始删，删到九成上限为止。
    /// 平时只看维护的占用估算，不扫描目录。
    private func pruneIfNeeded() {
        if diskBytes < 0 {
            diskBytes = scanDisk()
        }
        guard diskBytes > maxDiskBytes else { return }
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        var infos: [(URL, Int64, Date)] = []
        var total: Int64 = 0
        for file in files {
            guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                  let size = values.fileSize,
                  let date = values.contentModificationDate else { continue }
            total += Int64(size)
            infos.append((file, Int64(size), date))
        }
        infos.sort { $0.2 < $1.2 }
        let target = maxDiskBytes * 9 / 10
        for (file, size, _) in infos {
            if total <= target { break }
            try? fm.removeItem(at: file)
            total -= size
        }
        diskBytes = total
    }

    private func scanDisk() -> Int64 {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]) else { return 0 }
        var total: Int64 = 0
        for file in files {
            total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        return total
    }
}

// MARK: - 带缓存的图片视图

enum CachedImagePhase {
    case empty
    case success(UIImage)
    case failure
}

/// 先查缓存，有就直接显示，没有就下载并写缓存。
/// content 拿到加载状态和一个重试动作（重试会重新请求，失败结果不进缓存）。
struct CachedImage<Content: View>: View {
    var url: String
    var prefetchURLs: [String] = []
    /// 解码降采样最大边长：封面传 480，章节图默认 1600
    var maxPixelSize: Int = 1600
    @ViewBuilder var content: (CachedImagePhase, @escaping () -> Void) -> Content

    @State private var phase: CachedImagePhase = .empty
    @State private var loadedURL = ""
    @State private var retryNonce = 0
    @State private var didPrefetch = false

    var body: some View {
        content(phase) { retryNonce += 1 }
            .task(id: "\(url)-\(retryNonce)") { await load() }
            .onAppear { prefetch() }
    }

    private func load() async {
        // 同一张图重复出现（滚动回来、视图重建）时保留已显示的图，
        // 不要先闪回占位转圈再出图；换了 URL 才重置。
        if loadedURL != url {
            phase = .empty
            loadedURL = url
        }
        guard let u = URL(string: url) else {
            phase = .failure
            return
        }
        let img = await ImageCache.shared.image(for: u, maxPixelSize: maxPixelSize)
        // 视图已被复用去显示别的图/任务已取消时，旧结果别盖到新图上
        guard !Task.isCancelled, loadedURL == url else { return }
        phase = img.map(CachedImagePhase.success) ?? .failure
    }

    private func prefetch() {
        // 同一个视图只预加载一次，避免滚动时 onAppear 反复触发排队
        guard !didPrefetch, !prefetchURLs.isEmpty else { return }
        didPrefetch = true
        let urls = prefetchURLs.compactMap { URL(string: $0) }
        guard !urls.isEmpty else { return }
        Task { await ImageCache.shared.prefetch(urls: urls, maxPixelSize: maxPixelSize) }
    }
}
