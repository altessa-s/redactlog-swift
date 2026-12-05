// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation

/// Lines to a file, for the run nobody was watching.
///
/// The system log is the right place for a line and the wrong place for a
/// week of them: it rolls, it is filtered by a policy that is not ours, and a
/// person sending in a report cannot attach it. A file can be read after the
/// fact and handed over whole.
///
/// **Never a place the caller waits.** Logging is called from the middle of
/// whatever the host is doing — a transfer, a render, a request something else
/// is blocked on — and a disk write in that path would turn the cheapest
/// statement in the code into the slowest. Entries are handed to a stream and
/// formatted and written by one task behind it: the caller returns at once,
/// and the order the lines were written in is the order they land in — a
/// stream keeps what a scattering of tasks would not.
///
/// **Not for every host.** Every extra writer inside a sandboxed process is
/// another lock to hold while whoever called it waits, and such a process has
/// the system log already. A long-running application and a command-line tool
/// install this one; a process answering someone else's requests should not.
public struct FileSink: LogSink {
    private let minimum: LogLevel
    private let queue: LogQueue

    /// - Parameters:
    ///   - directory: where the file goes. The group container in the app, a
    ///     temporary directory in a test.
    ///   - name: the current file's name. The older ones are named after it,
    ///     the way `rotation` says.
    ///   - rotation: how large the file may grow, how many older ones are
    ///     kept, and what they are called.
    ///   - format: what a line looks like. Prose by default, because a file is
    ///     read by a person before it is read by anything else; hand it
    ///     `JSONLinesFormat()` and the same file is parsed rather than read.
    ///   - bufferedLines: how many lines may wait for the disk. Past it the
    ///     oldest waiting line is dropped and counted — see `LogQueue`.
    ///   - minimum: this sink's own threshold, as every sink's is. Higher than
    ///     the console's by default: a file is read days later, and a debug
    ///     line about one blob among ten thousand is not what it is read for.
    public init(
        directory: URL,
        name: String,
        rotation: LogRotation = LogRotation(),
        format: any LogFormatting = PlainTextFormat(),
        bufferedLines: Int = 4096,
        minimum: LogLevel = .info
    ) {
        self.minimum = minimum
        queue = LogQueue(bufferedLines: bufferedLines)
        // One consumer, so the file is written by one thing in one order —
        // and formatted there too, off the caller's thread.
        let items = queue.items
        let progress = queue.progress
        Task.detached(priority: .utility) {
            let writer = RotatingFile(
                current: directory.appending(path: name),
                rotation: rotation,
                format: format
            )
            var previous: UInt64 = 0
            for await item in items {
                // Missing sequence numbers were evicted while this writer was busy.
                let lost = item.dropped(after: previous)
                writer.reportDrops(lost)
                if lost > 0 {
                    progress.complete(through: item.sequence - 1)
                }
                writer.append(item.entry)
                progress.complete(through: item.sequence)
                previous = item.sequence
            }
        }
    }

    /// Wait until the writer has processed every entry accepted before this call,
    /// including any entry already being formatted. Later entries can still be queued.
    public func flush() async {
        await withCheckedContinuation { continuation in
            queue.whenDrained { continuation.resume() }
        }
    }

    public func accepts(_ level: LogLevel, in category: LogCategory) -> Bool {
        level >= minimum
    }

    public func write(_ entry: LogEntry) {
        queue.send(entry)
    }

    /// What the sink has to say about its own losses, as an entry and not as
    /// text.
    ///
    /// An entry because the file has one shape, and the format decides it: a
    /// sentence written straight into a file of JSON objects is a line the
    /// collector chokes on, at exactly the moment — a storm, a full disk —
    /// the file is being read to find out what happened. So a marker goes
    /// through `format.format(_:)` like every other line, under this
    /// package's own category, because the loss is the sink's fact and not
    /// the host's.
    ///
    /// A notice: the process is behind, which a reader should know and
    /// nothing has failed.
    static func dropMarker(_ count: UInt64) -> LogEntry {
        LogEntry(
            level: .notice,
            category: .redactlog,
            message: "… \(count) log lines dropped: the file could not keep up",
            date: Date()
        )
    }

    /// An error: the disk refused lines, and that is a fault the file exists
    /// to report.
    static func failureMarker(_ count: Int) -> LogEntry {
        LogEntry(
            level: .error,
            category: .redactlog,
            message: "… \(count) log lines not written: the file could not be opened or written",
            date: Date()
        )
    }
}

/// The file itself, and the one thing that may touch it.
///
/// The stream consumer owns the handle and byte count for its entire lifetime.
private final class RotatingFile {
    private let current: URL
    private let rotation: LogRotation
    private let format: any LogFormatting
    private var handle: FileHandle?
    private var written: UInt64 = 0
    /// Lines the disk refused and the file does not hold. Said in the file
    /// the moment it takes a line again, the way the queue's losses are: the
    /// two are the same fact to a reader — the file has less than it was
    /// given — and a full disk is the more likely cause of the two.
    private var unwritten: Int = 0
    private var unreportedDrops: UInt64 = 0

    init(current: URL, rotation: LogRotation, format: any LogFormatting) {
        #if os(Windows)
        self.current = LogFile.windowsFileURL(current)
        #else
        self.current = current
        #endif
        self.rotation = rotation
        self.format = format
    }

