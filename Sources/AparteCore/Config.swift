import Foundation

/// User configuration, read from `~/.config/aparte/config.json`. Every key is optional.
public struct Config: Codable, Equatable {
    /// Bundle IDs of dictation apps. A process matches when its bundle ID equals one of these
    /// or starts with it followed by a dot, so `now.typeless.desktop` also matches the
    /// `now.typeless.desktop.helper` process that actually captures audio.
    public var dictationBundleIDs: [String] = ["now.typeless.desktop"]
    /// Resume what Aparté paused when dictation ends.
    public var resume: Bool = true
    /// Seconds the mic must stay closed before resuming, so short blips do not flap.
    public var resumeDelay: Double = 0.1
    public var spotify: Bool = true
    public var music: Bool = true
    public var chrome: Bool = true
    /// Chromium browsers that support Chrome's AppleScript dictionary.
    public var chromeBundleIDs: [String] = ["com.google.Chrome"]
    /// Pause other native apps through Now Playing (media-control).
    public var nowPlaying: Bool = true
    /// Path to the media-control binary; searched in Homebrew prefixes when unset.
    public var mediaControlPath: String? = nil

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Config()
        dictationBundleIDs = try c.decodeIfPresent([String].self, forKey: .dictationBundleIDs) ?? d.dictationBundleIDs
        resume = try c.decodeIfPresent(Bool.self, forKey: .resume) ?? d.resume
        resumeDelay = try c.decodeIfPresent(Double.self, forKey: .resumeDelay) ?? d.resumeDelay
        spotify = try c.decodeIfPresent(Bool.self, forKey: .spotify) ?? d.spotify
        music = try c.decodeIfPresent(Bool.self, forKey: .music) ?? d.music
        chrome = try c.decodeIfPresent(Bool.self, forKey: .chrome) ?? d.chrome
        chromeBundleIDs = try c.decodeIfPresent([String].self, forKey: .chromeBundleIDs) ?? d.chromeBundleIDs
        nowPlaying = try c.decodeIfPresent(Bool.self, forKey: .nowPlaying) ?? d.nowPlaying
        mediaControlPath = try c.decodeIfPresent(String.self, forKey: .mediaControlPath)
    }

    /// `$APARTE_CONFIG` when set, else `~/.config/aparte/config.json`.
    public static var defaultURL: URL {
        if let path = ProcessInfo.processInfo.environment["APARTE_CONFIG"], !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/aparte/config.json")
    }

    /// Loads the config, falling back to defaults when the file is missing.
    public static func load(from url: URL = defaultURL) throws -> Config {
        guard FileManager.default.fileExists(atPath: url.path) else { return Config() }
        return try JSONDecoder().decode(Config.self, from: Data(contentsOf: url))
    }
}

/// Matches bundle IDs exactly or as a dotted prefix (`a.b` matches `a.b` and `a.b.helper`, not `a.bc`).
public struct BundleMatcher: Equatable {
    public let ids: [String]
    /// Exact matches only: `com.google.Chrome` then does not match an installed Chrome app
    /// such as `com.google.Chrome.app.<id>`, which Now Playing reports as a separate app.
    public let exact: Bool
    public init(_ ids: [String], exact: Bool = false) { self.ids = ids; self.exact = exact }

    public func matches(_ bundleID: String?) -> Bool {
        guard let bundleID, !bundleID.isEmpty else { return false }
        return ids.contains { bundleID == $0 || (!exact && bundleID.hasPrefix($0 + ".")) }
    }
}

/// A process seen by CoreAudio.
public struct AudioProcess: Equatable {
    public var pid: Int32
    public var bundleID: String?
    public var isRunningInput: Bool
    public init(pid: Int32, bundleID: String?, isRunningInput: Bool) {
        self.pid = pid; self.bundleID = bundleID; self.isRunningInput = isRunningInput
    }
}

public enum Detection {
    /// Dictation is active when a matching process captures input. Other apps capturing
    /// (Meet, Zoom) do not count.
    public static func isDictating(_ processes: [AudioProcess], matcher: BundleMatcher) -> Bool {
        processes.contains { $0.isRunningInput && matcher.matches($0.bundleID) }
    }
}
