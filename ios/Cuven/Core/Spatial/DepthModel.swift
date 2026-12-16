import CoreML
import CryptoKit
import Foundation
import Observation

// MARK: - 空间场景用的深度模型（用户要求 2026-12-16「按照 Apple 空间场景标准去做」）
//
// Apple 转好的 Depth Anything V2 Small（Core ML，Float16，输入 518 × 392 RGB，输出同尺寸的相对逆深度；Apache-2.0）。
// 约 50 MB，不打进 IPA：第一次要用时从我们自己的后端下载（security.cuven.us/v1/models/…，文件在 R2；
// Hugging Face 在有些地区打不开），按 SHA-256 核对、在设备上拼回 .mlpackage、编译成 .mlmodelc，放在
// Application Support/Models 里（不进 iCloud 备份）。之后每次直接载入编译好的那份。
// 模型在神经网络引擎上跑一帧约 30 毫秒（Apple 量的：iPhone 12 Pro Max 31 ms、iPhone 15 Pro Max 34 ms）。

@MainActor
@Observable
final class DepthModelStore {
    static let shared = DepthModelStore()

    enum State: Equatable {
        case absent
        case downloading(Double)
        case preparing
        case ready
        case failed(String)
    }

    private(set) var state: State = .absent

    nonisolated static let name = "depth-anything-v2-small-f16"
    nonisolated static let sizeLabel = "约 50 MB"

    @ObservationIgnored private var job: Task<Void, Never>?

    /// 编译好的模型（还没有：nil）
    var modelURL: URL? { state == .ready ? Self.compiledURL : nil }

    nonisolated private static var folder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Models", isDirectory: true)
    }

    nonisolated private static var compiledURL: URL { folder.appendingPathComponent("\(name).mlmodelc", isDirectory: true) }
    /// 编译、搬好以后才写：有它才算装好了（搬到一半退出不会被当成装好）
    nonisolated private static var marker: URL { folder.appendingPathComponent("\(name).ok") }

    private init() {
        let fm = FileManager.default
        if fm.fileExists(atPath: Self.marker.path), fm.fileExists(atPath: Self.compiledURL.path) {
            state = .ready
        }
    }

    func download() {
        guard job == nil else { return }
        if state == .ready { return }
        state = .downloading(0)
        job = Task { [weak self] in
            let result: String?
            do {
                try await Task.detached(priority: .userInitiated) {
                    try await DepthModelStore.install { p in
                        Task { @MainActor in DepthModelStore.shared.progressed(p) }
                    }
                }.value
                result = nil
            } catch is CancellationError {
                result = "已取消"
            } catch {
                result = (error as? DepthModelError)?.message ?? "下载没成功：\(error.localizedDescription)"
            }
            guard let self else { return }
            self.job = nil
            if let result {
                self.state = .failed(result)
                Perf.log("spatial model failed: \(result)")
            } else {
                self.state = .ready
                Perf.log("spatial model ready")
            }
        }
    }

    func cancel() {
        job?.cancel()
    }

    /// 删掉（设置里「删除深度模型」）
    func remove() {
        job?.cancel()
        job = nil
        try? FileManager.default.removeItem(at: Self.marker)
        try? FileManager.default.removeItem(at: Self.compiledURL)
        state = .absent
    }

    private func progressed(_ p: Double) {
        switch state {
        case .downloading:
            state = p >= 1 ? .preparing : .downloading(p)
        default:
            break
        }
    }

    // MARK: 下载、核对、编译（不在主线程）

    private struct Index: Decodable {
        struct File: Decodable {
            let name: String
            let path: String
            let size: Int64
            let sha256: String
            let url: String
        }
        let version: String
        let files: [File]
    }

    nonisolated private static func install(progress: @escaping @Sendable (Double) -> Void) async throws {
        guard let indexURL = URL(string: "\(SecurityAPI.base)/v1/models/\(name)") else { throw DepthModelError("地址不对") }
        var req = URLRequest(url: indexURL)
        req.timeoutInterval = 30
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw DepthModelError("服务器没给模型清单") }
        let index = try JSONDecoder().decode(Index.self, from: data)
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("cuven-depth-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        let package = work.appendingPathComponent("\(name).mlpackage", isDirectory: true)
        let total = max(1, index.files.reduce(Int64(0)) { $0 + $1.size })
        var done: Int64 = 0
        for f in index.files {
            // 路径只许在包里（清单是自己的后端给的，也不信任「..」）
            guard !f.path.contains(".."), !f.path.hasPrefix("/"),
                  let url = URL(string: f.url, relativeTo: URL(string: SecurityAPI.base)) else { throw DepthModelError("模型清单不对") }
            let dest = package.appendingPathComponent(f.path)
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            let base = done
            var attempt = 0
            while true {
                try Task.checkCancellation()
                do {
                    try await ModelFetch.get(url.absoluteURL, to: dest) { written in
                        progress(min(0.999, Double(base + written) / Double(total)))
                    }
                    break
                } catch {
                    attempt += 1
                    if error is CancellationError || attempt >= 3 { throw error }
                    try await Task.sleep(for: .seconds(Double(attempt) * 2))
                }
            }
            guard try sha256(of: dest) == f.sha256.lowercased() else { throw DepthModelError("下载的文件核对不上，请重试") }
            done += f.size
            progress(min(0.999, Double(done) / Double(total)))
        }
        progress(1)
        let compiled = try await MLModel.compileModel(at: package)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try? fm.removeItem(at: marker)
        try? fm.removeItem(at: compiledURL)
        try fm.moveItem(at: compiled, to: compiledURL)
        var dir = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        try Data(index.version.utf8).write(to: marker)
    }

    nonisolated private static func sha256(of url: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var hasher = SHA256()
        while let chunk = try h.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

struct DepthModelError: Error {
    let message: String
    init(_ m: String) { message = m }
}

/// 一个文件的下载（要进度，所以用下载任务 + 代理；下完在回调里马上搬走，临时文件回调一结束就没了）
private final class ModelFetch: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let dest: URL
    private let progress: @Sendable (Int64) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var failure: Error?
    private var lastReport: Int64 = 0

    private init(dest: URL, progress: @escaping @Sendable (Int64) -> Void) {
        self.dest = dest
        self.progress = progress
    }

    static func get(_ url: URL, to dest: URL, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let f = ModelFetch(dest: dest, progress: progress)
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        let session = URLSession(configuration: config, delegate: f, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                f.lock.lock()
                f.continuation = c
                f.lock.unlock()
                session.downloadTask(with: url).resume()
            }
        } onCancel: {
            session.invalidateAndCancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        // 大约每 256 KB 报一次，主线程不被进度刷屏
        lock.lock()
        let due = totalBytesWritten - lastReport >= 256 * 1024
        if due { lastReport = totalBytesWritten }
        lock.unlock()
        if due { progress(totalBytesWritten) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        do {
            if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
                throw DepthModelError("服务器回了 \(http.statusCode)")
            }
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: location, to: dest)
        } catch {
            lock.lock()
            failure = error
            lock.unlock()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let c = continuation
        continuation = nil
        let moved = failure
        lock.unlock()
        if let e = error ?? moved {
            c?.resume(throwing: e)
        } else {
            c?.resume()
        }
    }
}
