import SwiftUI

// MARK: - 服务协议（全文）
//
// 和官网 www.cuven.us/policies/terms 一字不差（用户要求 2026-12-26：登录后的同意页改成和官网的服务协议一致）。
// 全文在 Resources/Terms.json，由 tools/terms/terms.py 从官网那一页抄来，中英各一份。别在那个文件里改字：改官网，再抄一次。
// 协议换了一版：重抄，把 PrivacyGate.terms 换成新的日期、version 也换一个新的，每个人会再看一次、再勾一次。
// 放在两处：登录后的同意页（PrivacyGate.swift）点开看，「我的 › 登录与安全」里随时再看。

/// 官网。英文界面的人打开英文那一页
enum CuvenSite {
    static var root: String { "https://www.cuven.us" + (L10n.isEnglish ? "/en" : "") }
}

struct Agreement: Decodable {
    /// 一段话里的一截：字、是不是粗体、点了去哪儿
    struct Run: Decodable {
        var t: String
        var b: Bool?
        var a: String?
    }

    struct Item: Decodable {
        var name: String
        var text: [[Run]]
        /// 退款那张表：[情形, 提出时间, 退还金额]
        var rows: [[String]]?
    }

    struct Part: Decodable, Identifiable {
        var id: String
        var title: String
        var items: [Item]
    }

    struct Edition: Decodable {
        var date: String
        var parts: [Part]
    }

    /// 哪一版：生效的日期，和 PrivacyGate.terms 是同一个
    var v: String
    var zh: Edition
    var en: Edition

    static let whole: Agreement? = Bundle.main.url(forResource: "Terms", withExtension: "json")
        .flatMap { try? Data(contentsOf: $0) }
        .flatMap { try? JSONDecoder().decode(Agreement.self, from: $0) }
}

struct TermsNotice: View {
    /// 字号跟着系统的「文字大小」走，和同意页、隐私说明一样最多放到 1.6 倍
    @ScaledMetric(relativeTo: .body) private var textScale: CGFloat = 100
    private var ts: CGFloat { min(1.6, max(0.85, textScale / 100)) }

    var body: some View {
        let edition = L10n.isEnglish ? Agreement.whole?.en : Agreement.whole?.zh
        // 七千字：滑到哪里画到哪里，打开时不顿
        LazyVStack(alignment: .leading, spacing: 0) {
            if let edition {
                Text(edition.date)
                    .font(.system(size: 13 * ts))
                    .foregroundStyle(PrivacyGateView.text2)
                    .padding(.top, 4)
                ForEach(edition.parts) { part in
                    Text(part.title)
                        .font(.system(size: 20 * ts, weight: .semibold))
                        .tracking(-0.36)
                        .foregroundStyle(.white)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 40)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(part.items.indices, id: \.self) { i in
                        item(part.items[i])
                    }
                }
            }
            paragraph(latest)
                .padding(.top, 40)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func item(_ it: Agreement.Item) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(it.name)
                .font(.system(size: 15 * ts, weight: .medium))
                .foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            if let rows = it.rows { table(rows).padding(.top, 12) }
            ForEach(it.text.indices, id: \.self) { i in
                paragraph(said(it.text[i]))
                    .padding(.top, i == 0 ? (it.rows == nil ? 4 : 12) : 10)
            }
        }
        .padding(.top, 24)
    }

    /// 退款那张表：窄屏放不下三列，左边写情形、底下写什么时候提，右边写退多少
    private func table(_ rows: [[String]]) -> some View {
        VStack(spacing: 0) {
            ForEach(rows.indices, id: \.self) { i in
                let r = rows[i]
                HStack(alignment: .firstTextBaseline, spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(r[0])
                            .font(.system(size: 14.5 * ts))
                            .foregroundStyle(.white)
                        if r[1] != "—" {
                            Text(r[1])
                                .font(.system(size: 12.5 * ts))
                                .foregroundStyle(PrivacyGateView.text2)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // 字长的自己换行，不去挤左边
                    Text(r[2])
                        .font(.system(size: 14.5 * ts))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 116 * ts, alignment: .trailing)
                }
                .padding(.vertical, 12)
                .padding(.horizontal, 16)
                .overlay(alignment: .top) {
                    if i > 0 { Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1).padding(.leading, 16) }
                }
                .accessibilityElement(children: .combine)
            }
        }
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func said(_ runs: [Agreement.Run]) -> AttributedString {
        runs.reduce(into: AttributedString()) { out, r in
            var s = AttributedString(r.t)
            if r.b == true {
                s.font = .system(size: 14.5 * ts, weight: .medium)
                s.foregroundColor = .white
            }
            if let to = r.a { s.link = URL(string: to) }
            out += s
        }
    }

    /// 装着旧版 App 的人，也看得到最新的那一份
    private var latest: AttributedString {
        var a = AttributedString(L("最新的版本，见 www.cuven.us/policies/terms。"))
        if let r = a.range(of: "www.cuven.us/policies/terms") { a[r].link = URL(string: CuvenSite.root + "/policies/terms") }
        return a
    }

    /// 正文：和隐私说明同一套（14.5 号、行高 1.64、65% 白）
    private func paragraph(_ t: AttributedString) -> some View {
        Text(t)
            .font(.system(size: 14.5 * ts))
            .lineSpacing(14.5 * 0.64 - 5)
            .foregroundStyle(PrivacyGateView.text2)
            .fixedSize(horizontal: false, vertical: true)
    }
}
