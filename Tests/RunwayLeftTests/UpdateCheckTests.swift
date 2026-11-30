import XCTest
@testable import RunwayLeft

/// Answers from a list, offline. Counts how often it was asked.
private final class ScriptedUpdateService: UpdateService {
    var answers: [UpdateCheck.Answer]
    private(set) var asked = 0

    init(_ answers: [UpdateCheck.Answer]) {
        self.answers = answers
        super.init()
    }

    override func latest(completion: @escaping (UpdateCheck.Answer) -> Void) {
        asked += 1
        completion(answers.isEmpty ? .unreachable("offline") : answers.removeFirst())
    }
}

final class UpdateCheckTests: XCTestCase {
    // MARK: - Pure rules

    func testWhichVersionIsNewer() {
        XCTAssertTrue(UpdateCheck.newer("1.14.2", than: "1.14.1"))
        XCTAssertTrue(UpdateCheck.newer("v1.15.0", than: "1.14.9"))
        XCTAssertTrue(UpdateCheck.newer("1.10.0", than: "1.9.9"))
        XCTAssertTrue(UpdateCheck.newer("2.0.0", than: "1.99.99"))
        XCTAssertFalse(UpdateCheck.newer("1.14.1", than: "1.14.1"))
        XCTAssertFalse(UpdateCheck.newer("1.14.0", than: "1.14.1"))
        XCTAssertFalse(UpdateCheck.newer("1.9.9", than: "1.10.0"))
        // What isn't a plain version is never "newer".
        for bad in ["", "v", "1.15", "1.15.0.1", "1.15.0-rc1", "1.15.x", "9999999.0.0", "1..1", " 1.15.0", "1.15.0\n", "../../x", "１.15.0"] {
            XCTAssertFalse(UpdateCheck.newer(bad, than: "1.14.1"), bad.debugDescription)
        }
    }

