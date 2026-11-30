import Foundation

/// Is there a newer RunwayLeft? Asked every four hours from GitHub's public
/// list of releases; nothing is installed by itself.
///
/// Everything here is pure, so tests decide dates and answers. `UpdateService`
/// does the one request, `HomebrewRunner` the update after a click, and
/// `UsageManager` holds the state.
enum UpdateCheck {
    /// The one address that is asked. Nothing about this Mac or the version in use goes along.
    static let latestURL = URL(string: "https://api.github.com/repos/pezzking/runwayleft/releases/latest")!
    /// Where the downloads are, opened in the browser on a click.
    static let pageURL = URL(string: "https://github.com/pezzking/runwayleft/releases/latest")!
    /// What Homebrew is asked to do when it installed this copy.
    static let brewLine = "brew upgrade --cask runwayleft"
    /// Homebrew's record of the cask; the app sits in /Applications either way.
    static let caskrooms = ["/opt/homebrew/Caskroom/runwayleft", "/usr/local/Caskroom/runwayleft"]

    static let day: TimeInterval = 24 * 3600
    /// After an answer, the next look comes this long later.
    static let often: TimeInterval = 4 * 3600
    /// After this many tries in a row without an answer (a day apart), the look pauses itself.
    static let giveUp = 3

    // MARK: - Versions

    /// "1.14.2" or "v1.14.2" as numbers. Anything else isn't a version.
    static func parts(_ version: String) -> [Int]? {
        let plain = version.hasPrefix("v") ? String(version.dropFirst()) : version
        let pieces = plain.split(separator: ".", omittingEmptySubsequences: false)
        guard pieces.count == 3 else { return nil }
        var numbers: [Int] = []
        for piece in pieces {
            guard !piece.isEmpty, piece.utf8.count <= 6,
                  piece.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
                  let number = Int(piece) else { return nil }
            numbers.append(number)
        }
        return numbers
    }

    /// Whether `latest` is a later version than `mine`.
    static func newer(_ latest: String, than mine: String) -> Bool {
        guard let l = parts(latest), let m = parts(mine) else { return false }
        return m.lexicographicallyPrecedes(l)
    }

    /// The version GitHub names as the newest release: only a plain number is taken from the answer.
    static func latest(in data: Data) -> String? {
        guard let answer = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if answer["draft"] as? Bool == true || answer["prerelease"] as? Bool == true { return nil }
        guard let tag = answer["tag_name"] as? String, let p = parts(tag) else { return nil }
        return p.map(String.init).joined(separator: ".")
    }

    // MARK: - When to ask

    /// Four hours since the last answer, or a day since a try that got none
    /// (so a Mac without internet stays quiet). Times are seconds since 1970.
    static func due(now: TimeInterval, last: TimeInterval, tried: TimeInterval) -> Bool {
        // Never looked, or the clock went back: now.
        if (last <= 0 && tried <= 0) || now < last || now < tried { return true }
        return tried > last ? now - tried >= day : now - last >= often
    }

    /// After a try by itself: the tries without an answer in a row, and whether that is enough to pause.
    static func afterTry(answered: Bool, fails: Int) -> (fails: Int, stop: Bool) {
        if answered { return (0, false) }
        let n = fails == Int.max ? fails : fails + 1
        return (n, n >= giveUp)
    }

    // MARK: - Answers

    enum Answer: Equatable {
        /// GitHub named this version.
        case version(String)
        /// GitHub was reached but gave nothing to use (too many requests from this address, say).
        case unusable(String)
        /// GitHub couldn't be reached at all.
        case unreachable(String)
    }

    struct Message: Equatable {
        var text: String
        var isProblem: Bool = false
    }

