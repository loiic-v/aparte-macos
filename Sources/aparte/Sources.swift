import AparteCore
import AppKit
import Carbon
import Foundation
import OSAKit

enum Log {
    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = .current
        return f
    }()

    static func write(_ message: String) {
        FileHandle.standardError.write(Data("\(formatter.string(from: Date())) \(message)\n".utf8))
    }
}

/// Runs AppleScript in-process so the Automation permission is attributed to Aparté itself.
/// Must be called on the main thread.
enum AppleScript {
    private static var cache: [String: NSAppleScript] = [:]

    enum Result { case ok(String), error(String) }

    /// `cache: false` for scripts built from tab IDs, which change all the time: caching them
    /// would grow the cache for as long as the agent runs.
    static func run(_ source: String, cache useCache: Bool = true) -> Result {
        let script = cache[source] ?? {
            let s = NSAppleScript(source: source)!
            if useCache { cache[source] = s }
            return s
        }()
        var error: NSDictionary?
        let output = script.executeAndReturnError(&error)
        if let error {
            let message = error[NSAppleScript.errorMessage] as? String ?? "unknown error"
            let number = error[NSAppleScript.errorNumber] as? Int ?? 0
            if number == -1743 {
                return .error("Automation permission denied (System Settings > Privacy & Security > Automation > aparte)")
            }
            return .error("\(message) (\(number))")
        }
        return .ok(output.stringValue ?? "")
    }
}

/// Runs AppleScript with every Apple Event it sends retargeted to one process. AppleScript
/// addresses apps by bundle ID, which is ambiguous when 2 instances of an app run (an agent's
/// Chrome next to the user's). Must be called on the main thread.
enum TargetedAppleScript {
    private static let component = {
        let instance = OSALanguageInstance(language: OSALanguage(forName: "AppleScript")!)
        // Keep the instance alive: the component belongs to it.
        retained = instance
        return instance.componentInstance
    }()
    private static var retained: OSALanguageInstance?
    private static var compiled: [String: OSAID] = [:]

    /// The target PID travels in the refcon, so the C callback captures nothing.
    private static let send: OSASendUPP = { event, reply, mode, _, timeout, _, _, refcon in
        guard let event else { return OSErr(paramErr) }
        var pid = pid_t(Int(bitPattern: refcon))
        var copy = AEDesc()
        var target = AEDesc()
        defer { AEDisposeDesc(&copy); AEDisposeDesc(&target) }
        guard AEDuplicateDesc(event, &copy) == noErr,
              AECreateDesc(DescType(typeKernelProcessID), &pid, MemoryLayout<pid_t>.size, &target) == noErr,
              AEPutAttributeDesc(&copy, keyAddressAttr, &target) == noErr else { return OSErr(paramErr) }
        // Apple Event timeouts use ticks (60 per second). A stalled renderer can
        // otherwise hold the main thread for Chrome's default of 2 minutes.
        let limit = 15
        let ticks = timeout > 0 ? min(Int(timeout), limit) : limit
        return OSErr(AESendMessage(&copy, reply, mode, ticks))
    }

    static func run(_ source: String, pid: pid_t, cache useCache: Bool = true) -> AppleScript.Result {
        let ci = component
        var script = compiled[source] ?? OSAID(kOSANullScript)
        if script == OSAID(kOSANullScript) {
            var desc = AEDesc()
            defer { AEDisposeDesc(&desc) }
            let bytes = Array(source.utf8)
            AECreateDesc(DescType(typeUTF8Text), bytes, bytes.count, &desc)
            guard OSACompile(ci, &desc, Int32(kOSAModeNull), &script) == noErr else {
                return .error("could not compile AppleScript: \(errorText())")
            }
            if useCache { compiled[source] = script }
        }
        defer { if !useCache { OSADispose(ci, script) } }
        OSASetSendProc(ci, send, UnsafeMutableRawPointer(bitPattern: Int(pid))!)
        defer { OSASetSendProc(ci, nil, nil) }
        var result = OSAID(kOSANullScript)
        let status = OSAExecute(ci, script, OSAID(kOSANullScript), Int32(kOSAModeNull), &result)
        guard status == noErr else {
            var number = AEDesc()
            defer { AEDisposeDesc(&number) }
            var code: Int32 = 0
            if OSAScriptError(ci, OSType(kOSAErrorNumber), DescType(typeSInt32), &number) == noErr {
                AEGetDescData(&number, &code, MemoryLayout<Int32>.size)
            }
            if code == -1743 {
                return .error("Automation permission denied (System Settings > Privacy & Security > Automation > aparte)")
            }
            return .error("\(errorText()) (\(code))")
        }
        defer { OSADispose(ci, result) }
        var out = AEDesc()
        defer { AEDisposeDesc(&out) }
        guard result != OSAID(kOSANullScript),
              OSACoerceToDesc(ci, result, DescType(typeUTF8Text), Int32(kOSAModeNull), &out) == noErr else { return .ok("") }
        return .ok(text(&out))
    }