    func testWhatGitHubSays() {
        func latest(_ json: String) -> String? { UpdateCheck.latest(in: Data(json.utf8)) }
        XCTAssertEqual(latest(#"{"tag_name": "v1.15.0", "draft": false, "prerelease": false}"#), "1.15.0")
        XCTAssertEqual(latest(#"{"tag_name": "1.15.0"}"#), "1.15.0")
        XCTAssertNil(latest(#"{"tag_name": "v1.15.0", "prerelease": true}"#))
        XCTAssertNil(latest(#"{"tag_name": "v1.15.0", "draft": true}"#))
        XCTAssertNil(latest(#"{"tag_name": "<b>1.15.0</b>"}"#))
        XCTAssertNil(latest(#"{"message": "Not Found"}"#))
        XCTAssertNil(latest("not json"))
        XCTAssertNil(latest(#"["v1.15.0"]"#))
    }

    func testFourHoursAfterAnAnswerADayAfterNone() {
        let now: TimeInterval = 1_000_000
        let often = UpdateCheck.often, day = UpdateCheck.day
        // Never looked, or a clock that went back: now.
        XCTAssertTrue(UpdateCheck.due(now: now, last: 0, tried: 0))
        XCTAssertTrue(UpdateCheck.due(now: now, last: 2_000_000, tried: 0))
        XCTAssertTrue(UpdateCheck.due(now: now, last: 0, tried: now + 50))
        // After an answer: four hours, also when that look was by hand (which leaves `tried` alone).
        XCTAssertFalse(UpdateCheck.due(now: now, last: now, tried: now))
        XCTAssertFalse(UpdateCheck.due(now: now, last: now - often + 1, tried: now - often + 1))
        XCTAssertTrue(UpdateCheck.due(now: now, last: now - often, tried: now - often))
        XCTAssertFalse(UpdateCheck.due(now: now, last: now - 60, tried: now - 2 * day))
        XCTAssertTrue(UpdateCheck.due(now: now, last: now - often, tried: now - 2 * day))
        // After a try without an answer: a day, whatever was known before.
        XCTAssertFalse(UpdateCheck.due(now: now, last: 0, tried: now - 10))
        XCTAssertFalse(UpdateCheck.due(now: now, last: 0, tried: now - day + 1))
        XCTAssertFalse(UpdateCheck.due(now: now, last: now - 2 * day, tried: now - often))
        XCTAssertTrue(UpdateCheck.due(now: now, last: 0, tried: now - day))
        XCTAssertTrue(UpdateCheck.due(now: now, last: now - 2 * day, tried: now - day))
    }

    func testThreeTriesWithoutAnAnswerStopIt() {
        XCTAssertTrue(UpdateCheck.afterTry(answered: false, fails: 0) == (1, false))
        XCTAssertTrue(UpdateCheck.afterTry(answered: false, fails: 1) == (2, false))
        XCTAssertTrue(UpdateCheck.afterTry(answered: false, fails: 2) == (3, true))
        XCTAssertTrue(UpdateCheck.afterTry(answered: false, fails: Int.max) == (Int.max, true))
        XCTAssertTrue(UpdateCheck.afterTry(answered: true, fails: 2) == (0, false))
    }

    func testHowToUpdate() {
        let app = "/Applications/RunwayLeft.app/Contents/MacOS/RunwayLeft"
        XCTAssertEqual(UpdateCheck.how(executablePath: app, caskInstalled: true), .brew("brew upgrade --cask runwayleft"))
        // The same place, put there from the downloaded disk image.
        XCTAssertEqual(UpdateCheck.how(executablePath: app, caskInstalled: false), .page)
        XCTAssertEqual(UpdateCheck.how(executablePath: "/opt/homebrew/Caskroom/runwayleft/1.14.1/RunwayLeft.app/Contents/MacOS/RunwayLeft", caskInstalled: false), .brew("brew upgrade --cask runwayleft"))
        // A build run from the repository, even on a Mac that has the cask.
        XCTAssertEqual(UpdateCheck.how(executablePath: "/Users/dev/runwayleft/.build/debug/RunwayLeft", caskInstalled: true), .page)
    }

    func testWhatHomebrewIsAsked() {
        XCTAssertEqual(UpdateCheck.brewSteps(UpdateCheck.brewLine), [["update"], ["upgrade", "--cask", "runwayleft"]])
        XCTAssertEqual(UpdateCheck.tail("a\n\nb\nc\n", lines: 2), "b\nc")
        XCTAssertEqual(UpdateCheck.tail("", lines: 3), "")
        XCTAssertEqual(UpdateCheck.appBundle(executablePath: "/Applications/RunwayLeft.app/Contents/MacOS/RunwayLeft"), "/Applications/RunwayLeft.app")
        XCTAssertNil(UpdateCheck.appBundle(executablePath: "/Users/dev/runwayleft/.build/debug/RunwayLeft"))
    }

    func testAnAnswerIsStoredAndOnlyALookByHandSpeaks() {
        var state = UpdateState()
        state.fails = 2
        state.paused = true
        XCTAssertNil(UpdateCheck.apply(.version("1.15.0"), byHand: false, to: &state, now: 500, current: "1.14.1"))
        XCTAssertEqual(state.latest, "1.15.0")
        XCTAssertEqual(state.last, 500)
        XCTAssertEqual(state.fails, 0)
        XCTAssertFalse(state.paused, "an answer starts the look again")

        XCTAssertEqual(UpdateCheck.apply(.version("1.15.0"), byHand: true, to: &state, now: 600, current: "1.14.1")?.text, "RunwayLeft 1.15.0 is available.")
        XCTAssertEqual(UpdateCheck.apply(.version("1.14.1"), byHand: true, to: &state, now: 700, current: "1.14.1"), .init(text: "You have the newest version."))
    }

    func testOnlyTriesByItselfThatCannotReachGitHubCountTowardsPausing() {
        var state = UpdateState()
        for expected in 1...2 {
            XCTAssertNil(UpdateCheck.apply(.unreachable("no"), byHand: false, to: &state, now: 1, current: "1.0.0"))
            XCTAssertEqual(state.fails, expected)
            XCTAssertFalse(state.paused)
        }
        // By hand it is said, and not counted.
        XCTAssertEqual(UpdateCheck.apply(.unreachable("no"), byHand: true, to: &state, now: 1, current: "1.0.0"), .init(text: "no", isProblem: true))
        XCTAssertEqual(state.fails, 2)

        XCTAssertNil(UpdateCheck.apply(.unreachable("no"), byHand: false, to: &state, now: 1, current: "1.0.0"))
        XCTAssertTrue(state.paused)

        // GitHub was reached but gave nothing to use: there is internet.
        XCTAssertNil(UpdateCheck.apply(.unusable("403"), byHand: false, to: &state, now: 1, current: "1.0.0"))
        XCTAssertEqual(state.fails, 0)
        XCTAssertFalse(state.paused)
        XCTAssertEqual(state.last, 0, "nothing was learned, so nothing counts as an answer")
    }

    func testStateSurvivesTheStoreAndDropsWhatIsNotAVersion() {
        let store = InMemorySettingsStore()
        XCTAssertEqual(UpdateState.load(from: store), UpdateState(), "on by default, nothing known")

        var state = UpdateState()
        state.checkEnabled = false
        state.latest = "1.15.0"
        state.last = 10
        state.tried = 20
        state.fails = 2
        state.paused = true
        state.skip = "1.15.0"
        state.save(to: store)
        XCTAssertEqual(UpdateState.load(from: store), state)

        store.set("<script>", forKey: "updateLatest")
        XCTAssertEqual(UpdateState.load(from: store).latest, "")
    }

    // MARK: - The manager

    private func manager(_ service: UpdateService, version: String? = "1.14.1", store: InMemorySettingsStore = InMemorySettingsStore()) -> UsageManager {
        UsageManager(defaults: store, updateService: service, appVersion: version, autoStart: false)
    }

    /// The answer lands on the next main-queue turn.
    private func settle() {
        let done = expectation(description: "main queue")
        DispatchQueue.main.async { done.fulfill() }
        wait(for: [done], timeout: 2)
    }

    func testNothingIsAskedUntilTheManagerIsStarted() {
        let service = ScriptedUpdateService([.version("9.9.9")])
        let m = manager(service)
        XCTAssertEqual(service.asked, 0)
        XCTAssertNil(m.availableUpdate)
    }

    func testATickAsksOnceAndTellsAboutANewerVersion() {
        let service = ScriptedUpdateService([.version("9.9.9"), .version("9.9.9")])
        let store = InMemorySettingsStore()
        let m = manager(service, store: store)

        m.updateTick()
        settle()
        XCTAssertEqual(service.asked, 1)
        XCTAssertEqual(m.availableUpdate, "9.9.9")
        XCTAssertEqual(m.updateToAnnounce, "9.9.9")
        XCTAssertNil(m.updateMessage, "a look by itself says nothing")
        XCTAssertEqual(store.string(forKey: "updateLatest"), "9.9.9")

        m.updateTick()
        settle()
        XCTAssertEqual(service.asked, 1, "not again within four hours")

        m.updateTick(now: Date().addingTimeInterval(UpdateCheck.often + 60))
        settle()
        XCTAssertEqual(service.asked, 2)

        m.skipAvailableUpdate()
        XCTAssertNil(m.updateToAnnounce, "the header is quiet about a skipped version")
        XCTAssertEqual(m.availableUpdate, "9.9.9", "Settings still says it")
    }

    func testThreeDaysWithoutGitHubPauseTheLookAndLookNowStartsItAgain() {
        let service = ScriptedUpdateService([])
        let m = manager(service)
        let start = Date()
        for dayIndex in 0..<5 {
            m.updateTick(now: start.addingTimeInterval(Double(dayIndex) * (UpdateCheck.day + 60)))
            settle()
        }
        XCTAssertEqual(service.asked, 3, "paused after three tries")
        XCTAssertTrue(m.updateState.paused)

        service.answers = [.version("1.14.1")]
        m.checkForUpdate(byHand: true)
        settle()
        XCTAssertFalse(m.updateState.paused)
        XCTAssertEqual(m.updateMessage, .init(text: "You have the newest version."))
        XCTAssertNil(m.availableUpdate)
    }

    func testSwitchedOffOrWithoutAVersionNothingIsAsked() {
        let service = ScriptedUpdateService([.version("9.9.9")])
        let off = manager(service)
        off.updateState.checkEnabled = false
        off.updateTick()
        settle()

        let development = manager(service, version: nil)
        development.updateTick()
        settle()
        XCTAssertEqual(service.asked, 0)
    }

    func testSwitchingTheLookOnAgainStartsCountingAgain() {
        let store = InMemorySettingsStore()
        var state = UpdateState()
        state.checkEnabled = false
        state.fails = 3
        state.paused = true
        state.tried = 99
        state.save(to: store)

        let m = manager(ScriptedUpdateService([]), store: store)
        m.updateState.checkEnabled = true
        XCTAssertFalse(m.updateState.paused)
        XCTAssertEqual(m.updateState.fails, 0)
        XCTAssertEqual(m.updateState.tried, 0)
        XCTAssertEqual(store.object(forKey: "updatePaused") as? Bool, false)
    }

    // MARK: - Homebrew, on request only

    /// `RUNWAY_REAL_BREW=1 swift test --filter UpdateCheckTests/testHomebrewRunnerAgainstTheRealBrew`
    /// runs `brew --version` through the runner: harmless, and it shows that
    /// what Homebrew says arrives and that the log file is removed. The suite
    /// never starts Homebrew otherwise.
    func testHomebrewRunnerAgainstTheRealBrew() throws {
        guard ProcessInfo.processInfo.environment["RUNWAY_REAL_BREW"] == "1" else {
            throw XCTSkip("set RUNWAY_REAL_BREW=1 to run brew --version through HomebrewRunner")
        }
        let done = expectation(description: "brew finished")
        var said = ""
        var succeeded = false
        HomebrewRunner.run(steps: [["--version"]], onOutput: { said = $0 }, onDone: { succeeded = $0; done.fulfill() })
        wait(for: [done], timeout: 60)

        XCTAssertTrue(succeeded)
        XCTAssertTrue(said.contains("brew --version"), said)
        XCTAssertTrue(said.contains("Homebrew "), said)
        let left = try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)
            .filter { $0.hasPrefix(HomebrewRunner.logPrefix) }
        XCTAssertEqual(left, [], "the log is removed when Homebrew is done")
    }
}
