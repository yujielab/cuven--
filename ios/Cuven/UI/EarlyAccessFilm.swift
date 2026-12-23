import SwiftUI
import UIKit
import WebKit

// MARK: - 早期访问的寄信动画：原样跑用户给的 HTML 里的 FolderFilm
//
// 用户要求「早期访问的信封转场严格按照原 html 的来」。原版这一段是 three.js 的 3D 场景：白色面板变成一张会弯的纸，
// 滑进硬壳信封，封盖合上，信封翻面落在灰色台面上，镜头一路跟着、有景深和颗粒，全是它自己写的着色器。照着压缩过的
// 代码用 SceneKit 重写做不到一模一样，所以直接跑原版：Resources/FolderFilm/folder-film.js 是原 HTML 里那段 <script>
// （一字未改，含 three.js r187，MIT），folder-film.html 是舞台和桥（照原版的 sendLetter：预热、开播、减弱动态时直接停在最后一帧）。
// · 一个透明的 WKWebView 一直铺在早期访问页上面（平时整页透明、不接手势、读屏不念）。四个空都填好、停一下手就预热
//   （原版的 standby：先搭场景、编着色器、测一下这台设备的速度），点确认时立刻开播。
// · 点确认：截下白色面板和下面那行字，连同它们在窗口里的位置交给网页；网页摆好和原生一模一样的替身
//   （整屏强调色、面板截图、那行字的截图）再开播，开播以后原生这边收起自己的面板。
// · 播完停在灰色台面上，底下一个和原版「Reset demo」同样式的「Back」，点了回落地页。上面一句「接着怎么做」（note）：
//   看一眼邮箱，就用刚填的密码登录（以前要先在信里点确认，2026-12-23 起不用了）。
// · 网页这边做不了（没有 WebGL2、场景出错、两秒还没开播）：退回原版的文字切换（「You’re on the list.」）。

/// 交给网页的「舞台」：几块东西在窗口里的位置（点）、截图、强调色
struct EAFilmStage: Encodable {
    struct Box: Encodable {
        let x: Double
        let y: Double
        let w: Double
        let h: Double

        init(_ r: CGRect) {
            let ok = r.minX.isFinite && r.minY.isFinite && r.width.isFinite && r.height.isFinite
            x = ok ? Double(r.minX) : 0
            y = ok ? Double(r.minY) : 0
            w = ok ? Double(r.width) : 0
            h = ok ? Double(r.height) : 0
        }
    }

    let card: Box
    let radius: Double
    /// 句子那一块（镜头对焦的地方，原版的 title）
    let sentence: Box
    /// 面板下面那行字（开播后和原版一样淡掉）
    let caption: Box
    var cardImage: String?
    var captionImage: String?
    /// 整屏的底色（CSS 颜色）：原版从它渐变到台面灰
    let accent: String
    let reduceMotion: Bool
    /// 停在台面上以后「Back」上面那句话：看一眼邮箱、用刚填的密码登录（网页那边当纯文字放进去）
    var note: String?

    /// 换到网页自己的坐标：网页铺满窗口时就是窗口坐标；不铺满时减去它在窗口里的起点
    func shifted(by d: CGPoint) -> EAFilmStage {
        guard d != .zero, d.x.isFinite, d.y.isFinite else { return self }
        return EAFilmStage(card: card.shifted(d), radius: radius, sentence: sentence.shifted(d), caption: caption.shifted(d),
                           cardImage: cardImage, captionImage: captionImage, accent: accent, reduceMotion: reduceMotion, note: note)
    }
}

extension EAFilmStage.Box {
    func shifted(_ d: CGPoint) -> Self {
        Self(CGRect(x: x - Double(d.x), y: y - Double(d.y), width: w, height: h))
    }
}

