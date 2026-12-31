import AparteCore
import XCTest
import JavaScriptCore

final class FakeSource: MediaSource {
    let name: String
    let bundleIDs: [String]
    var resumesThroughNowPlaying = false
    var outcome: PauseOutcome
    var contexts: [PauseContext] = []
    var resumed: [String] = []
    var events: (String) -> Void = { _ in }

    init(_ name: String, bundleIDs: [String] = [], outcome: PauseOutcome = .idle) {
        self.name = name; self.bundleIDs = bundleIDs; self.outcome = outcome
    }

    func pause(context: PauseContext) -> PauseOutcome {
        contexts.append(context)
        events("pause \(name)")
        return outcome
    }
    func resume(token: String) { resumed.append(token); events("resume \(name)") }
}

final class ManualScheduler: Scheduler {
    final class Task: Cancellable {
        let work: () -> Void
        var cancelled = false
        init(_ work: @escaping () -> Void) { self.work = work }
        func cancel() { cancelled = true }
    }
    var tasks: [Task] = []
    var delays: [Double] = []

    func schedule(after seconds: Double, _ work: @escaping () -> Void) -> Cancellable {
        delays.append(seconds)
        let t = Task(work); tasks.append(t); return t
    }

    func fire() { let pending = tasks; tasks = []; pending.filter { !$0.cancelled }.forEach { $0.work() } }
}

final class ControllerTests: XCTestCase {
    var scheduler: ManualScheduler!
    override func setUp() { scheduler = ManualScheduler() }

    func controller(_ sources: [MediaSource], resume: Bool = true) -> Controller {
        Controller(sources: sources, resume: resume, resumeDelay: 0.8, scheduler: scheduler)
    }

    func testPausesOnlyPlayingAndResumesOnlyThoseAfterDebounce() {
        let spotify = FakeSource("spotify", outcome: .paused(token: "s"))
        let music = FakeSource("music", outcome: .idle)
        let chrome = FakeSource("chrome", outcome: .paused(token: "12,34"))
        let c = controller([spotify, music, chrome])

        c.dictationChanged(active: true)
        XCTAssertEqual(c.paused, [PausedEntry(source: "spotify", token: "s"), PausedEntry(source: "chrome", token: "12,34")])

        c.dictationChanged(active: false)
        XCTAssertEqual(c.phase, .pendingResume)
        XCTAssertTrue(spotify.resumed.isEmpty, "must wait for the debounce")
        XCTAssertEqual(scheduler.delays, [0.8])

        scheduler.fire()
        XCTAssertEqual(spotify.resumed, ["s"])
        XCTAssertEqual(chrome.resumed, ["12,34"])
        XCTAssertTrue(music.resumed.isEmpty)
        XCTAssertEqual(c.phase, .idle)
        XCTAssertTrue(c.paused.isEmpty)
    }

    func testMicBlipWithinDebounceDoesNotResumeOrRepause() {
        let spotify = FakeSource("spotify", outcome: .paused(token: "s"))
        let c = controller([spotify])
        c.dictationChanged(active: true)
        c.dictationChanged(active: false)
        c.dictationChanged(active: true)
        scheduler.fire()
        XCTAssertTrue(spotify.resumed.isEmpty)
        XCTAssertEqual(spotify.contexts.count, 1, "no second pause pass within the same session")
        XCTAssertEqual(c.phase, .dictating)

        c.dictationChanged(active: false)
        scheduler.fire()
        XCTAssertEqual(spotify.resumed, ["s"])
    }

    func testResumeDisabledLeavesMediaPausedAndResetsState() {
        let spotify = FakeSource("spotify", outcome: .paused(token: "s"))
        let c = controller([spotify], resume: false)
        c.dictationChanged(active: true)
        c.dictationChanged(active: false)
        scheduler.fire()
        XCTAssertTrue(spotify.resumed.isEmpty)
        XCTAssertTrue(scheduler.delays.isEmpty)
        XCTAssertEqual(c.phase, .idle)
        XCTAssertTrue(c.paused.isEmpty)
    }

    func testDuplicateNotificationsAreIgnored() {
        let spotify = FakeSource("spotify", outcome: .paused(token: "s"))
        let c = controller([spotify])
        c.dictationChanged(active: false)
        XCTAssertEqual(c.phase, .idle)
        c.dictationChanged(active: true)
        c.dictationChanged(active: true)
        XCTAssertEqual(spotify.contexts.count, 1)
        c.dictationChanged(active: false)
        c.dictationChanged(active: false)
        XCTAssertEqual(scheduler.delays.count, 1)
    }

