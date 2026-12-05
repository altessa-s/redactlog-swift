// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation
import Synchronization

/// A single consumer processes numbered entries in submission order.
final class LogQueue: Sendable {
    struct Item: Sendable {
        let sequence: UInt64
        let entry: LogEntry

        func dropped(after previous: UInt64) -> UInt64 {
            sequence - previous - 1
        }
    }

    private let submitted = Mutex<UInt64>(0)
    let items: AsyncStream<Item>
    private let feed: AsyncStream<Item>.Continuation
    let progress = WriteProgress()

    init(bufferedLines: Int) {
        (items, feed) = AsyncStream<Item>.makeStream(
            bufferingPolicy: .bufferingNewest(max(bufferedLines, 1))
        )
    }

    deinit { feed.finish() }

    func send(_ entry: LogEntry) {
        submitted.withLock { sequence in
            sequence += 1
            feed.yield(Item(sequence: sequence, entry: entry))
        }
    }

    func whenDrained(_ done: @escaping @Sendable () -> Void) {
        let target = submitted.withLock { $0 }
        progress.after(target, done)
    }
}

/// Flush waiters live outside the bounded stream. Only the writer can
/// acknowledge a sequence, after all preceding entries were written or dropped.
final class WriteProgress: Sendable {
    private struct Waiter {
        let target: UInt64
        let done: @Sendable () -> Void
    }

    private struct State {
        var completed: UInt64 = 0
        var waiting: [Waiter] = []
    }

    private let state = Mutex(State())

    fileprivate func after(_ target: UInt64, _ done: @escaping @Sendable () -> Void) {
        let alreadyDone = state.withLock { state in
            guard target > state.completed else { return true }
            state.waiting.append(Waiter(target: target, done: done))
            return false
        }
        if alreadyDone { done() }
    }

    func complete(through sequence: UInt64) {
        let ready = state.withLock { state -> [Waiter] in
            state.completed = sequence
            guard !state.waiting.isEmpty else { return [] }
            let ready = state.waiting.filter { $0.target <= sequence }
            state.waiting.removeAll { $0.target <= sequence }
            return ready
        }
        for waiter in ready { waiter.done() }
    }
}