/// 铺在早期访问页上面的那张网页
@MainActor
final class EAFilm: NSObject, WKNavigationDelegate {
    let webView: WKWebView
    /// 网页那边说能播（场景代码加载了、有 WebGL2）
    private(set) var supported = false
    /// 网页载好、说过能不能播了（刚打开、交不上重新载入时还没说）
    private(set) var ready = false
    /// 网页那边的事：started / rested / failed / back
    var onEvent: (String) -> Void = { _ in }
    /// 网页刚载好、说能播：早期访问页借这个补一次预热（四个空早就填好了、那时网页还没载好，预热就落空了）
    var onReady: () -> Void = {}
    /// 寄信时网页还没载好：等它说完能不能播的人
    private var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]

    override init() {
        let web = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.backgroundColor = .clear
        web.scrollView.isScrollEnabled = false
        web.scrollView.bounces = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.isUserInteractionEnabled = false
        web.accessibilityElementsHidden = true
        webView = web
        super.init()
        web.navigationDelegate = self
        web.configuration.userContentController.add(EAFilmMessages(self), name: "film")
        load()
    }

    private func load() {
        ready = false
        guard let url = Bundle.main.url(forResource: "folder-film", withExtension: "html") else {
            // 包里没有网页（不该发生）：当作说过「不能播」，等着的人马上退回文字切换
            answer(false)
            return
        }
        webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
    }

    fileprivate func receive(_ body: Any) {
        guard let message = body as? [String: Any], let event = message["event"] as? String else { return }
        if event == "ready" {
            answer(message["supported"] as? Bool ?? false)
            if supported { onReady() }
            return
        }
        if event == "failed" { Perf.log("early access film failed: \(message["reason"] as? String ?? "?")") }
        onEvent(event)
    }

    /// 网页说了能不能播：记下来，叫醒等着的人
    private func answer(_ ok: Bool) {
        supported = ok
        ready = true
        let waiting = waiters
        waiters = [:]
        for w in waiting.values { w.resume(returning: ok) }
    }

    /// 等网页载好（最多 timeout）：回答能不能播；超时算不能播
    func whenReady(timeout: Duration) async -> Bool {
        if ready { return supported }
        let id = UUID()
        return await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            waiters[id] = c
            Task { @MainActor in
                try? await Task.sleep(for: timeout)
                self.waiters.removeValue(forKey: id)?.resume(returning: false)
            }
        }
    }

    /// 网页进程被系统收走了：重新载入（重新说一遍能不能播）
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        supported = false
        load()
    }

    /// 网页没载起来（不该发生）：当作说过「不能播」，等着的人马上退回文字切换，不干等。
    /// 重新载入时上一次没载完的那次会以「取消」结束，那不算
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loadFailed(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        loadFailed(error)
    }

    private func loadFailed(_ error: Error) {
        let e = error as NSError
        guard !(e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled) else { return }
        Perf.log("early access film load failed: \(e.domain) \(e.code)")
        answer(false)
    }

    /// 预热：搭场景、编着色器（这时还不用截图）
    func prepare(_ stage: EAFilmStage) {
        guard supported else { return }
        run("prepare", stage)
    }

    /// 开播：网页先摆好替身，再交给原版的 FolderFilm
    func play(_ stage: EAFilmStage) {
        webView.isUserInteractionEnabled = true
        webView.accessibilityElementsHidden = false
        run("play", stage)
    }

    /// 收掉：网页重新载入，回到整页透明、不接手势
    func reset() {
        supported = false
        webView.isUserInteractionEnabled = false
        webView.accessibilityElementsHidden = true
        load()
    }

    private func run(_ name: String, _ stage: EAFilmStage) {
        let local = stage.shifted(by: webView.convert(CGPoint.zero, to: nil))
        guard let data = try? JSONEncoder().encode(local), let json = String(data: data, encoding: .utf8) else {
            if name == "play" { onEvent("failed") }
            return
        }
        // 结果是 Promise 的交不回来：末尾补一个 0
        webView.evaluateJavaScript("window.cuvenFilm && window.cuvenFilm.\(name)(\(json)); 0") { [weak self] _, error in
            if error != nil, name == "play" { self?.onEvent("failed") }
        }
    }

    /// 截下窗口里的一块：只截 App 自己的窗口（键盘在别的窗口里，截不进来）；最多 2 倍，和原版贴图的精度一样
    static func snapshot(_ rect: CGRect) -> UIImage? {
        guard rect.width >= 1, rect.height >= 1, rect.minX.isFinite, rect.minY.isFinite,
              let window = FeedbackCenter.keyWindow() else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = min(2, window.windowScene?.screen.scale ?? 2)
        format.opaque = true
        return UIGraphicsImageRenderer(bounds: rect, format: format).image { _ in
            _ = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
    }

    static func jpegURL(_ image: UIImage?) -> String? {
        guard let data = image?.jpegData(compressionQuality: 0.92) else { return nil }
        return "data:image/jpeg;base64," + data.base64EncodedString()
    }

    static func pngURL(_ image: UIImage?) -> String? {
        guard let data = image?.pngData() else { return nil }
        return "data:image/png;base64," + data.base64EncodedString()
    }
}

/// 网页发来的消息转给 EAFilm（WKUserContentController 会强引用它，中间隔一层弱引用，两边不互相拽着）
@MainActor
private final class EAFilmMessages: NSObject, WKScriptMessageHandler {
    weak var owner: EAFilm?

    init(_ owner: EAFilm) {
        self.owner = owner
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        owner?.receive(message.body)
    }
}

/// 把那张网页放进 SwiftUI（铺满、透明）
struct EAFilmLayer: UIViewRepresentable {
    let film: EAFilm

    func makeUIView(context: Context) -> WKWebView { film.webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
