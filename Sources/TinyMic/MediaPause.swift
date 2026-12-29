import Foundation

/// Pauses what is playing when a dictation starts, so it can't reach the microphone, and resumes it when the dictation
/// ends.
///
/// MediaRemote is private. Since macOS 15.4 most of its reads answer nothing without an Apple entitlement; the reads and
/// sends used here still work. Only explicit Pause and Play: a toggle or a media key could start media. A process fetches
/// the current player once and never hears of changes, so each pause and resume runs in a short-lived copy of TinyMic
/// (`--media`). One serial queue, so a resume can't overtake its pause. Nothing runs between dictations.
///
/// `@unchecked Sendable`: all mutable state is touched only on `queue`.
final class MediaPause: @unchecked Sendable {
    fileprivate struct Player {
        let bundle: String
        let pid: pid_t
        let pausedAt: Date
    }

    private let queue = DispatchQueue(label: "TinyMic.media", qos: .userInitiated, autoreleaseFrequency: .workItem)
    /// The child's words for what it paused, handed back to the resuming child.
    private var paused: [String]?

    /// Just before the microphone opens. Returns at once.
    func pause() {
        queue.async { self.paused = Self.child(["pause"]) }
    }

    /// When the dictation ends: pasted, cancelled or failed. Returns at once.
    func resume() {
        queue.async { if let player = self.paused.take() { _ = Self.child(["resume"] + player) } }
    }

    /// Runs `TinyMic --media …` and returns the words it printed, or nil for none.
    private static func child(_ arguments: [String]) -> [String]? {
        let process = Process()
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["--media"] + arguments
        let output = Pipe()
        process.standardOutput = output
        guard (try? process.run()) != nil else { return nil }
        let words = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: " ")
        process.waitUntilExit()
        return words.isEmpty ? nil : words.map(String.init)
    }

    /// The child: `pause` returns what it paused, `resume <bundle> <pid> <paused at>` plays it again if nothing changed.
    /// Nil if MediaRemote is missing a symbol or class (a future macOS): the feature then does nothing.
    static func run(_ arguments: [String]) -> String? {
        guard let remote = MediaRemote() else { return nil }
        switch arguments {
        case ["pause"]:
            return remote.pauseCurrent().map { "\($0.bundle) \($0.pid) \($0.pausedAt.timeIntervalSinceReferenceDate)" }
        case let words where words.count == 4 && words[0] == "resume":
            guard let pid = pid_t(words[2]), let pausedAt = Double(words[3]) else { return nil }
            remote.resume(Player(bundle: words[1], pid: pid, pausedAt: Date(timeIntervalSinceReferenceDate: pausedAt)))
            return nil
        default:
            return nil
        }
    }
}

private struct MediaRemote {
    private typealias Send = @convention(c) (UInt32, CFDictionary?, UnsafeRawPointer?, CFString, UInt32, DispatchQueue,
                                             @convention(block) @escaping (UInt32, CFArray?) -> Void) -> Bool
    private typealias Origin = @convention(c) () -> UnsafeRawPointer?
    private typealias LastPlaying = @convention(c) (NSObject, Selector, DispatchQueue,
                                                    @convention(block) @escaping (NSDate?, NSError?) -> Void) -> Void
    private enum Command: UInt32 { case play = 0, pause = 1 }

    private let send: Send
    private let origin: Origin
    /// The `MRNowPlayingRequest` class, as an object: key-value coding reads its class properties, which name the current
    /// player. (A Swift metatype doesn't cast to `NSObject`.)
    private let requests: AnyObject
    /// Asks for the current player's own state. The whole Mac's "playing" flag and date can't tell: one source that
    /// never stops (seen on macOS 27.3.1 with nothing audible) keeps them current while the player is paused.
    private let request: NSObject
    private let lastPlayingSelector = NSSelectorFromString("requestLastPlayingDateOnQueue:completion:")
    private let askLastPlaying: LastPlaying

    init?() {
        guard let library = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW),
              let send = dlsym(library, "MRMediaRemoteSendCommandToApp"),
              let origin = dlsym(library, "MRMediaRemoteGetLocalOrigin"),
              // Only after dlopen: the framework defines the class.
              let requests = NSClassFromString("MRNowPlayingRequest") as? NSObject.Type
        else { return nil }
        let request = requests.init()
        guard request.responds(to: lastPlayingSelector) else { return nil }
        self.send = unsafeBitCast(send, to: Send.self)
        self.origin = unsafeBitCast(origin, to: Origin.self)
        self.requests = requests
        self.request = request
        askLastPlaying = unsafeBitCast(request.method(for: lastPlayingSelector), to: LastPlaying.self)
    }

    func pauseCurrent() -> MediaPause.Player? {
        // Playing: its own date is when MediaRemote answered, so not before we asked (a pause the user just made is).
        guard let (bundle, pid) = currentPlayer(),
              let (last, asked) = lastPlaying(), last.timeIntervalSince(asked) > -0.01,
              command(.pause, to: bundle)
        else { return nil }
        return MediaPause.Player(bundle: bundle, pid: pid, pausedAt: Date())
    }

    /// Leaves it alone if the user played it again (even if paused since), it quit, or another player took over.
    func resume(_ player: MediaPause.Player) {
        guard let current = currentPlayer(), current == (player.bundle, player.pid),
              let (last, _) = lastPlaying(), last <= player.pausedAt.addingTimeInterval(0.5)
        else { return }
        // Waits for the result too, so that a following pause sees it.
        _ = command(.play, to: player.bundle)
    }

    private func command(_ command: Command, to bundle: String) -> Bool {
        answer { reply in
            _ = send(command.rawValue, nil, origin(), bundle as CFString, 0, .global()) { error, _ in reply(error == 0) }
        } == true
    }

    /// The current player's own last-playing date, and when we asked: while it plays, the date is the moment MediaRemote
    /// answered, which can be 60 ms before the reply arrives on a busy Mac. An error comes with a current date: nil then.
    private func lastPlaying() -> (date: Date, asked: Date)? {
        let asked = Date()
        let date: Date? = answer { reply in
            askLastPlaying(request, lastPlayingSelector, .global()) { date, error in reply(error == nil ? date as Date? : nil) }
        }
        return date.map { ($0, asked) }
    }

    /// MediaRemote replies on a global queue while ours waits here: at most 0.5 s, then nil.
    private func answer<T: Sendable>(_ ask: (@escaping @Sendable (T?) -> Void) -> Void) -> T? {
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: T?
        ask {
            result = $0
            done.signal()
        }
        return done.wait(timeout: .now() + 0.5) == .success ? result : nil
    }

    private func currentPlayer() -> (String, pid_t)? {
        let client = value("client", of: value("localNowPlayingPlayerPath", of: requests))
        guard let bundle = value("bundleIdentifier", of: client) as? String,
              let pid = value("processIdentifier", of: client) as? pid_t
        else { return nil }
        return (bundle, pid)
    }

    /// Key-value coding raises an exception Swift can't catch for a missing key.
    private func value(_ key: String, of object: Any?) -> Any? {
        guard let object = object as? NSObject, object.responds(to: NSSelectorFromString(key)) else { return nil }
        return object.value(forKey: key)
    }
}
