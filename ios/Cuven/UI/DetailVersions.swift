import SwiftUI

// MARK: - 放哪个版本
//
// 用户要求 2026-12-23「emby和其他库智能处理合并到影片库」：同一部片在片库、Emby、Jellyfin、WebDAV 上都有时只出一张卡，
// 各处的版本收在详情页里：头部那一行信息下面一行小字，写着现在放的是哪一份，点开按来源分组，挑别的。只有一份时不出现

struct DetailVersionMenu: View {
    struct Choice: Hashable, Identifiable {
        let path: String
        let label: String
        var id: String { path }
    }

    /// 同一处的几份
    struct Place: Hashable, Identifiable {
        let id: String
        let name: String
        let choices: [Choice]
    }

    let groups: [Place]
    let current: String
    let pick: (String) -> Void

    var body: some View {
        let now = groups.lazy.compactMap { g in g.choices.first { $0.path == current }.map { (g, $0) } }.first
        // 几处都有的先说在哪儿；都在一处的只说规格
        let title = [groups.count > 1 ? now?.0.name : nil, now?.1.label].compactMap { $0 }.joined(separator: " · ")
        Menu {
            ForEach(groups) { g in
                Section(g.name) {
                    ForEach(g.choices) { c in
                        Toggle(c.label, isOn: Binding(get: { c.path == current }, set: { _ in if c.path != current { pick(c.path) } }))
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(title)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.up.chevron.down")
                    .imageScale(.small)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(DSInk.secondary)
            // 点得到的高度够 44（F74），版面上收回去（和剧集的季菜单同一个做法）
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .hoverEffect(.highlight)
        .padding(.vertical, -12)
        .accessibilityLabel(L("选择版本"))
        .accessibilityValue(title)
        .accessibilityIdentifier("version-menu")
    }

    /// 这条路径在哪儿（用户要求 2026-12-23）：片库是 Cuven Max，用户服务器上的是 Cuven Max Cloud。
    /// list：一起列出来的几条。里面有几台服务器的，后面加上各自的名字，不然分不开；朋友分享来的写是谁分享的
    static func source(of path: String, among list: [String]) -> String {
        guard let id = ExternalPath.server(of: path) else { return "Cuven Max" }
        let server = ExternalStore.shared.server(id), own = server?.name
        // 「文件」里的文件夹不在哪朵云上：直接写它的名字
        if server?.kind == .folder, let own { return own }
        guard own == nil || Set(list.compactMap { ExternalPath.server(of: $0) }).count > 1, let name = own ?? ExternalGifts.shared.name(id) else { return "Cuven Max Cloud" }
        return "Cuven Max Cloud · " + name
    }

    /// 按来源分组：片库在前，服务器按加的先后；一处有几份的，规格高的在前
    static func groups(_ list: [Video]) -> [Place] {
        let order = [""] + ExternalStore.shared.servers.map(\.id) + ExternalGifts.shared.shelves.map(\.server.id)
        let by = Dictionary(grouping: list) { ExternalPath.server(of: $0.path) ?? "" }, paths = list.map(\.path)
        return by.sorted { (order.firstIndex(of: $0.key) ?? .max) < (order.firstIndex(of: $1.key) ?? .max) }.map { id, files in
            let sorted = files.sorted { AppModel.higherSpec($0, than: $1) }
            return Place(id: id, name: source(of: files[0].path, among: paths), choices: zip(sorted, labels(sorted)).map { Choice(path: $0.path, label: $1) })
        }
    }

    /// 一份叫什么：「4K · 杜比视界」。写出来一样的再加上音轨，还一样就加上大小
    static func labels(_ files: [Video]) -> [String] {
        let specs = files.map { MediaSpec(name: $0.name, size: $0.size) }
        let short = specs.map { s in [s.resolution, s.range.map { L10n.t($0) }, s.isStereo ? "3D" : nil].compactMap { $0 }.joined(separator: " · ") }
        let long = zip(short, specs).map { t, s in [t.isEmpty ? nil : t, s.audio.map { L10n.t($0) }].compactMap { $0 }.joined(separator: " · ") }
        func alone(_ t: String, _ all: [String]) -> Bool { !t.isEmpty && all.filter { $0 == t }.count == 1 }
        return files.indices.map { i in
            if alone(short[i], short) { return short[i] }
            if alone(long[i], long) { return long[i] }
            let all = [long[i].isEmpty ? specs[i].container : long[i], specs[i].size].compactMap { $0 }.joined(separator: " · ")
            return all.isEmpty ? L("标准版本") : all
        }
    }
}
