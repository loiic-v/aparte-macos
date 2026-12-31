import Foundation

/// Result of asking a source to pause.
public enum PauseOutcome: Equatable {
    /// Something was paused; the token tells `resume` exactly what (e.g. Chrome tab IDs).
    case paused(token: String)
    /// The source may have paused something but got no answer (a Chrome tab that timed out).
    /// `resume` then acts only on media marked with this session.
    case unconfirmed(token: String)
    /// The source ran and nothing was playing.
    case idle
    /// The app is not running; nothing to do, and it was never launched.
    case notRunning
    /// The source could not run (permission missing, Chrome JS setting off, timeout).
    case failed(String)
}

public struct PauseContext: Equatable {
    /// Bundle IDs of apps an earlier source actually paused. Now Playing skips them, since its
    /// state may lag a few milliseconds behind a pause sent through AppleScript.
    public var handledBundleIDs: [String]
    public init(handledBundleIDs: [String] = []) { self.handledBundleIDs = handledBundleIDs }
}

public protocol MediaSource: AnyObject {
    var name: String { get }
    /// Bundle IDs this source covers when it runs successfully.
    var bundleIDs: [String] { get }
    /// Resume the active system media session before another player can take ownership.
    var resumesThroughNowPlaying: Bool { get }
    func pause(context: PauseContext) -> PauseOutcome
    func resume(token: String)
}

extension MediaSource {
    public var resumesThroughNowPlaying: Bool { false }
}

public protocol Scheduler {
    @discardableResult
    func schedule(after seconds: Double, _ work: @escaping () -> Void) -> Cancellable
}

public protocol Cancellable { func cancel() }

public final class DispatchScheduler: Scheduler {
    let queue: DispatchQueue
    public init(queue: DispatchQueue = .main) { self.queue = queue }
    public func schedule(after seconds: Double, _ work: @escaping () -> Void) -> Cancellable {
        let item = DispatchWorkItem(block: work)
        queue.asyncAfter(deadline: .now() + seconds, execute: item)
        return item
    }
}

extension DispatchWorkItem: Cancellable {}

/// What one dictation session paused, in pause order.
public struct PausedEntry: Equatable {
    public var source: String
    public var token: String
    public init(source: String, token: String) { self.source = source; self.token = token }
}

/// Pause on dictation start, resume only what was paused after a debounce on stop.
/// Not thread-safe: call from one queue (the main queue in the agent).
public final class Controller {
    public enum Phase: Equatable { case idle, dictating, pendingResume }

    public private(set) var phase: Phase = .idle
    public private(set) var paused: [PausedEntry] = []

    private let sources: [MediaSource]
    private let resumeEnabled: Bool
    private let resumeDelay: Double
    private let scheduler: Scheduler
    private let log: (String) -> Void
    private var pendingResume: Cancellable?
    private var controllingMedia = false
    private var latestMicState: Bool?

    public init(sources: [MediaSource], resume: Bool, resumeDelay: Double,
                scheduler: Scheduler, log: @escaping (String) -> Void = { _ in }) {
        self.sources = sources
        self.resumeEnabled = resume
        self.resumeDelay = resumeDelay
        self.scheduler = scheduler
        self.log = log
    }

    public func dictationChanged(active: Bool) {
        // Apple Events can service the run loop while waiting for a reply. Finish
        // recording pause tokens or resuming media before handling a mic change.
        if controllingMedia {
            latestMicState = active
            return
        }
        switch (phase, active) {
        case (.idle, true):
            phase = .dictating
            controllingMedia = true
            paused = pauseAll()
            finishedControllingMedia()
        case (.pendingResume, true):
            // Mic came back within the debounce window: same session, keep what we paused.
            pendingResume?.cancel()
            pendingResume = nil
            phase = .dictating
            log("dictation resumed within \(resumeDelay)s, keeping media paused")
        case (.dictating, false):
            guard resumeEnabled else {
                log("dictation ended; resume disabled, leaving \(paused.count) source(s) paused")
                paused = []
                phase = .idle
                return
            }
            phase = .pendingResume
            pendingResume = scheduler.schedule(after: resumeDelay) { [weak self] in self?.resumeNow() }
        default:
            break // duplicate notification
        }
    }

    private func resumeNow() {
        guard phase == .pendingResume else { return }
        pendingResume = nil
        controllingMedia = true
        let toResume = paused
        paused = []
        phase = .idle
        if toResume.isEmpty { log("dictation ended; nothing to resume") }
        let entries = toResume.reversed().compactMap { entry in
            sources.first { $0.name == entry.source }.map { (entry, $0) }
        }
        let ordered = entries.filter { $0.1.resumesThroughNowPlaying } + entries.filter { !$0.1.resumesThroughNowPlaying }
        for (entry, source) in ordered {
            log("resume \(entry.source) [\(entry.token)]")
            source.resume(token: entry.token)
        }
        finishedControllingMedia()
    }

    private func finishedControllingMedia() {
        controllingMedia = false
        if let active = latestMicState {
            latestMicState = nil
            dictationChanged(active: active)
        }
    }

    /// Runs every source in order. Bundle IDs of sources that paused something are passed on.
    /// Everything else stays eligible for Now Playing: if Chrome's JavaScript reports nothing
    /// playing (setting off, media in an iframe) while Now Playing says Chrome plays, Now Playing pauses it.
    private func pauseAll() -> [PausedEntry] {
        var handled: [String] = []
        var result: [PausedEntry] = []
        for source in sources {
            let outcome = source.pause(context: PauseContext(handledBundleIDs: handled))
            switch outcome {
            case .paused(let token):
                log("paused \(source.name) [\(token)]")
                result.append(PausedEntry(source: source.name, token: token))
                handled += source.bundleIDs
            case .unconfirmed(let token):
                result.append(PausedEntry(source: source.name, token: token))
            case .idle, .notRunning:
                break
            case .failed(let reason):
                log("\(source.name) failed: \(reason)")
            }
        }
        if result.isEmpty { log("dictation started; nothing playing") }
        return result
    }
}