    func testNextSessionDoesNotResumeEarlierSessionMedia() {
        let spotify = FakeSource("spotify", outcome: .paused(token: "s"))
        let c = controller([spotify])
        c.dictationChanged(active: true); c.dictationChanged(active: false); scheduler.fire()
        spotify.outcome = .idle // the user did not restart Spotify
        c.dictationChanged(active: true); c.dictationChanged(active: false); scheduler.fire()
        XCTAssertEqual(spotify.resumed, ["s"])
    }

    func testOnlySourcesThatPausedSomethingAreSkippedByNowPlaying() {
        let spotify = FakeSource("spotify", bundleIDs: ["com.spotify.client"], outcome: .notRunning)
        let music = FakeSource("music", bundleIDs: ["com.apple.Music"], outcome: .paused(token: "m"))
        let chrome = FakeSource("chrome", bundleIDs: ["com.google.Chrome"], outcome: .idle)
        let edge = FakeSource("edge", bundleIDs: ["com.microsoft.edgemac"], outcome: .failed("JS off"))
        let nowPlaying = FakeSource("now-playing", outcome: .idle)
        let c = controller([spotify, music, chrome, edge, nowPlaying])
        c.dictationChanged(active: true)
        XCTAssertEqual(nowPlaying.contexts.last?.handledBundleIDs, ["com.apple.Music"],
                       "Chrome found nothing through JavaScript, so Now Playing may still pause it")
    }

    func testMicClosingDuringBrowserScanResumesRecordedMedia() {
        let chrome = FakeSource("chrome", bundleIDs: ["com.google.Chrome"], outcome: .unconfirmed(token: "tab"))
        let fallback = FakeSource("now-playing", outcome: .paused(token: "app"))
        let c = controller([chrome, fallback])
        chrome.events = { event in
            guard event == "pause chrome" else { return }
            c.dictationChanged(active: false)
            self.scheduler.fire()
        }
        c.dictationChanged(active: true)
        XCTAssertEqual(fallback.contexts.last?.handledBundleIDs, [])
        scheduler.fire()
        XCTAssertEqual(chrome.resumed, ["tab"])
        XCTAssertEqual(fallback.resumed, ["app"])
        XCTAssertEqual(c.phase, .idle)
    }

    func testInstalledBrowserAppResumesWhileItStillOwnsNowPlaying() {
        let youtube = FakeSource("browser-app", outcome: .paused(token: "youtube"))
        youtube.resumesThroughNowPlaying = true
        let chrome = FakeSource("chrome", outcome: .paused(token: "tab"))
        let c = controller([youtube, chrome])
        c.dictationChanged(active: true)
        var order: [String] = []
        youtube.events = { order.append($0) }
        chrome.events = { order.append($0) }
        c.dictationChanged(active: false)
        scheduler.fire()
        XCTAssertEqual(order, ["resume browser-app", "resume chrome"])
    }

    func testResumesInReverseOrder() {
        var order: [String] = []
        let a = FakeSource("a", outcome: .paused(token: "1"))
        let b = FakeSource("b", outcome: .paused(token: "2"))
        let c = controller([a, b])
        c.dictationChanged(active: true)
        a.events = { order.append($0) }; b.events = { order.append($0) }
        c.dictationChanged(active: false); scheduler.fire()
        XCTAssertEqual(order, ["resume b", "resume a"])
    }
}

final class MatchingTests: XCTestCase {
    let matcher = BundleMatcher(["now.typeless.desktop"])

    func testMatchesExactAndHelperButNotLookalikes() {
        XCTAssertTrue(matcher.matches("now.typeless.desktop"))
        XCTAssertTrue(matcher.matches("now.typeless.desktop.helper"))
        XCTAssertFalse(matcher.matches("now.typeless.desktopx"))
        XCTAssertFalse(matcher.matches("com.google.Chrome"))
        XCTAssertFalse(matcher.matches(nil))
        XCTAssertFalse(matcher.matches(""))
    }

    func testExactMatcherSeparatesInstalledChromeApps() {
        let m = BundleMatcher(["com.google.Chrome"], exact: true)
        XCTAssertTrue(m.matches("com.google.Chrome"))
        XCTAssertFalse(m.matches("com.google.Chrome.app.comkdlimbkhemidbbpchhepidbmjpnhh"))
        XCTAssertTrue(BundleMatcher(["com.google.Chrome"]).matches("com.google.Chrome.app.x"), "prefix matching stays the default")
        let pwa = NowPlayingInfo(bundleIdentifier: "com.google.Chrome.app.x", playing: false)
        XCTAssertTrue(pwa.shouldResume(pausedBundleID: "com.google.Chrome.app.x", imprecise: m))
        XCTAssertTrue(NowPlayingInfo(bundleIdentifier: "com.google.Chrome.app.x", playing: true)
            .shouldPause(handled: BundleMatcher(["com.google.Chrome"], exact: true)), "a paused Chrome tab does not hide a playing Chrome app")
    }

