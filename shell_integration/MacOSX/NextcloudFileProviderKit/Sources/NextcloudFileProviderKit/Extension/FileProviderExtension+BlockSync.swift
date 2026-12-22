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

    ///
    /// Pauses synchronization until the given time, with no end for -1, and resumes it for nil.
    ///
    /// The pause is `blockSync` with an end beside it: it holds through a restart of the extension and ends by itself.
    ///
    func setSyncPausedUntil(_ timestamp: NSNumber?) {
        guard let until = timestamp?.doubleValue, until < 0 || until > Date().timeIntervalSince1970 else {
            logger.info("Synchronization is resumed on request.")
            resumeSync()
            return
        }

        logger.info("Synchronization is paused on request.", [.name: until < 0 ? "no end" : "\(Date(timeIntervalSince1970: until))"])
        config.globalDefaults.set(until < 0 ? -1 : until, forKey: Self.pausedUntilKey)
        config.globalDefaults.set(true, forKey: "blockSync")
        transfers.setPausedUntil(until < 0 ? -1 : until)
        scheduleResume(at: until)
    }

    /// After a start of the extension: tells the pause it finds to the app and waits for its end again.
    internal func restorePause() {
        guard blockSync else {
            return
        }

        let until = config.globalDefaults.double(forKey: Self.pausedUntilKey)
        transfers.setPausedUntil(until > 0 ? until : -1)
        scheduleResume(at: until)
    }

    internal func resumeSync() {
        config.globalDefaults.removeObject(forKey: Self.pausedUntilKey)
        config.globalDefaults.removeObject(forKey: "blockSync")
        transfers.setPausedUntil(0)
    }

    private func scheduleResume(at until: Double) {
        guard until > 0 else {
            return
        }

        // By the wall clock, so that a sleeping Mac does not stretch the pause.
        let wait = max(until - Date().timeIntervalSince1970, 0) + 0.5
        DispatchQueue.global().asyncAfter(wallDeadline: .now() + wait) { [weak self] in
            // Reading it ends a pause whose time has come; a pause set anew since then stays.
            _ = self?.blockSync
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
