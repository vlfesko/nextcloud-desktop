//  SPDX-FileCopyrightText: 2026 Volodymyr Fesko
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
@testable import NextcloudFileProviderKit
import Testing

@Suite struct TransferBoardTests {
    @Test func aTransferShowsItsProgressAndSpeed() {
        let board = TransferBoard()
        let progress = Progress(totalUnitCount: 100)
        let id = UUID()
        board.start(id, key: "film.mov", name: "film.mov", upload: true, bytes: 1000, progress: progress)

        progress.completedUnitCount = 30
        let first = board.sample(after: 1)
        #expect(first.count == 1)
        #expect(first.transfers == [.init(name: "film.mov", upload: true, bytes: 1000, done: 300, speed: 300)])
        #expect(first.uploadSpeed == 150)
        #expect(first.downloadSpeed == 0)

        progress.completedUnitCount = 50
        let second = board.sample(after: 2)
        #expect(second.transfers.first?.done == 500)
        #expect(second.transfers.first?.speed == 100)
    }

    @Test func aTransferEndedBetweenTwoSamplesCountsWithTheRestOfItsBytes() {
        let board = TransferBoard()
        let id = UUID()
        board.start(id, key: "a.txt", name: "a.txt", upload: false, bytes: 400, progress: Progress(totalUnitCount: 1))
        board.finish(id, failed: false)

        let snapshot = board.sample(after: 1)
        #expect(snapshot.count == 0)
        #expect(snapshot.downloadSpeed == 200)
        #expect(board.sample(after: 1).downloadSpeed == 0)
    }

    @Test func aFailedItemIsRememberedUntilItSucceeds() {
        let board = TransferBoard()
        let first = UUID()
        board.start(first, key: "a.txt", name: "a.txt", upload: true, bytes: 10, progress: nil)
        board.finish(first, failed: true)
        #expect(board.sample(after: 1).failed == ["a.txt"])
        #expect(board.sample(after: 1).uploadSpeed == 0)

        let second = UUID()
        board.start(second, key: "a.txt", name: "a.txt", upload: true, bytes: 10, progress: nil)
        board.finish(second, failed: false)
        #expect(board.sample(after: 1).failed.isEmpty)
    }

    @Test func onlyTheFirstTransfersAreListedAndProgressNeverGoesBack() {
        let board = TransferBoard()
        let progress = Progress(totalUnitCount: 10)
        board.start(UUID(), key: "0", name: "0", upload: true, bytes: 100, progress: progress)
        for index in 1 ... 30 {
            board.start(UUID(), key: "\(index)", name: "\(index)", upload: true, bytes: 1, progress: nil)
        }

        progress.completedUnitCount = 8
        #expect(board.sample(after: 1).transfers.first?.done == 80)
        progress.completedUnitCount = 2
        let snapshot = board.sample(after: 1)
        #expect(snapshot.transfers.first?.done == 80)
        #expect(snapshot.count == 31)
        #expect(snapshot.transfers.count == TransferBoard.listed)
        #expect(snapshot.transfers.map(\.name).prefix(3) == ["0", "1", "2"])
    }

    @Test func lookingBetweenTwoSamplesTakesNothingFromTheSpeed() {
        let board = TransferBoard()
        let progress = Progress(totalUnitCount: 100)
        board.start(UUID(), key: "a", name: "a", upload: true, bytes: 1000, progress: progress)
        let ended = UUID()
        board.start(ended, key: "b", name: "b", upload: true, bytes: 200, progress: nil)
        board.finish(ended, failed: false)

        progress.completedUnitCount = 40
        #expect(board.sample(after: 0).transfers.first?.done == 400)
        #expect(board.sample(after: 1).uploadSpeed == 300)
    }

