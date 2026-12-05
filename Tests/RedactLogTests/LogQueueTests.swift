// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation
@testable import RedactLog
import Synchronization
import Testing

// The sink never makes its caller wait, so something has to give when lines
// arrive faster than the disk takes them. It is lines rather than memory —
// and the count of what was lost is itself a line, because a file that
// quietly holds less than it was given answers the wrong question later.

@Test("A full queue drops the oldest waiting lines and counts them")
func afullQueueCountsWhatItLost() async throws {
    let queue = LogQueue(bufferedLines: 2)
    let entry = LogEntry(level: .info, category: .sync, message: "line", date: Date())
    var consumer = queue.items.makeAsyncIterator()
    queue.send(entry)
    let first = try #require(await consumer.next())
    #expect(first.dropped(after: 0) == 0)

    for _ in 1...5 { queue.send(entry) }
    let next = try #require(await consumer.next())
    #expect(next.dropped(after: first.sequence) == 3)

    // A later overflow must count only new losses, even while the previous one is being reported.
    queue.send(entry)
    queue.send(entry)
    let later = try #require(await consumer.next())
    #expect(later.dropped(after: next.sequence) == 1)
    let last = try #require(await consumer.next())
    #expect(last.dropped(after: later.sequence) == 0)
}

@Test("Eviction during a flush waits for the entry already being formatted")
func evictionWaitsForTheActiveWriter() async throws {
    let queue = LogQueue(bufferedLines: 1)
    let entry = LogEntry(level: .info, category: .sync, message: "line", date: Date())
    var consumer = queue.items.makeAsyncIterator()
    queue.send(entry)
    let writing = try #require(await consumer.next())

    let answered = Mutex(false)
    queue.whenDrained { answered.withLock { $0 = true } }
    queue.send(entry)
    queue.send(entry)
    #expect(!answered.withLock { $0 })
    let survivor = try #require(await consumer.next())
    #expect(survivor.dropped(after: writing.sequence) == 1)

    queue.progress.complete(through: writing.sequence)
    #expect(answered.withLock { $0 })
}

@Test("Flushing a full queue keeps its line and answers every waiter")
func aDroppedBarrierStillAnswers() async throws {
    let queue = LogQueue(bufferedLines: 1)
    let answered = Mutex(0)
    let entry = LogEntry(level: .info, category: .sync, message: "line", date: Date())
    var consumer = queue.items.makeAsyncIterator()

    queue.send(entry)
    queue.whenDrained { answered.withLock { $0 += 1 } }
    queue.whenDrained { answered.withLock { $0 += 1 } }
    #expect(answered.withLock { $0 } == 0)

    let survivor = try #require(await consumer.next())
    #expect(survivor.dropped(after: 0) == 0)
    queue.progress.complete(through: survivor.sequence)
    #expect(answered.withLock { $0 } == 2)
}