    private static func errorText() -> String {
        let ci = component
        var desc = AEDesc()
        defer { AEDisposeDesc(&desc) }
        guard OSAScriptError(ci, OSType(kOSAErrorMessage), DescType(typeUTF8Text), &desc) == noErr else { return "unknown error" }
        return text(&desc)
    }

    private static func text(_ desc: inout AEDesc) -> String {
        let size = AEGetDescDataSize(&desc)
        var bytes = [UInt8](repeating: 0, count: size)
        AEGetDescData(&desc, &bytes, size)
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// Every running instance of an app, with its command-line arguments.
func instances(of bundleID: String) -> [BrowserInstances.Candidate] {
    NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).map {
        BrowserInstances.Candidate(pid: $0.processIdentifier, arguments: arguments(of: $0.processIdentifier),
                                   launchDate: $0.launchDate)
    }
}

/// A process's argv through `KERN_PROCARGS2`: argc, the executable path, padding, then argv.
func arguments(of pid: pid_t) -> [String] {
    var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
    var size = 0
    guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }
    var buffer = [UInt8](repeating: 0, count: size)
    guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return [] }
    let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
    var i = MemoryLayout<Int32>.size
    while i < size, buffer[i] != 0 { i += 1 }  // executable path
    while i < size, buffer[i] == 0 { i += 1 }  // padding
    var args: [String] = []
    while args.count < argc, i < size {
        let start = i
        while i < size, buffer[i] != 0 { i += 1 }
        args.append(String(decoding: buffer[start..<i], as: UTF8.self))
        i += 1
    }
    return args
}

func isRunning(_ bundleID: String) -> Bool {
    !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
}

/// Spotify or Music. Never launches the app: it is only scripted when already running.
final class PlayerSource: MediaSource {
    let name: String
    let bundleIDs: [String]
    private var bundleID: String { bundleIDs[0] }

    init(name: String, bundleID: String) {
        self.name = name
        self.bundleIDs = [bundleID]
    }

    func pause(context: PauseContext) -> PauseOutcome {
        guard isRunning(bundleID) else { return .notRunning }
        switch AppleScript.run(PlayerScripts.pauseScript(bundleID: bundleID)) {
        case .ok(let r): return r == "paused" ? .paused(token: bundleID) : .idle
        case .error(let e): return .failed(e)
        }
    }

    func resume(token: String) {
        guard isRunning(bundleID) else { return }
        if case .error(let e) = AppleScript.run(PlayerScripts.resumeScript(bundleID: bundleID)) {
            Log.write("\(name) resume failed: \(e)")
        }
    }
}

/// Every tab of every window of a Chromium browser, through `execute javascript`.
final class ChromeSource: MediaSource {
    let name: String
    let bundleIDs: [String]
    private var bundleID: String { bundleIDs[0] }
    /// Tabs that had media during the last scan; the next scan pauses them first.
    private var mediaTabs: Set<String> = []
    private var slowTabs: Set<String> = []

    init(bundleID: String) {
        self.name = bundleID
        self.bundleIDs = [bundleID]
    }

    /// The user's instance. Instances started with `--user-data-dir` (agents, test tools) are
    /// skipped: they have their own profiles and settings, and are not where the user watches.
    private func userPID() -> pid_t? {
        let all = instances(of: bundleID)
        guard let user = BrowserInstances.user(all) else {
            if !all.isEmpty { Log.write("\(name): skipping \(all.count) instances started with --user-data-dir; no user instance") }
            return nil
        }
        if all.count > 1 {
            Log.write("\(name): \(all.count) instances; scripting pid \(user.pid), skipping those started with --user-data-dir")
        }
        return user.pid
    }