    func testOnlyDictationAppCapturingCounts() {
        let idle = [AudioProcess(pid: 1, bundleID: "now.typeless.desktop.helper", isRunningInput: false),
                    AudioProcess(pid: 2, bundleID: "us.zoom.xos", isRunningInput: true),
                    AudioProcess(pid: 3, bundleID: "com.google.Chrome.helper", isRunningInput: true)]
        XCTAssertFalse(Detection.isDictating(idle, matcher: matcher), "a Meet or Zoom call must not trigger")
        var dictating = idle
        dictating[0].isRunningInput = true
        XCTAssertTrue(Detection.isDictating(dictating, matcher: matcher))
    }
}

final class NowPlayingTests: XCTestCase {
    func testParse() {
        let json = #"{"bundleIdentifier":"com.google.Chrome","playing":true,"title":"x","playbackRate":1}"#
        XCTAssertEqual(NowPlayingInfo.parse(json), NowPlayingInfo(bundleIdentifier: "com.google.Chrome", playing: true))
        XCTAssertNil(NowPlayingInfo.parse("null\n"))
        XCTAssertNil(NowPlayingInfo.parse(""))
    }

    func testPausesOnlyUnhandledPlayingApps() {
        let handled = BundleMatcher(["com.spotify.client", "com.google.Chrome"])
        XCTAssertTrue(NowPlayingInfo(bundleIdentifier: "com.apple.podcasts", playing: true).shouldPause(handled: handled))
        XCTAssertFalse(NowPlayingInfo(bundleIdentifier: "com.apple.podcasts", playing: false).shouldPause(handled: handled))
        XCTAssertFalse(NowPlayingInfo(bundleIdentifier: "com.spotify.client", playing: true).shouldPause(handled: handled))
        XCTAssertFalse(NowPlayingInfo(bundleIdentifier: nil, playing: true).shouldPause(handled: handled))
    }

    func testResumesOnlyTheSamePausedApp() {
        XCTAssertTrue(NowPlayingInfo(bundleIdentifier: "com.apple.podcasts", playing: false).shouldResume(pausedBundleID: "com.apple.podcasts"))
        XCTAssertFalse(NowPlayingInfo(bundleIdentifier: "com.apple.podcasts", playing: true).shouldResume(pausedBundleID: "com.apple.podcasts"))
        XCTAssertFalse(NowPlayingInfo(bundleIdentifier: "tv.plex", playing: false).shouldResume(pausedBundleID: "com.apple.podcasts"))
        XCTAssertFalse(NowPlayingInfo(bundleIdentifier: "com.google.Chrome", playing: false)
            .shouldResume(pausedBundleID: "com.google.Chrome", imprecise: BundleMatcher(["com.google.Chrome"])),
            "Chrome's play restarts every paused video, not only the one Aparté paused")
    }
}

final class ScriptTests: XCTestCase {
    func testJavaScriptEmbedsInAppleScriptStringLiteral() {
        for js in [ChromeScripts.pauseJS, ChromeScripts.resumeJS, ChromeScripts.verifyJS] {
            XCTAssertFalse(js.contains("\""))
            XCTAssertFalse(js.contains("\\"))
            XCTAssertFalse(js.contains("\n"))
        }
    }

    func testLateBrowserCommandsOnlyAffectMediaFromTheirDictation() throws {
        let js = try XCTUnwrap(JSContext())
        js.evaluateScript("""
            var m = { paused:false, ended:false, volume:1, mark:null,
                pause(){this.paused=true}, play(){this.paused=false},
                setAttribute(k,v){if(k==='data-aparte-paused')this.mark=v},
                removeAttribute(){this.mark=null} }
            var document = { querySelectorAll(q){
                return q==='video,audio' || (m.mark && (q==='[data-aparte-paused]' ||
                    q==='[data-aparte-paused='+m.mark+']')) ? [m] : [];
            } }
            """)
        let previous = UUID(), current = UUID()
        js.evaluateScript(ChromeScripts.pauseJS(session: previous, expiresAt: .distantPast))
        XCTAssertFalse(js.evaluateScript("m.paused").toBool())
        js.evaluateScript(ChromeScripts.pauseJS(session: current, expiresAt: .distantFuture))
        js.evaluateScript(ChromeScripts.resumeJS(session: previous))
        XCTAssertTrue(js.evaluateScript("m.paused").toBool())
        js.evaluateScript(ChromeScripts.resumeJS(session: current))
        XCTAssertFalse(js.evaluateScript("m.paused").toBool())
        XCTAssertNil(js.exception)
    }

