//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import FileProvider
import Foundation

public extension FileProviderExtension {
    ///
    /// Whether synchronization with the server is currently blocked.
    ///
    /// A key which is absent, or set to something which is not a boolean, means synchronization is not blocked. A malformed value must never be a reason to stop synchronizing.
    ///
    var blockSync: Bool {
        Self.pauseLock.lock()
        defer { Self.pauseLock.unlock() }

        guard config.blockSync ?? false else {
            return false
        }

        // A pause with an end is over once its time has come, whoever notices first.
        let until = config.globalDefaults.double(forKey: Self.pausedUntilKey)

        if until > 0, Date().timeIntervalSince1970 >= until {
            resumeSync()
            return false
        }

        return true
    }

    /// The time (seconds since 1970) until which synchronization is paused, beside `blockSync`; -1 for no end.
    internal static let pausedUntilKey = "blockSyncUntil"

    /// One at a time reads, sets and ends the pause, which all domains of this process share. Recursive, because
    /// ending it changes the defaults, and that change is observed in the same call.
    private static let pauseLock = NSRecursiveLock()

    ///
    /// Pauses synchronization until the given time, with no end for -1, and resumes it for nil.
    ///
    /// The pause is `blockSync` with an end beside it: it holds through a restart of the extension and ends by itself.
    ///
    func setSyncPausedUntil(_ timestamp: NSNumber?) {
        Self.pauseLock.lock()
        defer { Self.pauseLock.unlock() }

        guard let until = timestamp?.doubleValue, until < 0 || until > Date().timeIntervalSince1970 else {
            logger.info("Synchronization is resumed on request.")
            resumeSync()
            return
        }

        logger.info("Synchronization is paused on request.", [.name: until < 0 ? "no end" : "\(Date(timeIntervalSince1970: until))"])
        config.globalDefaults.set(until < 0 ? -1 : until, forKey: Self.pausedUntilKey)
        config.globalDefaults.set(true, forKey: "blockSync")
        tellPause()
        Self.scheduleResume(at: until, in: config.globalDefaults)
    }

    /// After a start of the extension: tells the pause it finds to the app and waits for its end again.
    internal func restorePause() {
        tellPause()
        Self.scheduleResume(at: config.globalDefaults.double(forKey: Self.pausedUntilKey), in: config.globalDefaults)
    }

    internal func resumeSync() {
        Self.pauseLock.lock()
        defer { Self.pauseLock.unlock() }

        config.globalDefaults.removeObject(forKey: Self.pausedUntilKey)
        config.globalDefaults.removeObject(forKey: "blockSync")
        tellPause()
    }

    /// Puts the pause as it is now on the board of this domain. A pause which is not there leaves no end behind,
    /// so that `blockSync` written by hand later is not ended by an old one.
    internal func tellPause() {
        Self.pauseLock.lock()
        defer { Self.pauseLock.unlock() }

        guard config.blockSync ?? false else {
            config.globalDefaults.removeObject(forKey: Self.pausedUntilKey)
            transfers.setPausedUntil(0)
            return
        }

        let until = config.globalDefaults.double(forKey: Self.pausedUntilKey)
        transfers.setPausedUntil(until > 0 ? until : -1)
    }

    /// Ends the pause when its time has come. It belongs to the process, not to one domain: the domain which set the
    /// pause may be gone by then, and the others hear of the end by observing the defaults.
    private static func scheduleResume(at until: Double, in defaults: UserDefaults) {
        guard until > 0 else {
            return
        }

        // By the wall clock, so that a sleeping Mac does not stretch the pause.
        let wait = max(until - Date().timeIntervalSince1970, 0) + 0.5
        DispatchQueue.global().asyncAfter(wallDeadline: .now() + wait) {
            pauseLock.lock()
            defer { pauseLock.unlock() }

            // A pause set anew since then has another end, and stays.
            let current = defaults.double(forKey: pausedUntilKey)

            guard defaults.object(forKey: "blockSync") as? Bool == true, current > 0, Date().timeIntervalSince1970 >= current else {
                return
            }

            defaults.removeObject(forKey: pausedUntilKey)
            defaults.removeObject(forKey: "blockSync")
        }
    }

    ///
    /// Watch for synchronization being unblocked, and let the system retry what it held back.
    ///
    /// The gates deliberately do not depend on this observation. It exists so that recovery is prompt rather than waiting for whatever the system would have done next: items the framework throttled because of the errors returned while blocked are released with `signalErrorResolved(_:completionHandler:)`, so that the work refused while blocked is asked for again. Should the notification ever be missed, the only consequence is that recovery waits for the next natural signal, and the client can never be left blocked.
    ///
    /// The working set is deliberately **not** signalled here. Doing so enumerates the server before the released uploads are retried, and an item which changed on both sides then has its base version refreshed by that enumeration — so the upload which follows no longer looks like a conflict and quietly overwrites the newer version on the server. Remote changes are found soon enough anyway, because the app is still polling or listening and signals the working set itself. Releasing the throttle is this observation's whole job.
    ///
    internal func observeBlockSync() {
        blockSyncObservation = config.globalDefaults.observe(\.blockSync, options: [.new]) { [weak self] _, _ in
            // The pause is shared by all domains of this process: each tells its own app what it is now.
            self?.tellPause()

            guard let self, blockSync == false else {
                return
            }

            logger.info("Synchronization is no longer blocked, releasing throttled items.")

            manager?.signalErrorResolved(NSFileProviderError(.serverUnreachable)) { [weak self] error in
                guard let error else {
                    return
                }

                self?.logger.error("Could not report that synchronization is no longer blocked.", [.error: error])
            }
        }
    }
}