    func pause(context: PauseContext) -> PauseOutcome {
        guard let pid = userPID() else { return .notRunning }
        let tabs: [(ref: ChromeScripts.TabRef, url: String)]
        switch TargetedAppleScript.run(ChromeScripts.listTabsScript(bundleID: bundleID), pid: pid) {
        case .error(let e): return .failed(e)
        case .ok(let output): tabs = ChromeScripts.parseTabList(output)
        }
        guard !tabs.isEmpty else { return .idle }
        let prioritized = ChromeScripts.prioritize(tabs.map(\.ref), first: mediaTabs)
        let ordered = prioritized.filter { !slowTabs.contains($0.token) } + prioritized.filter { slowTabs.contains($0.token) }
        let urls = Dictionary(tabs.map { ($0.ref.token, $0.url) }, uniquingKeysWith: { a, _ in a })
        let session = UUID()
        var output = ""
        var timeouts = 0
        scan: for ref in ordered {
            // An Apple Event can still be delivered after its sender times out.
            let script = ChromeScripts.pauseScript(bundleID: bundleID, tabs: [ref], session: session,
                                                  expiresAt: Date().addingTimeInterval(0.25))
            switch TargetedAppleScript.run(script, pid: pid, cache: false) {
            case .error(let error):
                Log.write("\(name) scan stopped: \(error)")
                break scan
            case .ok(let row):
                output += row + "\n"
                if row.hasPrefix("TIMEOUT\t") {
                    timeouts += 1
                    if timeouts == 2 { break scan }
                }
            }
        }
        let result = ChromeScripts.parsePauseOutput(ChromeScripts.withURLs(output, urls))
        slowTabs = Set(result.timedOutTabs)
        mediaTabs = Set(result.mediaTabRefs)
        if result.javaScriptDisabled {
            return .failed("JavaScript from Apple Events is off. In Chrome: View > Developer > Allow JavaScript from Apple Events (Chrome said: \(result.errors.first ?? ""))")
        }
        if result.javaScriptRefusals > 0 {
            Log.write("\(name): \(result.javaScriptRefusals) tabs refused JavaScript; turn on View > Developer > Allow JavaScript from Apple Events in each Chrome profile")
        }
        for e in result.errors where !(e.contains("JavaScript") && e.contains("Apple")) { Log.write("\(name) tab error: \(e)") }
        if !result.unexpected.isEmpty {
            Log.write("\(name): \(result.unexpected.count) tabs returned an unexpected result, e.g. \(result.unexpected.prefix(3).map { String($0.prefix(80)) })")
        }
        Log.write("\(name): \(result.tabsScanned) tabs scanned, \(result.tabIDs.count) paused, \(result.tabsWithoutResult) without a JavaScript result; tabs with media (paused:media:playing): \(result.mediaTabs.isEmpty ? "none" : result.mediaTabs.joined(separator: ", "))")
        let refs = result.tabIDs + result.timedOutTabs
        guard !refs.isEmpty else { return .idle }
        let token = session.uuidString + "/" + refs.joined(separator: ",")
        return result.tabIDs.isEmpty ? .unconfirmed(token: token) : .paused(token: token)
    }

    func resume(token: String) {
        guard let pid = userPID() else { return }
        let parts = token.split(separator: "/", maxSplits: 1)
        let session = parts.count == 2 ? UUID(uuidString: String(parts[0])) : nil
        let tabs = (parts.last ?? "").split(separator: ",").map(String.init)
        switch TargetedAppleScript.run(ChromeScripts.resumeScript(bundleID: bundleID, tabIDs: tabs, session: session), pid: pid, cache: false) {
        case .error(let e):
            Log.write("\(name) resume failed: \(e)")
        case .ok(let out):
            let lines = out.split(whereSeparator: \.isNewline).joined(separator: "; ")
            Log.write("\(name) resume (played:marked): \(lines.isEmpty ? "tab not found" : lines)")
            // Check a second later that the media really plays: play() can be rejected or undone by the page.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [name, bundleID] in
                if case .ok(let check) = TargetedAppleScript.run(ChromeScripts.resumeScript(bundleID: bundleID, tabIDs: tabs, verify: true), pid: pid, cache: false) {
                    Log.write("\(name) after resume: \(check.split(whereSeparator: \.isNewline).joined(separator: "; "))")
                }
            }
        }
    }
}

