import Foundation

/// Asks GitHub which RunwayLeft release is the newest. One GET to a fixed
/// address, no redirects followed, nothing about this Mac in the request.
/// Tests subclass it and answer offline.
class UpdateService {
    static let shared = UpdateService()

    private let session: URLSession
    private let refuseRedirects = RefuseRedirects()

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 15
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        // No version in it: GitHub only needs a name.
        config.httpAdditionalHeaders = ["Accept": "application/vnd.github+json", "User-Agent": "RunwayLeft"]
        session = URLSession(configuration: config, delegate: refuseRedirects, delegateQueue: nil)
    }

    /// Answers on a background queue.
    func latest(completion: @escaping (UpdateCheck.Answer) -> Void) {
        var request = URLRequest(url: UpdateCheck.latestURL)
        request.httpMethod = "GET"
        session.dataTask(with: request) { data, response, error in
            guard error == nil, let http = response as? HTTPURLResponse else {
                completion(.unreachable("GitHub can't be reached from this Mac."))
                return
            }
            guard http.statusCode == 200 else {
                completion(.unusable("GitHub answered \(http.statusCode)."))
                return
            }
            guard let data, data.count <= 1024 * 1024 else {
                completion(.unusable("GitHub's answer couldn't be read."))
                return
            }
            if let version = UpdateCheck.latest(in: data) {
                completion(.version(version))
            } else {
                completion(.unusable("GitHub's answer names no version."))
            }
        }.resume()
    }

    private final class RefuseRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}

/// One run of Homebrew after a click: `brew update`, then the upgrade of
/// RunwayLeft and nothing else.
///
/// What Homebrew says goes to a file, not to a pipe: the cask closes this app
/// halfway through the upgrade and reopens the new one, and Homebrew must not
/// stop when its reader goes away.
final class HomebrewRunner {
    static let logPrefix = "runwayleft-homebrew-"

    static func findBrew() -> String? {
        ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Logs of earlier runs: the app was closed by the upgrade before it could remove its own.
    static func removeStaleLogs() {
        let dir = FileManager.default.temporaryDirectory
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        for name in names where name.hasPrefix(logPrefix) && name.hasSuffix(".log") {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    /// `onOutput` gets the end of what Homebrew has said so far, `onDone`
    /// whether the upgrade itself succeeded. Both are called on the main queue.
    static func run(steps: [[String]], onOutput: @escaping (String) -> Void, onDone: @escaping (Bool) -> Void) {
        let finish: (String?, Bool) -> Void = { text, ok in
            DispatchQueue.main.async {
                if let text { onOutput(text) }
                onDone(ok)
            }
        }
        guard let brew = findBrew() else {
            finish("Homebrew (brew) wasn't found on this Mac.", false)
            return
        }
        let log = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(logPrefix)\(ProcessInfo.processInfo.processIdentifier).log")
        guard FileManager.default.createFile(atPath: log.path, contents: nil),
              let file = try? FileHandle(forWritingTo: log) else {
            finish("A file for what Homebrew says couldn't be made.", false)
            return
        }

        DispatchQueue.global(qos: .utility).async {
            func say(_ line: String) {
                file.seekToEndOfFile()
                file.write(Data((line + "\n").utf8))
            }
            func show() {
                // Only the end is kept, whatever is in it.
                let bytes = (try? Data(contentsOf: log)) ?? Data()
                let text = String(decoding: bytes.suffix(20_000), as: UTF8.self)
                let shown = UpdateCheck.tail(text, lines: 12)
                DispatchQueue.main.async { onOutput(shown) }
            }

            var environment = ProcessInfo.processInfo.environment
            environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
            environment["HOMEBREW_NO_ENV_HINTS"] = "1"
            environment["HOMEBREW_NO_COLOR"] = "1"
            environment["NONINTERACTIVE"] = "1"

            var ok = true
            for (index, arguments) in steps.enumerated() {
                say("brew " + arguments.joined(separator: " "))
                let process = Process()
                process.executableURL = URL(fileURLWithPath: brew)
                process.arguments = arguments
                process.environment = environment
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = file
                process.standardError = file
                do {
                    try process.run()
                } catch {
                    say("Homebrew couldn't be started: \(error.localizedDescription)")
                    ok = false
                    break
                }
                while process.isRunning {
                    show()
                    Thread.sleep(forTimeInterval: 0.4)
                }
                let succeeded = process.terminationStatus == 0
                // Reading the lists again fails when any one source can't be
                // reached; RunwayLeft's may be fine, so only the upgrade decides.
                if !succeeded && index < steps.count - 1 {
                    say("Homebrew couldn't read all of its lists again; trying the update anyway.")
                } else if !succeeded {
                    ok = false
                }
            }
            show()
            try? file.close()
            try? FileManager.default.removeItem(at: log)
            DispatchQueue.main.async { onDone(ok) }
        }
    }
}
