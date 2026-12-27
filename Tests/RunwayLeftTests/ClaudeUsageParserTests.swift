import XCTest
@testable import RunwayLeft

final class ClaudeUsageParserTests: XCTestCase {
    func testQuotaCommandKeepsPathsOutOfTheSandboxProfileAndCanRunWithoutIt() {
        let binary = "/example path/claude"
        let projects = "/example path/quoted \"directory\"/projects"
        let direct = ClaudeDataReader.quotaCommand(binary: binary, projects: projects, sandboxAvailable: false)
        XCTAssertEqual(direct.path, binary)
        XCTAssertEqual(direct.arguments.prefix(2), ["-p", "/usage"])
        let isolated = ClaudeDataReader.quotaCommand(binary: binary, projects: projects, sandboxAvailable: true)
        XCTAssertEqual(isolated.path, "/usr/bin/sandbox-exec")
        XCTAssertEqual(isolated.arguments.prefix(3), ["-D", "TRANSCRIPTS=\(projects)", "-p"])
        XCTAssertTrue(isolated.arguments[3].contains("deny file-read-data"))
        XCTAssertFalse(isolated.arguments[3].contains(projects))
        XCTAssertEqual(Array(isolated.arguments.dropFirst(4)), [binary] + direct.arguments)
    }

    func testParsesSessionAndWeeklyWindows() {
        var data = ClaudeUsageData()
        ClaudeDataReader.parseUsageText("""
        Current session: 8% used · resets 5:19pm (Europe/Amsterdam)
        Current week (all models): 17% used · resets Sep 6 at 6:59pm (Europe/Amsterdam)
        Current week (Fable): 72% used · resets Sep 6 at 6:59pm (Europe/Amsterdam)
        """, into: &data)

        XCTAssertTrue(data.hasLiveStatus)
        XCTAssertEqual(data.sessionUsedPct, 8)
        XCTAssertEqual(data.sessionReset, "5:19pm (Europe/Amsterdam)")
        XCTAssertEqual(data.weekAllModelsPct, 17)
        XCTAssertEqual(data.weekFablePct, 72)
        XCTAssertEqual(data.weekModelLabel, "Fable")
    }

    func testSessionAtZeroIsStillAWindow() {
        var data = ClaudeUsageData()
        ClaudeDataReader.parseUsageText("Current session: 0% used · resets 5:19pm", into: &data)
        XCTAssertEqual(data.sessionUsedPct, 0)
    }

    /// Plans without the five-hour cap report only the weekly lines.
    func testPlanWithoutSessionWindowLeavesSessionNil() {
        var data = ClaudeUsageData()
        ClaudeDataReader.parseUsageText("""
        You are currently using your subscription to power your Claude Code usage

        Current week (all models): 10% used · resets Nov 15 at 6pm (Europe/Amsterdam)
        Current week (Fable): 7% used · resets Nov 15 at 6pm (Europe/Amsterdam)

        What's contributing to your usage?
        Last 24h · 1351 requests · 8 sessions
        """, into: &data)

        XCTAssertTrue(data.hasLiveStatus)
        XCTAssertNil(data.sessionUsedPct)
        XCTAssertEqual(data.sessionReset, "")
        XCTAssertEqual(data.weekAllModelsPct, 10)
        XCTAssertEqual(data.weekAllModelsReset, "Nov 15 at 6pm (Europe/Amsterdam)")
        XCTAssertEqual(data.weekFablePct, 7)
        XCTAssertEqual(data.weekModelLabel, "Fable")
    }

    /// What the CLI prints for a window the server sends but never counts in.
    func testSessionLineWithoutAResetTimeIsParsedAsItIs() {
        var data = ClaudeUsageData()
        ClaudeDataReader.parseUsageText("""
        Current session: 0% used
        Current week (all models): 23% used · resets Dec 6 at 5:59pm (Europe/Amsterdam)
        """, into: &data)
        XCTAssertEqual(data.sessionUsedPct, 0)
        XCTAssertEqual(data.sessionReset, "")
    }

    func testAnIdleSessionWithoutResetOnlyCountsAfterARecentSignOfTracking() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func tracked(_ pct: Double, _ reset: String, last: Date?) -> (Bool, Bool) {
            let v = ClaudeDataReader.sessionWindowIsTracked(usedPct: pct, reset: reset, lastTracked: last, now: now)
            return (v.tracked, v.sign)
        }
        // Usage or a reset time is a sign of tracking in itself.
        XCTAssertTrue(tracked(8, "5:19pm", last: nil) == (true, true))
        XCTAssertTrue(tracked(0, "5:19pm", last: nil) == (true, true))
        XCTAssertTrue(tracked(3, "", last: nil) == (true, true))
        // 0% without a reset time: a plan without the limit, unless a sign was seen lately.
        XCTAssertTrue(tracked(0, "", last: nil) == (false, false))
        XCTAssertTrue(tracked(0, "", last: now.addingTimeInterval(-3600)) == (true, false))
        XCTAssertTrue(tracked(0, "", last: now.addingTimeInterval(-ClaudeDataReader.sessionTrackedMemory)) == (false, false))
        // A clock that went back doesn't keep the window alive.
        XCTAssertTrue(tracked(0, "", last: now.addingTimeInterval(60)) == (false, false))
    }
}