    /// Takes an answer into the stored state. Returns what to say, which is
    /// only something after a look by hand: no internet is normal in many places.
    static func apply(_ answer: Answer, byHand: Bool, to state: inout UpdateState, now: TimeInterval, current: String?) -> Message? {
        switch answer {
        case .version(let version):
            state.latest = version
            state.last = now
            state.fails = 0
            state.paused = false
            guard byHand else { return nil }
            guard let current else { return Message(text: "The newest version is \(version).") }
            return newer(version, than: current)
                ? Message(text: "RunwayLeft \(version) is available.")
                : Message(text: "You have the newest version.")
        case .unusable(let why):
            // There is internet, so this doesn't count towards pausing.
            state.fails = 0
            state.paused = false
            return byHand ? Message(text: why, isProblem: true) : nil
        case .unreachable(let why):
            if byHand { return Message(text: why, isProblem: true) }
            let (fails, stop) = afterTry(answered: false, fails: state.fails)
            state.fails = fails
            if stop { state.paused = true }
            return nil
        }
    }

    // MARK: - How to update

    /// How this copy got here, which decides what "update" means.
    enum How: Equatable {
        /// Homebrew keeps it: the line to run.
        case brew(String)
        /// A download: the page with the disk image.
        case page
    }

    static func how(executablePath: String, caskInstalled: Bool) -> How {
        if executablePath.contains("/Caskroom/") || (executablePath.contains("/RunwayLeft.app/") && caskInstalled) {
            return .brew(brewLine)
        }
        return .page
    }

    /// What Homebrew is asked to do, one after the other: read its lists again
    /// (a version from today isn't in them yet), then update RunwayLeft and
    /// nothing else. Fixed words only.
    static func brewSteps(_ line: String) -> [[String]] {
        let upgrade = line.split(separator: " ").dropFirst().map(String.init)
        return [["update"], upgrade]
    }

    /// The end of a long text, from the start of a line.
    static func tail(_ text: String, lines: Int) -> String {
        let kept = text.split(whereSeparator: \.isNewline)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        return kept.suffix(lines).joined(separator: "\n")
    }

    /// The app to start again: the `.app` this program is in, if it is in one.
    static func appBundle(executablePath: String) -> String? {
        guard let range = executablePath.range(of: "/RunwayLeft.app/") else { return nil }
        return String(executablePath[..<range.lowerBound]) + "/RunwayLeft.app"
    }

    /// How far Homebrew is.
    enum BrewState: Equatable {
        case idle
        case running
        case done
        case failed
    }
}

/// What is remembered between launches about the look for a new version.
struct UpdateState: Equatable {
    /// The switch in Settings.
    var checkEnabled = true
    /// The newest version GitHub named, "" when none is known.
    var latest = ""
    /// When GitHub last answered, and when it was last asked by itself. Seconds since 1970.
    var last: TimeInterval = 0
    var tried: TimeInterval = 0
    /// Tries by itself in a row that couldn't reach GitHub.
    var fails = 0
    /// Three of those: the look waits for "Look now" or an answer.
    var paused = false
    /// A version the header no longer mentions.
    var skip = ""

    private enum Keys {
        static let checkEnabled = "updateCheck"
        static let latest = "updateLatest"
        static let last = "updateLast"
        static let tried = "updateTried"
        static let fails = "updateFails"
        static let paused = "updatePaused"
        static let skip = "updateSkip"
    }

    static func load(from store: SettingsStore) -> UpdateState {
        var state = UpdateState()
        state.checkEnabled = store.object(forKey: Keys.checkEnabled) as? Bool ?? true
        state.latest = store.string(forKey: Keys.latest) ?? ""
        state.last = store.object(forKey: Keys.last) as? Double ?? 0
        state.tried = store.object(forKey: Keys.tried) as? Double ?? 0
        state.fails = store.object(forKey: Keys.fails) as? Int ?? 0
        state.paused = store.object(forKey: Keys.paused) as? Bool ?? false
        state.skip = store.string(forKey: Keys.skip) ?? ""
        // A stored value is only ever a plain version; anything else is dropped.
        if UpdateCheck.parts(state.latest) == nil { state.latest = "" }
        return state
    }

    func save(to store: SettingsStore) {
        store.set(checkEnabled, forKey: Keys.checkEnabled)
        store.set(latest, forKey: Keys.latest)
        store.set(last, forKey: Keys.last)
        store.set(tried, forKey: Keys.tried)
        store.set(fails, forKey: Keys.fails)
        store.set(paused, forKey: Keys.paused)
        store.set(skip, forKey: Keys.skip)
    }
}
