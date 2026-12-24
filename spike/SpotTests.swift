import XCTest

final class SpotTests: XCTestCase {
    let board = XCUIApplication(bundleIdentifier: "com.apple.springboard"), spotlight = XCUIApplication(bundleIdentifier: "com.apple.Spotlight")

    func testSearch() {
        continueAfterFailure = true
        let app = XCUIApplication()
        app.launch()
        let state = app.staticTexts["state"]
        let done = expectation(for: NSPredicate(format: "label CONTAINS 'done'"), evaluatedWith: state)
        wait(for: [done], timeout: 180)
        print("SPOT app-label \(state.label)")
        XCUIDevice.shared.press(.home)
        sleep(3)
        for (i, q) in ["银河寻梦记", "银河", "寻梦", "银", "Galaxy", "Galaxy Dreamers", "末班列车", "雾港谜案录", "雾港", "Fogharbour", "琉璃山庄", "纸鹤", "铁皮鼓手", "蓝鲸摆渡", "Quartzmoon", "石英月港", "填充影片第1234号"].enumerated() {
            search(q, first: i == 0)
        }
    }

    private func search(_ q: String, first: Bool) {
        XCUIDevice.shared.press(.home)
        sleep(1)
        XCUIDevice.shared.press(.home)
        sleep(1)
        board.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)).press(forDuration: 0.05, thenDragTo: board.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)))
        sleep(2)
        var field: XCUIElement?
        for a in [spotlight, board] {
            for e in [a.textFields.firstMatch, a.searchFields.firstMatch] where e.waitForExistence(timeout: 3) { field = e; break }
            if field != nil { break }
        }
        guard let field else {
            print("SPOT \(q) → no field")
            if first { print("SPOT-TREE board \(String(board.debugDescription.prefix(6000)))"); print("SPOT-TREE spotlight \(String(spotlight.debugDescription.prefix(6000)))") }
            return
        }
        field.tap()
        if let old = field.value as? String, !old.isEmpty { field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: old.count)) }
        field.typeText(q)
        sleep(4)
        let host = spotlight.exists && spotlight.staticTexts.count > 0 ? spotlight : board
        let labels = host.descendants(matching: .any).allElementsBoundByIndex.prefix(400).map(\.label).filter { !$0.isEmpty }
        var seen = Set<String>()
        print("SPOT \(q) → \(labels.filter { seen.insert($0).inserted }.prefix(40).joined(separator: " ¦ ").replacingOccurrences(of: "\n", with: " "))")
        if first { print("SPOT-TREE \(String(host.debugDescription.prefix(5000)))") }
    }
}
