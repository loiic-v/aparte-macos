import AparteCore
import AppKit
import Foundation

let version = "0.2.0"
let usage = """
aparte \(version): pause media while a dictation app listens, resume afterwards.

Usage:
  aparte run          Run the agent (what the LaunchAgent starts)
  aparte status       Print detection state, matching processes and Now Playing
  aparte cycle [s]    Pause everything now, wait s seconds (default 5), resume
  aparte version
Config: \(Config.defaultURL.path)
"""

func loadConfig() -> Config {
    do { return try Config.load() } catch {
        Log.write("invalid config at \(Config.defaultURL.path): \(error); using defaults")
        return Config()
    }
}

func makeSources(_ config: Config) -> [MediaSource] {
    var sources: [MediaSource] = []
    if config.spotify { sources.append(PlayerSource(name: "spotify", bundleID: "com.spotify.client")) }
    if config.music { sources.append(PlayerSource(name: "music", bundleID: "com.apple.Music")) }
    if config.chrome && config.nowPlaying {
        sources.append(NowPlayingSource(path: config.mediaControlPath, installedAppBrowsers: config.chromeBundleIDs))
    }
    if config.chrome { sources += config.chromeBundleIDs.map { ChromeSource(bundleID: $0) } }
    // Last, so it can skip apps the direct sources already paused.
    if config.nowPlaying {
        sources.append(NowPlayingSource(path: config.mediaControlPath, noResumeBundleIDs: config.chromeBundleIDs))
    }
    return sources
}

func makeController(_ config: Config, resume: Bool? = nil, delay: Double? = nil) -> Controller {
    Controller(sources: makeSources(config), resume: resume ?? config.resume,
               resumeDelay: delay ?? config.resumeDelay, scheduler: DispatchScheduler(), log: Log.write)
}

let args = CommandLine.arguments.dropFirst()
let config = loadConfig()

switch args.first ?? "run" {
case "run":
    // No Dock icon or menu bar; the main run loop serves CoreAudio callbacks and AppleScript.
    NSApplication.shared.setActivationPolicy(.prohibited)
    let controller = makeController(config)
    let matcher = BundleMatcher(config.dictationBundleIDs)
    let monitor = AudioMonitor(matcher: matcher) { active in
        Log.write("dictation \(active ? "started" : "stopped")")
        controller.dictationChanged(active: active)
    }
    Log.write("aparte \(version) watching \(config.dictationBundleIDs.joined(separator: ", ")); resume=\(config.resume) delay=\(config.resumeDelay)s")
    monitor.start()
    var scripted: [String] = []
    if config.spotify { scripted.append("com.spotify.client") }
    if config.music { scripted.append("com.apple.Music") }
    if config.chrome { scripted += config.chromeBundleIDs }
    scripted.forEach(AutomationPermission.request)
    NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main
    ) { note in
        let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        if let id = app?.bundleIdentifier, scripted.contains(id) { AutomationPermission.request(id) }
    }
    signal(SIGTERM) { _ in exit(0) }
    RunLoop.main.run()

case "status":
    let matcher = BundleMatcher(config.dictationBundleIDs)
    let processes = AudioMonitor.processes()
    let device = AudioMonitor.defaultInputDevice()
    print("default input device \(device): running somewhere = \(AudioMonitor.isRunningSomewhere(device))")
    print("dictating = \(Detection.isDictating(processes, matcher: matcher))")
    for p in processes where p.isRunningInput || matcher.matches(p.bundleID) {
        print("  pid \(p.pid) \(p.bundleID ?? "?") input=\(p.isRunningInput)\(matcher.matches(p.bundleID) ? " [dictation app]" : "")")
    }
    for bundleID in config.chromeBundleIDs {
        let all = instances(of: bundleID)
        let user = BrowserInstances.user(all)
        for c in all {
            print("\(bundleID) pid \(c.pid)\(c.pid == user?.pid ? " [scripted]" : c.isSeparateProfile ? " [skipped: --user-data-dir]" : "")")
        }
    }
    let np = NowPlayingSource(path: config.mediaControlPath).current()
    print("now playing: \(np.map { "\($0.bundleIdentifier ?? "?") playing=\($0.playing ?? false)" } ?? "nothing")")

case "cycle":
    let seconds = args.dropFirst().first.flatMap(Double.init) ?? 5
    let controller = makeController(config, resume: true, delay: seconds)
    controller.dictationChanged(active: true)
    controller.dictationChanged(active: false)
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds + 0.5) { exit(0) }
    RunLoop.main.run()

case "js":
    // Prints the injected JavaScript, for debugging in DevTools.
    print(args.dropFirst().first == "resume" ? ChromeScripts.resumeJS : ChromeScripts.pauseJS)

case "version", "--version":
    print(version)

default:
    print(usage)
    exit(args.first == "help" || args.first == "--help" ? 0 : 64)
}
