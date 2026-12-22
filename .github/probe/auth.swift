// 临时的探针：401 的几种答法，各会发几次请求、最后交给 App 的是什么
import Foundation

class Plain: NSObject, URLSessionDataDelegate {
    let done = DispatchSemaphore(value: 0)
    var result = "", challenges = 0
    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive r: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        result += "got \((r as? HTTPURLResponse)?.statusCode ?? 0); "
        completionHandler(.allow)
    }
    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError e: Error?) {
        if let e = e as NSError? { result += "error \(e.code)" } else { result += "ok" }
        done.signal()
    }
}
class SessionLevel: Plain {
    func urlSession(_ s: URLSession, didReceive c: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        challenges += 1
        completionHandler(.performDefaultHandling, nil)
    }
}
class TaskLevel: SessionLevel {
    let answer: URLSession.AuthChallengeDisposition
    init(_ a: URLSession.AuthChallengeDisposition) { answer = a }
    func urlSession(_ s: URLSession, task: URLSessionTask, didReceive c: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        challenges += 1
        completionHandler(answer, nil)
    }
}
let base = CommandLine.arguments[1]
for path in ["basic", "digest"] {
    for header in [false, true] {
        for (name, make, storage) in [("none", { Plain() }, true), ("session", { SessionLevel() }, true), ("nostorage", { SessionLevel() }, false),
                                      ("task-default", { TaskLevel(.performDefaultHandling) }, true), ("task-reject", { TaskLevel(.rejectProtectionSpace) }, true),
                                      ("task-credential-nil", { TaskLevel(.useCredential) }, true), ("task-cancel", { TaskLevel(.cancelAuthenticationChallenge) }, true)] as [(String, () -> Plain, Bool)] {
            let d = make(), c = URLSessionConfiguration.ephemeral
            if !storage { c.urlCredentialStorage = nil }
            let s = URLSession(configuration: c, delegate: d, delegateQueue: nil)
            var r = URLRequest(url: URL(string: "\(base)/\(path)/\(name)-\(header)")!)
            if header { r.setValue("Basic d3Jvbmc6d3Jvbmc=", forHTTPHeaderField: "Authorization") }
            s.dataTask(with: r).resume()
            let late = d.done.wait(timeout: .now() + 10) == .timedOut
            print(path, "header", header, name, "|", late ? "TIMEOUT " : "", d.result, "| challenges", d.challenges)
            s.invalidateAndCancel()
        }
    }
}
