import CryptoKit
import Foundation
import UIKit

// MARK: - 片库上报（用户要求 2026-12-21「自动拉片 拉取重复的影片 修正自动拉片逻辑应该采用APP上报的可申请影片」）
//
// 账户服务（security.cuven.us）的自动拉片以前只看索引库自己记的「片库里有没有」，它记漏了就把片库里已经有的又拉一遍
// （线上第 2 批挑了 F1、鬼灭之刃无限城、芭蕾杀姬……都在片库里）。App 认片库按的是片库服务给的 TMDB 编号，
// 「全部影片 › 可申请」就是这么滤的：这里把 App 认出来的片库报上去，自动拉片照同一条规矩挑（电影按编号、剧集按季），
// 控制台「片库体检」也拿它查重、看剧集缺季缺集。
// · 什么时候报：登录着；这一次打开 App 片库、剧集都从服务器取到了，文件名的资料也都问完了（没有还在问的）。
//   内容变了才报，最短 1 小时一次；没变每 2 天报一次（后台只认 14 天内的）。没报成的下次载入完再看
// · 报什么：认出来的电影编号；同一部电影有几个文件的（路径、大小、规格、App 显示的是哪一份）；
//   每个剧集目录（编号、季、集数、目录名里写的集数、TMDB 的集数、路径、大小）。只有片库，不带看片记录
@MainActor
enum LibraryReport {
    private static let hashKey = "cuven_lib_report_hash_v1"
    private static let atKey = "cuven_lib_report_at_v1"
    private static var sending = false

    /// 片库、剧集、资料都齐了就看要不要报（AppModel 载入完片库资料、剧集时调）
    static func maybeSend(_ model: AppModel) {
        guard !DemoData.enabled, !sending, TokenBroker.stored() != nil,
              let body = model.libraryReportBody(),
              let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]) else { return }
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let defaults = UserDefaults.standard
        let since = Date().timeIntervalSince1970 - defaults.double(forKey: atKey)
        let same = defaults.string(forKey: hashKey) == hash
        guard since >= (same ? 2 * 86_400 : 3_600) else { return }
        sending = true
        Task {
            defer { sending = false }
            if case .success = await SecurityAPI.authed("POST", "/v1/library/report", body: data, timeout: 40) {
                UserDefaults.standard.set(hash, forKey: hashKey)
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: atKey)
            }
        }
    }

    /// 和遥测同一个设备编号（Telemetry 存的那个），后台按「账户 + 设备」各留最新一份
    static var deviceId: String {
        let d = UserDefaults.standard
        if let saved = d.string(forKey: "cuven_telemetry_device_id"), !saved.isEmpty { return saved }
        let id = UIDevice.current.identifierForVendor?.uuidString ?? UUID().uuidString
        d.set(id, forKey: "cuven_telemetry_device_id")
        return id
    }
}

extension AppModel {
    /// 这一次打开 App 片库、剧集都从服务器取到了，文件名的资料也都问完了（没有还在问的）
    var libraryComplete: Bool {
        guard libraryFetched, seriesFetched, !ownVideos.isEmpty, !ownSeries.isEmpty else { return false }
        return !ownVideos.contains(where: { metas[$0.name] == nil && !hidden.contains($0.name) })
    }

    /// 要报的片库（键名见后台 lrParse）；还没取齐：nil（等齐了再报，不报半份）。
    /// 只有片库自己的：用户自己加的服务器上有什么，一概不报
    func libraryReportBody() -> [String: Any]? {
        guard libraryComplete else { return nil }

        // 电影：同一个 TMDB 编号的文件归到一起。App 只显示规格最高的那一份（derive），别的几份就是重复的
        var groups: [Int: [Video]] = [:]
        for v in ownVideos {
            guard let m = metas[v.name], m.type != "tv", let id = m.id else { continue }
            groups[id, default: []].append(v)
        }
        let shown = Set(movies.map(\.path))
        var dups: [[String: Any]] = []
        for (id, files) in groups where files.count > 1 {
            let first = files[0]
            dups.append([
                "id": id,
                "title": reportTitle(video: first.name) ?? first.name,
                "year": metas[first.name]?.year ?? "",
                "files": files.sorted { $0.path < $1.path }.map { v -> [String: Any] in
                    let s = MediaSpec(name: v.name)
                    return ["path": v.path, "size": v.size ?? 0, "shown": shown.contains(v.path),
                            "spec": [s.resolution, s.range, s.video, s.audio].compactMap { $0 }.joined(separator: " · ")]
                }
            ])
        }
        dups.sort { ($0["id"] as? Int ?? 0) < ($1["id"] as? Int ?? 0) }

        // 剧集：一个目录一季，按剧（TMDB 编号）归到一起
        var shows: [Int: (title: String, year: String, folders: [[String: Any]])] = [:]
        var unmatched = 0
        for s in ownSeries {
            guard let id = s.tmdbId ?? seriesMetas[s.path]?.id else { unmatched += 1; continue }
            let folder: [String: Any] = ["season": s.season ?? 1, "path": s.path, "ep": s.episodes ?? 0, "total": s.total ?? 0,
                                         "declared": s.declared ?? 0, "size": s.size ?? 0, "res": s.res ?? ""]
            if shows[id] == nil { shows[id] = (reportTitle(series: s) ?? s.name, s.year ?? "", []) }
            shows[id]?.folders.append(folder)
        }
        let showList: [[String: Any]] = shows.keys.sorted().map { id in
            let s = shows[id]!
            let folders = s.folders.sorted { (($0["season"] as? Int ?? 0), ($0["path"] as? String ?? "")) < (($1["season"] as? Int ?? 0), ($1["path"] as? String ?? "")) }
            return ["id": id, "title": s.title, "year": s.year, "folders": folders]
        }

        return [
            "v": 1,
            "deviceId": LibraryReport.deviceId,
            "build": Int(SecurityAPI.buildNumber) ?? 0,
            "videos": ownVideos.count,
            "hidden": ownVideos.filter { hidden.contains($0.name) }.count,
            "unmatchedShows": unmatched,
            "movies": groups.keys.sorted(),
            "dups": dups,
            "shows": showList
        ]
    }
}