/// Any other app, through Now Playing via media-control (MediaRemote is closed to third parties
/// since macOS 15.4; media-control goes through a system-entitled adapter).
final class NowPlayingSource: MediaSource {
    let name: String
    let resumesThroughNowPlaying = true
    private(set) var bundleIDs: [String] = []
    private let installedAppBrowsers: [String]?
    private let path: String?
    private let noResume: BundleMatcher

    init(path: String?, noResumeBundleIDs: [String] = [], installedAppBrowsers: [String]? = nil) {
        self.installedAppBrowsers = installedAppBrowsers
        self.name = installedAppBrowsers == nil ? "now-playing" : "browser-app"
        // Exact: Chrome's own media session is imprecise, but an installed Chrome app (a PWA such
        // as Twitch.app) has its own Now Playing session, and page JavaScript cannot reach it.
        self.noResume = BundleMatcher(noResumeBundleIDs, exact: true)
        self.path = path ?? ["/opt/homebrew/bin/media-control", "/usr/local/bin/media-control"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func current() -> NowPlayingInfo? {
        guard let output = run(["get"]) else { return nil }
        return NowPlayingInfo.parse(output)
    }

    func pause(context: PauseContext) -> PauseOutcome {
        guard path != nil else { return .failed("media-control not found (brew install media-control)") }
        guard let info = current() else { return .idle }
        if let browsers = installedAppBrowsers,
           !NowPlayingInfo.isInstalledBrowserApp(info.bundleIdentifier, browsers: browsers) { return .idle }
        guard info.shouldPause(handled: BundleMatcher(context.handledBundleIDs, exact: true)),
              let bundle = info.bundleIdentifier else { return .idle }
        guard run(["pause"]) != nil else { return .failed("media-control pause failed") }
        bundleIDs = [bundle]
        return .paused(token: bundle)
    }

    func resume(token: String) {
        if noResume.matches(token) {
            Log.write("now-playing: not resuming \(token), its play command would restart every paused video; turn on Chrome's Allow JavaScript from Apple Events for precise resume")
            return
        }
        guard let info = current(), info.shouldResume(pausedBundleID: token) else {
            Log.write("now-playing: \(token) no longer owns Now Playing or is playing; not resuming")
            return
        }
        _ = run(["play"])
    }

    private func run(_ args: [String]) -> String? {
        guard let path else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        // Drain stdout off-thread so a large payload cannot fill the pipe and stall the child.
        var data = Data()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            data = pipe.fileHandleForReading.readDataToEndOfFile()
            done.signal()
        }
        if done.wait(timeout: .now() + 3) == .timedOut {
            process.terminate()
            Log.write("media-control \(args.joined(separator: " ")) timed out")
            return nil
        }
        process.waitUntilExit()
        return process.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil
    }
}

/// Asks macOS for the Automation permission up front, so the prompt appears at startup or when
/// the app launches instead of in the middle of a dictation. Only for running apps: never launches.
enum AutomationPermission {
    static func request(_ bundleID: String) {
        guard isRunning(bundleID) else { return }
        DispatchQueue.global().async {
            var target = AEAddressDesc()
            let bytes = Array(bundleID.utf8)
            guard AECreateDesc(DescType(typeApplicationBundleID), bytes, bytes.count, &target) == noErr else { return }
            defer { AEDisposeDesc(&target) }
            // Blocks until the user answers the prompt, hence the background queue.
            let status = AEDeterminePermissionToAutomateTarget(&target, AEEventClass(typeWildCard), AEEventID(typeWildCard), true)
            let state: String
            switch status {
            case noErr: state = "granted"
            case OSStatus(errAEEventNotPermitted): state = "denied (System Settings > Privacy & Security > Automation > aparte)"
            default: state = "unknown (\(status))"
            }
            DispatchQueue.main.async { Log.write("automation permission for \(bundleID): \(state)") }
        }
    }
}