    func testParsePauseOutput() {
        let out = "1:123\t2:2:2\thttps://www.youtube.com/watch?v=x\nERR\tsome tab crashed\n2:456\t1:1:1\thttps://twitch.tv/a\n2:789\t0:1:0\thttps://example.com/\n2:790\t0:0:0\thttps://news.site/\nSTATS\t9\t3\n"
        let r = ChromeScripts.parsePauseOutput(out)
        XCTAssertEqual(r.tabIDs, ["1:123", "2:456"])
        XCTAssertEqual(r.mediaTabs, ["www.youtube.com 2:2:2", "twitch.tv 1:1:1", "example.com 0:1:0"])
        XCTAssertEqual(r.tabsScanned, 9)
        XCTAssertEqual(ChromeScripts.parsePauseOutput("5\t\thttps://a.b/\n").unexpected, [""])
        XCTAssertEqual(r.tabsWithoutResult, 3)
        XCTAssertEqual(r.errors, ["some tab crashed"])
        XCTAssertFalse(r.javaScriptDisabled)
        XCTAssertTrue(ChromeScripts.parsePauseOutput(
            "ERR\tExecuting JavaScript through AppleScript is turned off. To turn it on, from the menu bar, go to View > Developer > Allow JavaScript from Apple Events.\n"
        ).javaScriptDisabled)
        XCTAssertTrue(ChromeScripts.parsePauseOutput(
            "ERR\tL'exécution de JavaScript via AppleScript est désactivée.\n"
        ).javaScriptDisabled)
        let partial = ChromeScripts.parsePauseOutput("TIMEOUT\t1:99\nSTATS\t1\t0\n2:42\t1:1:1\nSTATS\t1\t0")
        XCTAssertEqual(partial.timedOutTabs, ["1:99"])
        XCTAssertEqual(partial.tabIDs, ["2:42"])
        XCTAssertEqual(partial.tabsScanned, 2)
        let mixed = ChromeScripts.parsePauseOutput(
            "ERR\tL'exécution de JavaScript via AppleScript est désactivée.\n7:42\t1:1:1\thttps://www.youtube.com/watch\n")
        XCTAssertFalse(mixed.javaScriptDisabled, "the setting is per profile: one profile refusing must not hide the others")
        XCTAssertEqual(mixed.javaScriptRefusals, 1)
        XCTAssertEqual(mixed.tabIDs, ["7:42"])
    }

    func testPauseScriptDoesNotUseTabConstantInsideChromeTellBlock() {
        // Inside `tell application "Chrome"`, `tab` is Chrome's tab class, not a tab character.
        for script in [ChromeScripts.listTabsScript(bundleID: "com.google.Chrome"),
                       ChromeScripts.pauseScript(bundleID: "com.google.Chrome", tabs: [.init(window: "1", tab: "2")])] {
            XCTAssertFalse(script.contains("& tab"))
            XCTAssertFalse(script.contains("& linefeed"))
        }
        let resume = ChromeScripts.resumeScript(bundleID: "com.google.Chrome", tabIDs: ["1"])
        XCTAssertFalse(resume.contains("& tab"))
        XCTAssertFalse(resume.contains("& linefeed"))
    }

    func testParseTabListKeepsChromeOrderAndSkipsRefsWithoutWindow() {
        let tabs = ChromeScripts.parseTabList("1:10\thttps://a.b/\n1:11\t\n2:20\thttps://twitch.tv/x\n30\thttps://c.d/\nx:1\tbad\n")
        XCTAssertEqual(tabs.map(\.ref.token), ["1:10", "1:11", "2:20"])
        XCTAssertEqual(tabs.map(\.url), ["https://a.b/", "", "https://twitch.tv/x"])
    }

    func testPrioritizeMovesLastMediaTabsFirstAndKeepsOrder() {
        let refs = ["1:10", "1:11", "2:20", "2:21"].compactMap(ChromeScripts.TabRef.init)
        XCTAssertEqual(ChromeScripts.prioritize(refs, first: ["2:20", "1:11", "9:99"]).map(\.token), ["1:11", "2:20", "1:10", "2:21"])
        XCTAssertEqual(ChromeScripts.prioritize(refs, first: []).map(\.token), refs.map(\.token))
    }

