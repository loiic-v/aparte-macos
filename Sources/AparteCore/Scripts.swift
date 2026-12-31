import Foundation

/// AppleScript and JavaScript snippets plus parsers for their output.
public enum ChromeScripts {
    public static let marker = "data-aparte-paused"

    /// Pauses audible playing media and marks it. Clears stale markers first so a later resume
    /// never restarts media from an earlier session. Returns `paused:media:playing`, counts used
    /// for diagnostics. Uses no double quotes or backslashes, so it embeds in an AppleScript
    /// string literal as is.
    public static var pauseJS: String { pauseJS(session: nil, expiresAt: nil) }

    public static func pauseJS(session: UUID?, expiresAt: Date?) -> String {
        let expiry = expiresAt.map { "if(Date.now()>=\(Int64($0.timeIntervalSince1970 * 1000)))return '0:0:0';" } ?? ""
        return """
        (function(){\(expiry)var n=0,t=0,p=0;document.querySelectorAll('[\(marker)]').forEach(function(m){m.removeAttribute('\(marker)');});\
        document.querySelectorAll('video,audio').forEach(function(m){t++;if(!m.paused&&!m.ended){p++;if(!m.muted&&m.volume>0){\
        m.pause();m.setAttribute('\(marker)','\(session.map { "s" + $0.uuidString } ?? "1")');n++;}}});return n+':'+t+':'+p;})()
        """
    }

    /// Plays only marked media that is still paused (the user may have resumed it by hand).
    /// Returns `played:marked`. Each element it plays gets `data-aparte-resumed`, set to the
    /// error name if the browser rejects `play()`, so `verifyJS` can report what happened.
    public static var resumeJS: String { resumeJS(session: nil) }

    public static func resumeJS(session: UUID?) -> String {
        let selector = session.map { "[\(marker)=s\($0.uuidString)]" } ?? "[\(marker)]"
        return """
        (function(){var n=0,f=0;document.querySelectorAll('\(selector)').forEach(function(m){f++;m.removeAttribute('\(marker)');\
        if(m.paused){m.setAttribute('data-aparte-resumed','sent');var p=m.play();\
        if(p&&p.catch){p.catch(function(e){m.setAttribute('data-aparte-resumed','error '+e.name);});}n++;}});return n+':'+f;})()
        """
    }

    /// Reports `playing` or `paused` plus the play() outcome for each element `resumeJS` played.
    public static let verifyJS = """
    (function(){var r=[];document.querySelectorAll('[data-aparte-resumed]').forEach(function(m){\
    r.push((m.paused?'paused':'playing')+' ('+m.getAttribute('data-aparte-resumed')+')');m.removeAttribute('data-aparte-resumed');});\
    return r.join(', ');})()
    """

    /// Lists every tab of every window (all profiles share the app's windows) in 3 Apple Events,
    /// instead of 2 per tab. Output lines: `<windowID>:<tabID>\t<URL>`. Mismatched list lengths
    /// (a window opened or closed between the events) are cut to the shortest.
    public static func listTabsScript(bundleID: String) -> String {
        """
        -- Separators are set outside the tell block: inside it, `tab` means Chrome's tab class
        -- and turns into the literal word "tab".
        set sep to character id 9
        set nl to character id 10
        set out to ""
        tell application id "\(bundleID)"
            set wids to id of every window
            set tids to id of every tab of every window
            set urls to URL of every tab of every window
        end tell
        set nw to count of wids
        if (count of tids) < nw then set nw to count of tids
        if (count of urls) < nw then set nw to count of urls
        repeat with i from 1 to nw
            set wt to item i of tids
            set wu to item i of urls
            set nt to count of wt
            if (count of wu) < nt then set nt to count of wu
            repeat with j from 1 to nt
                set out to out & (item i of wids) & ":" & (item j of wt) & sep & (item j of wu) & nl
            end repeat
        end repeat
        return out
        """
    }

