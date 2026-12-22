//  SPDX-FileCopyrightText: 2026 Volodymyr Fesko
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

///
/// What the extension is transferring right now, told to the app about once a second for its status window.
///
/// Each request of the system (a download, a creation, a change) is entered when it starts and taken out when it ends.
/// The speed is what the transfers gained between two samples; a transfer which ended between them counts with the
/// rest of its bytes.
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

        /// The first transfers in the order they started, at most ``TransferBoard/listed``.
        public var transfers: [Transfer]
        /// All transfers running, listed or not.
        public var count: Int
        public var uploadSpeed: Int64
        public var downloadSpeed: Int64
        /// Names of the items whose last request failed, newest last.
        public var failed: [String]
        /// Seconds since 1970 until which synchronization is paused; 0 when it is not, -1 when it has no end.
        public var pausedUntil: Double
    }

    public static let listed = 20
    static let remembered = 10

    private struct Entry {
        let name: String
        let upload: Bool
        let bytes: Int64
        let progress: Progress?
        let order: Int
        var done: Int64 = 0
        var speed: Int64 = 0
    }

    private let lock = NSLock()
    private var entries: [UUID: Entry] = [:]
    private var order = 0
    private var endedUpload: Int64 = 0
    private var endedDownload: Int64 = 0
    private var uploadSpeed: Int64 = 0
    private var downloadSpeed: Int64 = 0
    private var failed: [String] = []
    private var paused: Double = 0
    private var report: (@Sendable (String) -> Void)?
    private var timer: DispatchSourceTimer?
    private var lastSample = Date()
    private let queue = DispatchQueue(label: "dev.fesko.maccloud.transfers")

    public init() {}

    /// Where the snapshots go, as JSON. Set once the app can be reached.
    public func reportTo(_ report: (@Sendable (String) -> Void)?) {
        lock.lock()
        self.report = report
        lock.unlock()
    }

    public func start(_ id: UUID, name: String, upload: Bool, bytes: Int64, progress: Progress?) {
        lock.lock()
        order += 1
        entries[id] = Entry(name: name, upload: upload, bytes: max(bytes, 0), progress: progress, order: order)
        let needsTimer = timer == nil
        lock.unlock()

        if needsTimer {
            startTimer()
        }
    }

    public func finish(_ id: UUID, failed didFail: Bool) {
        lock.lock()
        defer { lock.unlock() }

        guard let entry = entries.removeValue(forKey: id) else {
            return
        }

        failed.removeAll { $0 == entry.name }

        if didFail {
            failed.append(entry.name)
            failed.removeFirst(max(failed.count - Self.remembered, 0))
        } else if entry.upload {
            endedUpload += max(entry.bytes - entry.done, 0)
        } else {
            endedDownload += max(entry.bytes - entry.done, 0)
        }
    }

    /// Takes a transfer out without counting its remaining bytes and without calling it failed.
    public func drop(_ id: UUID) {
        lock.lock()
        entries.removeValue(forKey: id)
        lock.unlock()
    }

    public func setPausedUntil(_ value: Double) {
        lock.lock()
        paused = value
        lock.unlock()
        send(sample(after: 0))
    }

    /// Reads the progress of every transfer and works out the speeds over the given time.
    @discardableResult
    public func sample(after seconds: Double) -> Snapshot {
        lock.lock()
        defer { lock.unlock() }

        var gainedUpload = endedUpload
        var gainedDownload = endedDownload
        endedUpload = 0
        endedDownload = 0

        for (id, var entry) in entries {
            let fraction = min(max(entry.progress?.fractionCompleted ?? 0, 0), 1)
            let done = max(entry.done, Int64(Double(entry.bytes) * fraction))
            let gained = done - entry.done
            entry.speed = seconds > 0 ? Int64(Double(gained) / seconds) : entry.speed
            entry.done = done
            entries[id] = entry

            if entry.upload {
                gainedUpload += gained
            } else {
                gainedDownload += gained
            }
        }

        if seconds > 0 {
            // Half of the last value is kept, so the figure does not jump with every chunk.
            uploadSpeed = entries.isEmpty && gainedUpload == 0 ? 0 : (uploadSpeed + Int64(Double(gainedUpload) / seconds)) / 2
            downloadSpeed = entries.isEmpty && gainedDownload == 0 ? 0 : (downloadSpeed + Int64(Double(gainedDownload) / seconds)) / 2
        }

        let running = entries.values.sorted { $0.order < $1.order }

        return Snapshot(
            transfers: running.prefix(Self.listed).map {
                Snapshot.Transfer(name: $0.name, upload: $0.upload, bytes: $0.bytes, done: $0.done, speed: $0.speed)
            },
            count: running.count,
            uploadSpeed: uploadSpeed,
            downloadSpeed: downloadSpeed,
            failed: failed,
            pausedUntil: paused
        )
    }

    /// Sends the present state at once: the app asks for it when it connects.
    public func reportNow() {
        send(sample(after: 0))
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

    private func startTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.tick() }

        lock.lock()
        guard self.timer == nil else {
            lock.unlock()
            return
        }
        self.timer = timer
        lastSample = Date()
        lock.unlock()

        timer.resume()
    }

    private func tick() {
        lock.lock()
        let now = Date()
        let seconds = now.timeIntervalSince(lastSample)
        lastSample = now
        lock.unlock()

        let snapshot = sample(after: max(seconds, 0.1))
        send(snapshot)

        // The last snapshot said that nothing runs: no need to say it again every second.
        guard snapshot.count == 0, snapshot.uploadSpeed == 0, snapshot.downloadSpeed == 0 else {
            return
        }

        lock.lock()
        if entries.isEmpty {
            timer?.cancel()
            timer = nil
        }
        lock.unlock()
    }
}