    func testPauseOutputWithURLsParsesLikeTheFullScan() {
        let out = "2:20\t1:1:1\nERR\trefused\n1:10\t0:0:0\nSTATS\t3\t1\n"
        let r = ChromeScripts.parsePauseOutput(ChromeScripts.withURLs(out, ["2:20": "https://www.twitch.tv/x", "1:10": "https://a.b/"]))
        XCTAssertEqual(r.tabIDs, ["2:20"])
        XCTAssertEqual(r.mediaTabRefs, ["2:20"])
        XCTAssertEqual(r.mediaTabs, ["www.twitch.tv 1:1:1"])
        XCTAssertEqual(r.hosts, ["www.twitch.tv", "a.b"])
        XCTAssertEqual(r.errors, ["refused"])
        XCTAssertEqual(r.tabsScanned, 3)
        XCTAssertEqual(r.tabsWithoutResult, 1)
    }

    func testPauseScriptAddressesEachTabInOrderAndSkipsRefsWithoutWindow() {
        let s = ChromeScripts.pauseScript(bundleID: "com.google.Chrome",
                                          tabs: [.init(window: "2", tab: "20"), .init(window: nil, tab: "5"), .init(window: "1", tab: "10")])
        let first = s.range(of: "tab id 20 of window id 2")!, second = s.range(of: "tab id 10 of window id 1")!
        XCTAssertLessThan(first.lowerBound, second.lowerBound)
        XCTAssertFalse(s.contains("tab id 5 "))
        XCTAssertTrue(s.contains("& 2 & sep"), "STATS counts only the tabs it addresses")
    }

    func testTabRefParsesOnlyDigits() {
        XCTAssertEqual(ChromeScripts.TabRef("12:34"), .init(window: "12", tab: "34"))
        XCTAssertEqual(ChromeScripts.TabRef("34"), .init(window: nil, tab: "34"))
        XCTAssertEqual(ChromeScripts.TabRef("12:34")?.token, "12:34")
        for bad in ["", ":34", "12:", "1:2:3", "x", "12:3x", "١٢"] { XCTAssertNil(ChromeScripts.TabRef(bad), bad) }
    }

    func testResumeScriptAddressesTabsDirectlyAndRejectsInjection() {
        let s = ChromeScripts.resumeScript(bundleID: "com.google.Chrome", tabIDs: ["9:12", "34", "x\" & do shell script"])
        XCTAssertTrue(s.contains("tab id 12 of window id 9"), "known window: one direct Apple Event")
        XCTAssertTrue(s.contains("whose id is 12"), "fallback when the tab moved to another window")
        XCTAssertTrue(s.contains("whose id is 34"), "bare tab ID from an older token: lookup only")
        XCTAssertFalse(s.contains("window id 34"))
        XCTAssertFalse(s.contains("do shell script"))
    }

    func testConfigDefaultsAndPartialOverride() throws {
        let c = try JSONDecoder().decode(Config.self, from: Data(#"{"resume":false,"dictationBundleIDs":["a.b"]}"#.utf8))
        XCTAssertFalse(c.resume)
        XCTAssertEqual(c.dictationBundleIDs, ["a.b"])
        XCTAssertEqual(c.resumeDelay, 0.1)
        XCTAssertTrue(c.chrome)
    }
}

final class BrowserInstancesTests: XCTestCase {
    let chrome = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"

    func testSkipsInstancesWithTheirOwnProfileDirectory() {
        let agent = BrowserInstances.Candidate(pid: 55118, arguments: [chrome, "--user-data-dir=/tmp/separate-profile",
                                                                        "--remote-debugging-port=9333"], launchDate: Date(timeIntervalSince1970: 200))
        let user = BrowserInstances.Candidate(pid: 74861, arguments: [chrome], launchDate: Date(timeIntervalSince1970: 100))
        XCTAssertEqual(BrowserInstances.user([agent, user])?.pid, 74861)
        XCTAssertNil(BrowserInstances.user([agent]), "only an agent Chrome runs: nothing to script")
        let spaced = BrowserInstances.Candidate(pid: 1, arguments: [chrome, "--user-data-dir", "/tmp/x"], launchDate: nil)
        XCTAssertNil(BrowserInstances.user([spaced]))
    }

    func testPrefersTheEarliestUserInstance() {
        let a = BrowserInstances.Candidate(pid: 1, arguments: [chrome], launchDate: Date(timeIntervalSince1970: 300))
        let b = BrowserInstances.Candidate(pid: 2, arguments: [chrome], launchDate: Date(timeIntervalSince1970: 100))
        XCTAssertEqual(BrowserInstances.user([a, b])?.pid, 2)
    }
}