    /// Parses `listTabsScript` output into tabs, in Chrome's order, with their URLs.
    public static func parseTabList(_ output: String) -> [(ref: TabRef, url: String)] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            guard let ref = TabRef(parts[0]), ref.window != nil else { return nil }
            return (ref, parts.count > 1 ? parts[1] : "")
        }
    }

    /// Tabs listed in `first` move to the front, keeping Chrome's order otherwise, so media
    /// that played during the last scan is paused within one Apple Event of the scan start.
    public static func prioritize(_ refs: [TabRef], first: Set<String>) -> [TabRef] {
        refs.filter { first.contains($0.token) } + refs.filter { !first.contains($0.token) }
    }

    /// Runs `pauseJS` in the given tabs, in order, one Apple Event each. Output lines:
    /// `<windowID>:<tabID>\t<paused:media:playing>` per tab, `ERR\t<message>` for failures, and a
    /// final `STATS\t<tabs>\t<no result>` line. `withURLs` adds the URLs from `parseTabList`.
    public static func pauseScript(bundleID: String, tabs: [TabRef], session: UUID? = nil, expiresAt: Date? = nil) -> String {
        let js = pauseJS(session: session, expiresAt: expiresAt)
        let blocks = tabs.compactMap { ref -> String? in
            guard let window = ref.window else { return nil }
            return """
                    try
                        set r to execute (tab id \(ref.tab) of window id \(window)) javascript "\(js)"
                        if r is missing value then
                            set nMissing to nMissing + 1
                        else
                            set out to out & "\(ref.token)" & sep & r & nl
                        end if
                    on error errMsg number errNum
                        if errNum is -1712 then set out to out & "TIMEOUT" & sep & "\(ref.token)" & nl
                        set out to out & "ERR" & sep & errMsg & nl
                    end try
            """
        }
        return """
        set sep to character id 9
        set nl to character id 10
        set out to ""
        set nMissing to 0
        tell application id "\(bundleID)"
        \(blocks.joined(separator: "\n"))
        end tell
        return out & "STATS" & sep & \(blocks.count) & sep & nMissing & nl
        """
    }

    /// Appends each tab's URL to `pauseScript` output, giving the `<ref>\t<counts>\t<URL>` lines
    /// `parsePauseOutput` reads.
    public static func withURLs(_ output: String, _ urls: [String: String]) -> String {
        output.split(whereSeparator: \.isNewline).map { line -> String in
            let ref = line.split(separator: "\t", maxSplits: 1).first.map(String.init) ?? ""
            guard let url = urls[ref] else { return String(line) }
            return "\(line)\t\(url)"
        }.joined(separator: "\n") + "\n"
    }

    /// A tab as `<windowID>:<tabID>`, or a bare `<tabID>` when the window is unknown.
    public struct TabRef: Equatable {
        public var window: String?
        public var tab: String
        public init(window: String?, tab: String) { self.window = window; self.tab = tab }

        /// Parses `123:456` or `456`; anything that is not digits is rejected, since it ends up in AppleScript.
        public init?(_ text: String) {
            let parts = text.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            let digits = { (s: String) in !s.isEmpty && s.allSatisfy(\.isASCII) && s.allSatisfy(\.isNumber) }
            switch parts.count {
            case 1 where digits(parts[0]): self.init(window: nil, tab: parts[0])
            case 2 where digits(parts[0]) && digits(parts[1]): self.init(window: parts[0], tab: parts[1])
            default: return nil
            }
        }

        public var token: String { window.map { "\($0):\(tab)" } ?? tab }
    }

    /// Runs `resumeJS` (or `verifyJS`) in the given tabs only. Output: `<tabID>: <result>` lines.
    /// Each tab is addressed directly by window and tab ID, one Apple Event instead of one per
    /// open tab (about 15 ms instead of 300 ms with a dozen tabs). If the tab moved to another
    /// window, or the window is unknown, it is looked up with a `whose` filter per window.
    public static func resumeScript(bundleID: String, tabIDs: [String], verify: Bool = false, session: UUID? = nil) -> String {
        let js = verify ? verifyJS : resumeJS(session: session)
        let blocks = tabIDs.compactMap(TabRef.init).map { ref -> String in
            let lookup = """
                    set found to false
                    repeat with w in windows
                        set ts to (tabs of w whose id is \(ref.tab))
                        if ts is not {} then
                            set found to true
                            try
                                set out to out & "\(ref.tab): " & (execute (item 1 of ts) javascript "\(js)") & nl
                            on error errMsg
                                set out to out & "\(ref.tab): error " & errMsg & nl
                            end try
                            exit repeat
                        end if
                    end repeat
            """
            guard let window = ref.window else { return lookup }
            return """
                    try
                        set t to tab id \(ref.tab) of window id \(window)
                        set probe to id of t -- resolves the reference, so a missing tab fails here
                    on error
                        set t to missing value
                    end try
                    if t is not missing value then
                        try
                            set out to out & "\(ref.tab): " & (execute t javascript "\(js)") & nl
                        on error errMsg
                            set out to out & "\(ref.tab): error " & errMsg & nl
                        end try
                    else
            \(lookup)
                    end if
            """
        }
        return """
        set nl to character id 10
        set out to ""
        tell application id "\(bundleID)"
        \(blocks.joined(separator: "\n"))
        end tell
        return out
        """
    }

    public struct PauseResult: Equatable {
        /// Tabs where something was paused, as `TabRef` tokens (`<windowID>:<tabID>`).
        public var tabIDs: [String] = []
        /// Diagnostics for tabs that contain media: `host paused:media:playing`.
        public var mediaTabs: [String] = []
        /// Tabs that contain media, as `TabRef` tokens: scanned first next time.
        public var mediaTabRefs: [String] = []
        public var errors: [String] = []
        public var timedOutTabs: [String] = []
        public var tabsScanned = 0
        /// Tabs where `execute javascript` returned nothing at all, not even 0.
        public var tabsWithoutResult = 0
        /// Host of every scanned tab, for diagnostics.
        public var hosts: [String] = []
        /// Tab results that are not `paused:media:playing`, kept for diagnostics.
        public var unexpected: [String] = []
        /// Tabs refused because "Allow JavaScript from Apple Events" is off. The setting is per
        /// profile, so some profiles can refuse while others work. Chrome localizes the message,
        /// so match the product names it always contains.
        public var javaScriptRefusals: Int {
            errors.filter { $0.contains("JavaScript") && ($0.contains("AppleScript") || $0.contains("Apple Events")) }.count
        }
        /// No tab ran the script: the setting is off in every profile with open windows.
        public var javaScriptDisabled: Bool { javaScriptRefusals > 0 && hosts.isEmpty && timedOutTabs.isEmpty }
    }

    public static func parsePauseOutput(_ output: String) -> PauseResult {
        var result = PauseResult()
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 2 else { continue }
            if parts[0] == "ERR" { result.errors.append(parts[1...].joined(separator: "\t")) }
            else if parts[0] == "TIMEOUT", let ref = TabRef(parts[1]) { result.timedOutTabs.append(ref.token) }
            else if parts[0] == "STATS" {
                let n = parts[1...].compactMap { Int($0) }
                if n.count == 2 { result.tabsScanned += n[0]; result.tabsWithoutResult += n[1] }
            }
            else if let ref = TabRef(parts[0]) {
                result.hosts.append(parts.count > 2 ? (URL(string: parts[2])?.host ?? parts[2]) : "?")
                let counts = parts[1].split(separator: ":").compactMap { Int($0) }
                guard counts.count == 3 else { result.unexpected.append(parts[1]); continue }
                if counts[0] > 0 { result.tabIDs.append(ref.token) }
                if counts[1] > 0 {
                    result.mediaTabRefs.append(ref.token)
                    let host = parts.count > 2 ? (URL(string: parts[2])?.host ?? "?") : "?"
                    result.mediaTabs.append("\(host) \(parts[1])")
                }
            }
        }
        return result
    }
}