    func reportDrops(_ lost: UInt64) {
        unreportedDrops += lost
        // The disk can refuse the loss notice too. Keep its count until it is written.
        if unreportedDrops > 0, put(format.format(FileSink.dropMarker(unreportedDrops))) {
            unreportedDrops = 0
        }
    }

    /// Formatted here, on the writer's time, and the marker for what the disk
    /// refused is formatted the same way: one shape of line in the file,
    /// whatever the format is.
    func append(_ entry: LogEntry) {
        if unwritten > 0, put(format.format(FileSink.failureMarker(unwritten))) {
            unwritten = 0
        }
        if !put(format.format(entry)) {
            unwritten += 1
        }
    }

    private func put(_ line: String) -> Bool {
        let data = Data((line + "\n").utf8)
        let limit = UInt64(max(rotation.maxFileSize, 0))

        do {
            var output = try open()
            if written > 0, written > limit || UInt64(data.count) > limit - written {
                try output.close()
                handle = nil
                try rotate()
                output = try open()
            }

            try output.write(contentsOf: data)
            written += UInt64(data.count)
            return true
        } catch {
            // A short write can change the offset even though the operation failed.
            handle = nil
            return false
        }
    }

    private func open() throws -> FileHandle {
        if let handle { return handle }
        #if os(Windows)
        try LogFile.createDirectory(directory)
        #else
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #endif

        let (opened, size) = try LogFile.openForAppending(current)
        written = size
        handle = opened
        return opened
    }

    private var directory: URL { current.deletingLastPathComponent() }

    private func rotate() throws {
        guard rotation.maxArchives > 0 else {
            try LogFile.remove(current)
            return
        }

        switch rotation.naming {
        case .numbered: try rotateByNumber()
        case .timestamped: try rotateByTime()
        }
    }

    private func rotateByNumber() throws {
        let prefix = current.lastPathComponent + "."
        let manager = FileManager.default

        // Inspect all occupied slots first. A blocked rename must not consume older archives on every retry.
        let slots: AnySequence<Int>
        if rotation.maxArchives > 32, let names = try? manager.contentsOfDirectory(atPath: directory.path) {
            // Collect candidate suffixes once. Lookup below matches the prefix using the volume's own case rules.
            let candidates = Set(names.lazy.compactMap { name -> Int? in
                guard let dot = name.lastIndex(of: ".") else { return nil }
                let suffix = name[name.index(after: dot)...]
                guard let index = Int(suffix), index > 0, index <= self.rotation.maxArchives, String(index) == suffix else { return nil }
                return index
            })
            slots = AnySequence(candidates)
        } else {
            // A write-only directory permits lookup by known name.
            slots = AnySequence(1...rotation.maxArchives)
        }

        let occupied = try slots.filter { index in
            let file = directory.appending(path: prefix + String(index))
            guard let regular = try LogFile.isRegular(file) else { return false }
            guard regular else { throw CocoaError(.fileWriteFileExists) }
            return true
        }

        for index in occupied.sorted(by: >) {
            let file = directory.appending(path: prefix + String(index))
            if index == rotation.maxArchives {
                try LogFile.remove(file)
            } else {
                try manager.moveItem(at: file, to: directory.appending(path: prefix + String(index + 1)))
            }
        }
        try manager.moveItem(at: current, to: directory.appending(path: prefix + "1"))
    }

    private static let stampStyle = Date.ISO8601FormatStyle().dateSeparator(.omitted).timeSeparator(.omitted)

    private func rotateByTime() throws {
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let filename = current.lastPathComponent as NSString
        let base = filename.deletingPathExtension
        let prefix = (base.isEmpty ? "log" : base) + "_"
        let suffix = filename.pathExtension.isEmpty ? "" : "." + filename.pathExtension
        let archives = try files.compactMap { file -> (String, URL)? in
            let name = file.lastPathComponent
            guard name.hasPrefix(prefix), name.hasSuffix(suffix) else { return nil }
            let stamp = name.dropFirst(prefix.count).dropLast(suffix.count)
            let second = String(stamp.prefix(16))
            guard stamp.wholeMatch(of: /[0-9]{8}T[0-9]{6}Z_[0-9a-f]{4}/) != nil,
                  let date = try? Self.stampStyle.parse(second), date.formatted(Self.stampStyle) == second,
                  try LogFile.isRegular(file) == true else { return nil }
            return (String(stamp), file)
        }.sorted { $0.0 < $1.0 }

        let next = try nextStamp(after: archives.last?.0)
        try FileManager.default.moveItem(at: current, to: directory.appending(path: prefix + next + suffix))
        // The rotation has succeeded. A locked archive can be pruned on a later rotation.
        for (_, file) in archives.dropLast(rotation.maxArchives - 1) {
            try? LogFile.remove(file)
        }
    }

    private func nextStamp(after previous: String?) throws -> String {
        let style = Self.stampStyle
        let stamp = Date().formatted(style)
        guard let previous, previous >= stamp else { return stamp + "_0000" }

        // Continue the on-disk sequence across restarts and backward clock adjustments.
        let second = String(previous.prefix(16))
        if let counter = UInt16(previous.suffix(4), radix: 16), counter < .max {
            return second + String(format: "_%04x", Int(counter) + 1)
        }
        return try style.parse(second).addingTimeInterval(1).formatted(style) + "_0000"
    }
}
