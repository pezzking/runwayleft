import AppKit
import Foundation

/// The look for a newer version: when it runs, what it stores, and the
/// Homebrew update after a click. The rules are in `UpdateCheck`.
extension UsageManager {
    /// The version of this bundle, nil outside it (swift run, xctest).
    static var bundleVersion: String? {
        guard Bundle.main.bundleIdentifier?.hasPrefix("dev.runwayleft") == true else { return nil }
        return Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
    }

    /// From where this copy runs and whether Homebrew has a record of it.
    static func detectUpdateHow() -> UpdateCheck.How {
        let path = Bundle.main.executablePath ?? ""
        let cask = UpdateCheck.caskrooms.contains { path in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
        }
        return UpdateCheck.how(executablePath: path, caskInstalled: cask)
    }

    /// The newer version to tell about, if one is known and the look is switched on.
    var availableUpdate: String? {
        guard updateState.checkEnabled, let current = appVersion,
              UpdateCheck.newer(updateState.latest, than: current) else { return nil }
        return updateState.latest
    }

    /// The same, unless the person asked not to be reminded of this version. For the header.
    var updateToAnnounce: String? {
        availableUpdate.flatMap { $0 == updateState.skip ? nil : $0 }
    }

    /// Asks when it is time. Called at launch and from its own slow timer, never by the Refresh button.
    func updateTick(now: Date = Date()) {
        guard updateState.checkEnabled, !updateState.paused, appVersion != nil, !isCheckingForUpdate else { return }
        guard UpdateCheck.due(now: now.timeIntervalSince1970, last: updateState.last, tried: updateState.tried) else { return }
        checkForUpdate(byHand: false, now: now)
    }

    func checkForUpdate(byHand: Bool, now: Date = Date()) {
        guard !isCheckingForUpdate else { return }
        isCheckingForUpdate = true
        updateMessage = nil
        if !byHand {
            updateState.tried = now.timeIntervalSince1970
        }
        updateService.latest { [weak self] answer in
            DispatchQueue.main.async {
                guard let self else { return }
                var state = self.updateState
                let message = UpdateCheck.apply(answer, byHand: byHand, to: &state, now: Date().timeIntervalSince1970, current: self.appVersion)
                self.updateState = state
                self.updateMessage = message
                self.isCheckingForUpdate = false
            }
        }
    }

    /// "Check for Updates…" in the menu: looks at once and shows the answer in Settings.
    func checkForUpdateFromMenu() {
        checkForUpdate(byHand: true)
        showUpdatesInSettings()
    }

    func showUpdatesInSettings() {
        selectedTab = .settings
        updatesFocusRequest += 1
    }

    func skipAvailableUpdate() {
        if let version = availableUpdate {
            updateState.skip = version
        }
    }

    /// Starts Homebrew, after a click.
    func startHomebrewUpdate() {
        guard brewState != .running, case .brew(let line) = updateHow else { return }
        brewState = .running
        brewOutput = ""
        HomebrewRunner.run(
            steps: UpdateCheck.brewSteps(line),
            onOutput: { [weak self] text in self?.brewOutput = text },
            onDone: { [weak self] ok in self?.brewState = ok ? .done : .failed }
        )
    }

    /// Starts RunwayLeft again (the newly installed one) and closes this one.
    /// Homebrew normally does this itself; the button is for when it didn't.
    func restartApp() {
        guard let bundle = UpdateCheck.appBundle(executablePath: Bundle.main.executablePath ?? "") else {
            updateMessage = UpdateCheck.Message(text: "RunwayLeft couldn't be started again. Quit it and open it yourself.", isProblem: true)
            return
        }
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        open.arguments = ["-n", bundle]
        do {
            try open.run()
            NSApp.terminate(nil)
        } catch {
            updateMessage = UpdateCheck.Message(text: "RunwayLeft couldn't be started again: \(error.localizedDescription). Quit it and open it yourself.", isProblem: true)
        }
    }
}
