import Foundation
import Translation

// MARK: - 在线字幕只有英文的片子：本机翻成简体中文，传回服务器，所有设备都有「简体中文-(翻译)」
//
// 用户：「在其他没有Apple ai的设备上没有自动从api拉取字幕？」——《捕风追影》在 OpenSubtitles 上只有英文。
// 有 Apple 智能的设备，系统播放器自己会多出「简体中文（已翻译）」；别的设备只有英文。
// 这里用 Apple 的翻译框架在本机翻（不需要 Apple 智能，不花服务器的钱），翻好传给服务器（Stream v25.13 的 /api/subs/tr）；
// 之后不管哪台设备，播放列表里都多一条「简体中文-(翻译)」，片子没有自带中文时默认打开它。
// · 什么时候：打开详情页、开始播放时各叫一次 kick（后台做，不挡任何东西）。服务器还在找在线字幕（wait）就 15 秒后再问一次
// · 英文、简体中文的语言包已经装好才翻（没装不弹窗、不下载，下次再看）；同一部片同一时间只翻一次
// · 翻好传上去了、或者服务器说不用翻：本机记 7 天，不再问
enum SubsTranslate {
    /// 详情页、开始播放时叫：后台去看这部片要不要翻、要就翻好传上去
    static func kick(path: String) {
        Task { @MainActor in Runner.start(path) }
    }

    @MainActor
    private enum Runner {
        static var running: Set<String> = []

        static func start(_ path: String) {
            guard !DemoData.enabled, !path.isEmpty, !running.contains(path), !Done.has(path) else { return }
            running.insert(path)
            Task { @MainActor in
                defer { running.remove(path) }
                var outcome = await attempt(path)
                if outcome == .wait {
                    try? await Task.sleep(for: .seconds(15))
                    outcome = await attempt(path)
                }
                if outcome == .settled { Done.mark(path) }
            }
        }

        enum Outcome { case settled, wait, later }

        static func attempt(_ path: String) async -> Outcome {
            guard let r = try? await APIClient.shared.subsTrNeed(path: path) else { return .later }
            if r.need != 1 { return r.wait == 1 ? .wait : .settled }
            guard let from = r.from, let lines = r.lines, !lines.isEmpty else { return .later }
            let en = Locale.Language(identifier: "en"), zh = Locale.Language(identifier: "zh-Hans")
            // 语言包没装：不弹窗、不下载（这一部下次再看）
            guard await LanguageAvailability().status(from: en, to: zh) == .installed else { return .later }
            guard let out = await translate(lines, from: en, to: zh) else { return .later }
            do {
                try await APIClient.shared.subsTrPost(path: path, from: from, lines: out)
                Perf.log("subs-tr: translated \(lines.count) lines")
                return .settled
            } catch let APIError.http(code, _) {
                // 409：服务器上的在线字幕换过了，下次重新取原文；5xx：下次再传；别的（条数、内容不对）就算了
                return code == 409 || code >= 500 ? .later : .settled
            } catch {
                return .later
            }
        }

        /// 整份翻：去掉标签、换行接成一句；一样的句子只翻一次；200 句一批。出错就算了（nil）
        static func translate(_ lines: [String], from: Locale.Language, to: Locale.Language) async -> [String]? {
            let plain = lines.map(clean)
            var order: [String] = []
            var index: [String: Int] = [:]
            for s in plain where !s.isEmpty && index[s] == nil {
                index[s] = order.count
                order.append(s)
            }
            guard !order.isEmpty else { return nil }
            let session = TranslationSession(installedSource: from, target: to)
            var done = [String](repeating: "", count: order.count)
            var i = 0
            while i < order.count {
                let j = min(i + 200, order.count)
                let requests = (i..<j).map { TranslationSession.Request(sourceText: order[$0], clientIdentifier: String($0)) }
                guard let responses = try? await session.translations(from: requests) else { return nil }
                for r in responses {
                    if let id = r.clientIdentifier, let k = Int(id), k < done.count { done[k] = r.targetText }
                }
                i = j
            }
            return plain.map { s in s.isEmpty ? "" : index[s].map { done[$0] } ?? "" }
        }

        static func clean(_ s: String) -> String {
            s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .replacingOccurrences(of: "\\{\\\\[^}]*\\}", with: "", options: .regularExpression)
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// 翻好传上去了 / 服务器说不用翻的片子（路径 → 记下的时间），7 天内不再问，最多记 2000 部
    private enum Done {
        static let key = "subs-tr.v1"
        static let ttl: Double = 7 * 86_400
        static let cap = 2000

        static func has(_ path: String) -> Bool {
            guard let d = UserDefaults.standard.dictionary(forKey: key) as? [String: Double], let t = d[path] else { return false }
            return Date().timeIntervalSince1970 - t < ttl
        }

        static func mark(_ path: String) {
            var d = (UserDefaults.standard.dictionary(forKey: key) as? [String: Double]) ?? [:]
            d[path] = Date().timeIntervalSince1970
            if d.count > cap {
                for k in d.sorted(by: { $0.value < $1.value }).prefix(d.count - cap).map(\.key) { d.removeValue(forKey: k) }
            }
            UserDefaults.standard.set(d, forKey: key)
        }
    }
}
