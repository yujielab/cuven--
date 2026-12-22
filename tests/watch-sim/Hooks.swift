
// —— 以下是模拟用的（接在引擎文件后面，才看得到里面的私有状态）——
extension WatchParty {
    var simInfo: String {
        "phase=\(phase) planning=\(planning) want=\(wantPlaying) misses=\(misses) aim=\(String(format: "%.2f", aim)) startLat=\(String(format: "%.3f", startLat)) seekEst=\(String(format: "%.3f", seekEst)) offsetErr=\(String(format: "%.1f", clock.offset - FakeServer.shared.clockOffset))ms sync=\(mySync.map(String.init) ?? "nil") localBuffering=\(localBuffering)"
    }
    var simOffsetError: Double { clock.offset - FakeServer.shared.clockOffset }
    var simMisses: Int { misses }
    var simStartLat: Double { startLat }
    var simPlanning: Bool { planning }
    var simConnected: Bool { connected }
    var simSocket: FakeSocket? { socket }
    var simLast: LastRoom? { lastRoom }
    var simLoosened: Bool { loosened }
    func simSetInside() { if lastRoom == nil { lastRoom = LastRoom(code: "ROOM", path: "/m/film.mkv", seriesPath: nil, uid: "me-u", me: "me", joined: Date(), inside: true) }; lastRoom?.inside = true }
    var simHeld: Bool { systemHeld }
    var simAttached: String? { attachedPath }
}
