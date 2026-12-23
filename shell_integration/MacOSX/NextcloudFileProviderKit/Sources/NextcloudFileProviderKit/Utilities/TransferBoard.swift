//  SPDX-FileCopyrightText: 2026 Volodymyr Fesko
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

///
/// What the extension is transferring right now, told to the app about once a second for its status window.
///
/// Each request of the system (a download, a creation, a change) is entered when it starts and taken out when it ends.
/// The speed is what the transfers gained between two timed samples; a transfer which ended between them counts with
/// the rest of its bytes. Every report is made and sent on one queue, so the app never gets an older one after a newer.
///
public final class TransferBoard: @unchecked Sendable {
    public struct Snapshot: Codable, Equatable, Sendable {
        public struct Transfer: Codable, Equatable, Sendable {
            public var name: String
            public var upload: Bool
            public var bytes: Int64
            public var done: Int64
            public var speed: Int64
        }

        /// Where an item is, for showing it in Finder: its own identifier, or for one which the server never took,
        /// the identifier of its folder; the other is empty.
        public struct Place: Codable, Equatable, Sendable {
            public var name: String
            public var item: String
            public var parent: String
        }

        /// The first transfers in the order they started, at most ``TransferBoard/listed``.
        public var transfers: [Transfer]
        /// All transfers running, listed or not.
        public var count: Int
        public var uploadSpeed: Int64
        public var downloadSpeed: Int64
        /// Names of the items whose last request failed, newest last.
        public var failed: [String]
        /// The same items in the same order, with where they are.
        public var failedPlaces: [Place]
        /// Seconds since 1970 until which synchronization is paused; 0 when it is not, -1 when it has no end.
        public var pausedUntil: Double
    }

    /// An item whose last request failed, as it is kept through a restart of the extension.
    public struct Kept: Codable, Equatable, Sendable {
        public var key: String
        public var name: String
        public var parent: String?
        /// When it failed, in seconds since 1970.
        public var at: Double
    }

    public static let listed = 20
    static let remembered = 50
    /// A failure older than this is not told any more: nothing has asked for the item since.
    static let keptFor: Double = 30 * 24 * 60 * 60
    /// More than any file is; keeps the arithmetic far from the ends of its type.
    static let largest: Int64 = 1 << 50

    private struct Entry {
        let key: String
        let name: String
        let upload: Bool
        let parent: String?
        let bytes: Int64
        let progress: Progress?
        let order: Int
        var done: Int64 = 0
        var speed: Int64 = 0
    }

    private let lock = NSLock()
    private var entries: [UUID: Entry] = [:]
    private var order = 0
    /// Counts every start and end, so the timer knows whether anything happened since its last sample.
    private var changes = 0
    private var endedUpload: Int64 = 0
    private var endedDownload: Int64 = 0
    private var uploadSpeed: Int64 = 0
    private var downloadSpeed: Int64 = 0
    /// The items whose last request failed: what tells them apart, and their name.
    private var failed: [Kept] = []
    private var keep: (@Sendable ([Kept]) -> Void)?
    private var paused: Double = 0
    private var report: (@Sendable (String) -> Void)?
    private var timer: DispatchSourceTimer?
    private var lastSample = ProcessInfo.processInfo.systemUptime
    private let queue = DispatchQueue(label: "dev.fesko.maccloud.transfers")

    public init() {}

    ///
    /// Takes up the failures kept before a restart, and says where they are kept from now on.
    ///
    /// Without this the board would call everything synchronized after a restart, until the system asks again for
    /// an item it has put off.
    ///
    public func restore(_ kept: [Kept], keep: @escaping @Sendable ([Kept]) -> Void) {
        let oldest = Date().timeIntervalSince1970 - Self.keptFor
        lock.lock()
        failed = Array(kept.filter { $0.at >= oldest }.suffix(Self.remembered))
        self.keep = keep
        lock.unlock()
        reportNow()
    }

    /// Writes the failures down at once: a restart right after must find them as they are. Called with the lock held.
    private func keepFailed() {
        keep?(failed)
    }

    /// The keys of the failures known, for asking whether their items are still there.
    public var failedKeys: [String] {
        let oldest = Date().timeIntervalSince1970 - Self.keptFor
        lock.lock()
        defer { lock.unlock() }
        return failed.filter { $0.at >= oldest }.map(\.key)
    }

    /// Where the snapshots go, as JSON. Set once the app can be reached.
    public func reportTo(_ report: (@Sendable (String) -> Void)?) {
        lock.lock()
        self.report = report
        lock.unlock()
    }

    ///
    /// Enters a transfer.
    ///
    /// - Parameters:
    ///   - key: What tells the item apart from others of the same name: its identifier, or its place when it has none.
    ///   - parent: The identifier of its folder, for an item which the server does not know yet. Then `key` is no identifier.
    ///
    public func start(_ id: UUID, key: String, name: String, upload: Bool, parent: String? = nil, bytes: Int64, progress: Progress?) {
        lock.lock()
        order += 1
        changes += 1
        entries[id] = Entry(key: key, name: name, upload: upload, parent: parent, bytes: min(max(bytes, 0), Self.largest), progress: progress, order: order)

        if timer == nil {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 1, repeating: 1)
            timer.setEventHandler { [weak self] in self?.tick() }
            self.timer = timer
            lastSample = ProcessInfo.processInfo.systemUptime
            timer.resume()
        }