    @Test func itemsOfTheSameNameFailApart() {
        let board = TransferBoard()
        let first = UUID(), second = UUID(), again = UUID()
        board.start(first, key: "docs/a.txt", name: "a.txt", upload: true, bytes: 1, progress: nil)
        board.start(second, key: "work/a.txt", name: "a.txt", upload: true, bytes: 1, progress: nil)
        board.finish(first, failed: true)
        board.finish(second, failed: true)
        #expect(board.sample(after: 0).failed == ["a.txt", "a.txt"])

        board.start(again, key: "docs/a.txt", name: "a.txt", upload: true, bytes: 1, progress: nil)
        board.finish(again, failed: false)
        #expect(board.sample(after: 0).failed == ["a.txt"])
    }

    @Test func aDroppedTransferIsNeitherCountedNorFailed() {
        let board = TransferBoard()
        let id = UUID()
        board.start(id, key: "a", name: "a", upload: false, bytes: 500, progress: nil)
        board.drop(id)

        let snapshot = board.sample(after: 1)
        #expect(snapshot.count == 0)
        #expect(snapshot.downloadSpeed == 0)
        #expect(snapshot.failed.isEmpty)
    }

    @Test func thePauseIsToldAtOnce() throws {
        let board = TransferBoard()
        let told = Told()
        board.reportTo { told.add($0) }
        board.setPausedUntil(-1)
        board.flush()

        let text = try #require(told.all.last)
        let snapshot = try JSONDecoder().decode(TransferBoard.Snapshot.self, from: Data(text.utf8))
        #expect(snapshot.pausedUntil == -1)
        #expect(snapshot.count == 0)
    }
}

private final class Told: @unchecked Sendable {
    private let lock = NSLock()
    private var texts: [String] = []
    var all: [String] { lock.withLock { texts } }
    func add(_ text: String) { lock.withLock { texts.append(text) } }

    @Test func aFailedItemIsToldWithItsPlace() {
        let board = TransferBoard()
        let known = UUID()
        let new = UUID()
        board.start(known, key: "item-1", name: "a.txt", upload: true, bytes: 1, progress: nil)
        board.start(new, key: "folder-1/b.txt", name: "b.txt", upload: true, parent: "folder-1", bytes: 1, progress: nil)
        board.finish(known, failed: true)
        board.finish(new, failed: true)

        #expect(board.sample(after: 0).failedPlaces == [
            .init(name: "a.txt", item: "item-1", parent: ""),
            .init(name: "b.txt", item: "", parent: "folder-1"),
        ])
    }

    @Test func failuresAreKeptThroughARestartAndForgottenOnceTheItemSucceeds() {
        final class Kept: @unchecked Sendable {
            var value: [TransferBoard.Kept] = []
        }

        let kept = Kept()
        let first = TransferBoard()
        first.restore([]) { kept.value = $0 }
        let id = UUID()
        first.start(id, key: "doc-1", name: "long.skp", upload: true, parent: "folder-1", bytes: 1, progress: nil)
        first.finish(id, failed: true)
        first.flush()
        #expect(kept.value.map(\.name) == ["long.skp"])

        // After a restart the board tells of it before the system asks for the item again.
        let second = TransferBoard()
        second.restore(kept.value) { kept.value = $0 }
        #expect(second.sample(after: 0).failedPlaces == [.init(name: "long.skp", item: "", parent: "folder-1")])

        // The same item under another name takes the place of the old entry, and a success takes it away.
        let renamed = UUID()
        second.start(renamed, key: "doc-1", name: "short~1.skp", upload: true, parent: "folder-1", bytes: 1, progress: nil)
        second.finish(renamed, failed: false)
        second.flush()
        #expect(second.sample(after: 0).failed.isEmpty)
        #expect(kept.value.isEmpty)

        // What failed too long ago is not told.
        let third = TransferBoard()
        third.restore([.init(key: "old", name: "old.txt", parent: nil, at: 0)]) { _ in }
        #expect(third.sample(after: 0).failed.isEmpty)
    }
}