/// Spotify and Music share the same `player state` / `pause` / `play` dictionary.
public enum PlayerScripts {
    public static func pauseScript(bundleID: String) -> String {
        """
        tell application id "\(bundleID)"
            if player state is playing then
                pause
                return "paused"
            end if
            return "idle"
        end tell
        """
    }

    /// Only plays when still paused: if the user stopped or started something else, leave it.
    public static func resumeScript(bundleID: String) -> String {
        """
        tell application id "\(bundleID)"
            if player state is paused then play
        end tell
        """
    }
}

/// Now Playing as reported by `media-control get`.
public struct NowPlayingInfo: Equatable, Decodable {
    public var bundleIdentifier: String?
    public var playing: Bool?

    public init(bundleIdentifier: String?, playing: Bool?) {
        self.bundleIdentifier = bundleIdentifier; self.playing = playing
    }

    /// `media-control get` prints `null` when nothing is registered.
    public static func parse(_ output: String) -> NowPlayingInfo? {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "null", let data = trimmed.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(NowPlayingInfo.self, from: data)
    }

    public static func isInstalledBrowserApp(_ bundleID: String?, browsers: [String]) -> Bool {
        guard let bundleID else { return false }
        return browsers.contains { bundleID.hasPrefix($0 + ".app.") }
    }

    public func shouldPause(handled: BundleMatcher) -> Bool {
        playing == true && bundleIdentifier != nil && !handled.matches(bundleIdentifier)
    }

    /// Resume only if the app we paused still owns Now Playing and is still paused, and is not
    /// an app where `play` is imprecise: Chrome resumes every paused video on it, including ones
    /// the user paused before dictating.
    public func shouldResume(pausedBundleID: String, imprecise: BundleMatcher = BundleMatcher([])) -> Bool {
        bundleIdentifier == pausedBundleID && playing != true && !imprecise.matches(pausedBundleID)
    }
}

/// Picks the Chrome process Aparté scripts when several run under the same bundle ID. Agents
/// and test tools launch their own Chrome with `--user-data-dir`; AppleScript addressed by bundle
/// ID can reach one of those instead of the user's Chrome, which then refuses the JavaScript.
public enum BrowserInstances {
    public struct Candidate: Equatable {
        public let pid: Int32
        public let arguments: [String]
        public let launchDate: Date?

        public init(pid: Int32, arguments: [String], launchDate: Date?) {
            self.pid = pid; self.arguments = arguments; self.launchDate = launchDate
        }

        /// Started with its own profile directory, as automation does.
        public var isSeparateProfile: Bool {
            arguments.dropFirst().contains { $0 == "--user-data-dir" || $0.hasPrefix("--user-data-dir=") }
        }
    }

    /// The user's own instance: started without `--user-data-dir`, the earliest if several.
    public static func user(_ candidates: [Candidate]) -> Candidate? {
        candidates.filter { !$0.isSeparateProfile }
            .min { ($0.launchDate ?? .distantPast) < ($1.launchDate ?? .distantPast) }
    }
}