        lock.unlock()
    }

    public func finish(_ id: UUID, failed didFail: Bool) {
        lock.lock()
        defer { lock.unlock() }

        guard let entry = entries.removeValue(forKey: id) else {
            return
        }

        changes += 1
        let before = failed
        failed.removeAll { $0.key == entry.key }

        if didFail {
            failed.append(Kept(key: entry.key, name: entry.name, parent: entry.parent, at: Date().timeIntervalSince1970))
            failed.removeFirst(max(failed.count - Self.remembered, 0))
        }

        // A failure anew is written too: its time, its name and its folder may all be other ones by now.
        if failed != before {
            keepFailed()
        }

        if didFail {
            return
        }

        if entry.upload {
            endedUpload += max(entry.bytes - entry.done, 0)
        } else {
            endedDownload += max(entry.bytes - entry.done, 0)
        }
    }

    /// Forgets that the last request for an item failed: it was deleted, or is kept on this Mac from now on.
    public func forget(key: String) {
        lock.lock()
        let before = failed.count
        failed.removeAll { $0.key == key }
        if failed.count != before {
            changes += 1
            keepFailed()
        }
        lock.unlock()
        reportNow()
    }

    /// Takes a transfer out without counting its remaining bytes and without calling it failed.
    public func drop(_ id: UUID) {
        lock.lock()
        if entries.removeValue(forKey: id) != nil {
            changes += 1
        }
        lock.unlock()
    }

    public func setPausedUntil(_ value: Double) {
        lock.lock()
        paused = value
        lock.unlock()
        reportNow()
    }

    ///
    /// Reads the progress of every transfer.
    ///
    /// - Parameter seconds: The time since the last timed sample, over which the speeds are worked out. With 0 this only
    ///   looks: nothing is kept, so the next timed sample still counts all that was gained.
    ///
    @discardableResult
    public func sample(after seconds: Double) -> Snapshot {
        lock.lock()
        defer { lock.unlock() }

        let timed = seconds > 0
        var gainedUpload = timed ? endedUpload : 0
        var gainedDownload = timed ? endedDownload : 0
        var shown: [Entry] = []

        if timed {
            endedUpload = 0
            endedDownload = 0
        }

        for (id, var entry) in entries {
            let fraction = min(max(entry.progress?.fractionCompleted ?? 0, 0), 1)
            let done = max(entry.done, Int64(Double(entry.bytes) * fraction))
            let gained = done - entry.done

            if timed {
                entry.speed = Int64(Double(gained) / seconds)
                entry.done = done
                entries[id] = entry

                if entry.upload {
                    gainedUpload += gained
                } else {
                    gainedDownload += gained
                }
            } else {
                entry.done = done
            }

            shown.append(entry)
        }

        if timed {
            // Half of the last value is kept, so the figure does not jump with every chunk.
            uploadSpeed = entries.isEmpty && gainedUpload == 0 ? 0 : (uploadSpeed + Int64(Double(gainedUpload) / seconds)) / 2
            downloadSpeed = entries.isEmpty && gainedDownload == 0 ? 0 : (downloadSpeed + Int64(Double(gainedDownload) / seconds)) / 2
        }

        shown.sort { $0.order < $1.order }
        let oldest = Date().timeIntervalSince1970 - Self.keptFor
        let told = failed.filter { $0.at >= oldest }

        return Snapshot(
            transfers: shown.prefix(Self.listed).map {
                Snapshot.Transfer(name: $0.name, upload: $0.upload, bytes: $0.bytes, done: $0.done, speed: $0.speed)
            },
            count: shown.count,
            uploadSpeed: uploadSpeed,
            downloadSpeed: downloadSpeed,
            failed: told.map(\.name),
            failedPlaces: told.map { Snapshot.Place(name: $0.name, item: $0.parent == nil ? $0.key : "", parent: $0.parent ?? "") },
            pausedUntil: paused
        )
    }

    /// Sends the present state without waiting for the next second: the app asks for it when it connects.
    public func reportNow() {
        queue.async { [weak self] in
            guard let self else { return }
            send(sample(after: 0))
        }
    }

    /// Waits until every report asked for so far has been sent.
    func flush() {
        queue.sync {}
    }

    private func send(_ snapshot: Snapshot) {
        lock.lock()
        let report = report
        lock.unlock()

        guard let report, let data = try? JSONEncoder().encode(snapshot), let text = String(data: data, encoding: .utf8) else {
            return
        }

        report(text)
    }

    private func tick() {
        lock.lock()
        let now = ProcessInfo.processInfo.systemUptime
        let seconds = now - lastSample
        lastSample = now
        let seen = changes
        lock.unlock()

        let snapshot = sample(after: max(seconds, 0.1))
        send(snapshot)

        // The last snapshot said that nothing runs: no need to say it again every second. Something which started or
        // ended since that sample was taken is told by the next one.
        guard snapshot.count == 0, snapshot.uploadSpeed == 0, snapshot.downloadSpeed == 0 else {
            return
        }

        lock.lock()
        if entries.isEmpty, changes == seen {
            timer?.cancel()
            timer = nil
        }
        lock.unlock()
    }
}
