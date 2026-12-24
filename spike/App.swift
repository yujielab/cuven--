import CoreSpotlight
import SwiftUI
import UniformTypeIdentifiers

// 一次性的试验：系统搜索里找不找得到。试完就删

@main struct SpotApp: App { var body: some Scene { WindowGroup { Look() } } }

struct Look: View {
    @State private var text = "wait"
    var body: some View {
        Text(text).font(.caption2).accessibilityIdentifier("state").task { text = await run() }
    }

    static func count() async -> String {
        await withCheckedContinuation { c in
            var ids: [String] = []
            let ctx = CSSearchQueryContext()
            ctx.fetchAttributes = ["title"]
            let q = CSSearchQuery(queryString: "domainIdentifier == \"titles\"", queryContext: ctx)
            q.foundItemsHandler = { ids += $0.map(\.uniqueIdentifier) }
            q.completionHandler = { e in c.resume(returning: "\(ids.count)\(e.map { " err \($0)" } ?? "")") }
            q.start()
        }
    }

    private func item(_ id: String, _ title: String, _ type: UTType, names: [String] = [], text: String = "", future: Bool = true, displayName: Bool = true) -> CSSearchableItem {
        let a = CSSearchableItemAttributeSet(contentType: type)
        a.title = title
        if displayName { a.displayName = title }
        if !names.isEmpty { a.alternateNames = names; a.keywords = names }
        a.contentDescription = "2024 · " + text
        let i = CSSearchableItem(uniqueIdentifier: id, domainIdentifier: "titles", attributeSet: a)
        if future { i.expirationDate = .distantFuture }
        return i
    }

    private func run() async -> String {
        let index = CSSearchableIndex.default()
        var out = ["avail \(CSSearchableIndex.isIndexingAvailable())", "before \(await Self.count())"]
        if !ProcessInfo.processInfo.arguments.contains("-look") {
            do { try await index.deleteSearchableItems(withDomainIdentifiers: ["titles"]); out.append("wiped") } catch { out.append("wipe \(error)") }
            var list = [
                item("cuven://movie/1?p=a1", "银河寻梦记", .movie, names: ["Galaxy Dreamers"], text: "少年登上末班列车"),
                item("cuven://series/0?p=b1", "雾港谜案录", .content, names: ["Fogharbour Files"], text: "旧码头的灯塔熄灭"),
                item("cuven://movie/2?p=a2", "琉璃山庄夜话", .movie, names: ["Glasshill Nights"], text: "雨夜来客", future: false),
                item("cuven://movie/3?p=a3", "纸鹤信使传", .text, names: ["Papercrane Courier"], text: "寄往远方"),
                item("cuven://movie/4?p=a4", "铁皮鼓手团", .item, names: ["Tindrummer Crew"], text: "巡回演出"),
                item("cuven://movie/5?p=a5", "蓝鲸摆渡人", .movie, names: ["Bluewhale Ferryman"], text: "海上邮局", displayName: false),
                item("cuven://movie/6?p=a6", "Quartzmoon Harbor", .movie, names: ["石英月港"], text: "A quiet harbor town"),
            ]
            // 和真的一样多：两千部里也找得到
            for n in 0..<1500 { list.append(item("cuven://movie/\(1000 + n)?p=f\(n)", "填充影片第\(n)号", .movie, names: ["Filler \(n)"], text: "填充")) }
            for i in stride(from: 0, to: list.count, by: 100) {
                do { try await index.indexSearchableItems(Array(list[i..<min(i + 100, list.count)])) } catch { out.append("put@\(i) \(error)") }
            }
            out.append("put \(list.count)")
        }
        for s in [0, 1, 3, 6] { try? await Task.sleep(for: .seconds(s)); out.append("now \(await Self.count())") }
        out.append("done")
        let line = out.joined(separator: " | ")
        print("SPOT app \(line)")
        return line
    }
}
