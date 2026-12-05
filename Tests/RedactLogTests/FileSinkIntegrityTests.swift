// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Dispatch
import Foundation
@testable import RedactLog
import Testing

private func line(_ message: String) -> LogEntry {
    LogEntry(level: .info, category: .sync, message: message, date: Date())
}

@Test("Windows file and archive paths retain the UNC server")
func windowsSharePaths() throws {
    let base = try #require(URL(string: "file://server/share/log%20files/"))
    let relative = try #require(URL(string: "caf%C3%A9%25.log", relativeTo: base))
    let current = LogFile.windowsFileURL(relative)
    let archive = current.deletingLastPathComponent().appending(path: "archive")

    #expect(current.path == "//server/share/log files/café%.log")
    #expect(archive.path == "//server/share/log files/archive")
    #expect(LogFile.windowsFileURL(current) == current)

    for spelling in ["file:///C:/logs/app", "file://localhost/C:/logs/app", "file:////%3F/C:/logs/app", "file:////./pipe/app"] {
        let file = try #require(URL(string: spelling))
        #expect(LogFile.windowsFileURL(file) == file)
    }
}

@Test("Separate handles append complete lines to the same file")
func separateHandlesAppend() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    // Exercise native Windows paths beyond MAX_PATH, including UTF-16 names.
    let component = String(repeating: "long directory ", count: 7) + "日志"
    let nested = directory.appending(path: component).appending(path: component).appending(path: component)
    let first = FileSink(directory: nested, name: "test.log", format: MessageFormat())
    let second = FileSink(directory: nested, name: "test.log", format: MessageFormat())

    for (sink, word) in [(first, "one"), (second, "two"), (first, "end")] {
        sink.write(line(word))
        await sink.flush()
    }

    #expect(try String(contentsOf: nested.appending(path: "test.log"), encoding: .utf8) == "one\ntwo\nend\n")
}

@Test("Evicted user entries are counted exactly, even with a single buffer slot", arguments: [false, true])
func singleSlotReportsLoss(diskUnavailable: Bool) async throws {
    struct Paused: LogFormatting {
        let started: AsyncStream<Void>.Continuation
        let resume: DispatchSemaphore

        func format(_ entry: LogEntry) -> String {
            if entry.message == "first" {
                started.yield()
                resume.wait()
            }
            return entry.message
        }
    }

    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    if diskUnavailable { try Data().write(to: directory) }
    let (started, signal) = AsyncStream<Void>.makeStream()
    let resume = DispatchSemaphore(value: 0)
    let sink = FileSink(directory: directory, name: "test.log", format: Paused(started: signal, resume: resume), bufferedLines: 1)

    sink.write(line("first"))
    var startedIterator = started.makeAsyncIterator()
    await startedIterator.next()
    DispatchQueue.concurrentPerform(iterations: 20) { sink.write(line("discarded \($0)")) }
    sink.write(line("last"))
    resume.signal()
    await sink.flush()

    let drop = FileSink.dropMarker(20).message
    var expected = ["first", drop, "last", ""]
    if diskUnavailable {
        try FileManager.default.removeItem(at: directory)
        sink.write(line("recovered"))
        await sink.flush()
        expected = [drop, FileSink.failureMarker(2).message, "recovered", ""]
    }

    let contents = try String(contentsOf: directory.appending(path: "test.log"), encoding: .utf8)
    #expect(contents.components(separatedBy: "\n") == expected)
}

@Test("An archive-shaped directory and its contents survive rotation", arguments: [LogRotation.Naming.numbered, .timestamped])
func archiveDirectorySurvives(_ naming: LogRotation.Naming) async throws {
    let manager = FileManager.default
    let directory = manager.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? manager.removeItem(at: directory) }
    let name = naming == .numbered ? "test.log.1" : "test_20000101T000000Z_0000.log"
    let neighbour = directory.appending(path: name)
    try manager.createDirectory(at: neighbour, withIntermediateDirectories: true)
    let payload = neighbour.appending(path: "keep")
    try Data("keep".utf8).write(to: payload)
    let older = directory.appending(path: "test.log.2")
    if naming == .numbered { try Data("older".utf8).write(to: older) }

    let sink = FileSink(
        directory: directory, name: "test.log",
        rotation: LogRotation(maxFileSize: 1, maxArchives: naming == .numbered ? 2 : 1, naming: naming),
        format: MessageFormat()
    )
    sink.write(line("one"))
    sink.write(line("two"))
    await sink.flush()
    #expect(try Data(contentsOf: payload) == Data("keep".utf8))

    if naming == .numbered {
        #expect(try String(contentsOf: older, encoding: .utf8) == "older")
        let file = directory.appending(path: "test.log")
        #expect(try String(contentsOf: file, encoding: .utf8) == "one\n")
        try manager.removeItem(at: neighbour)
        sink.write(line("three"))
        await sink.flush()
        #expect(try String(contentsOf: neighbour, encoding: .utf8).contains("1 log lines not written"))
        #expect(try String(contentsOf: file, encoding: .utf8) == "three\n")
    }
}

@Test("Timestamped rotations retain the latest entries in filename order")
func timestampedOrder() async throws {
    let manager = FileManager.default
    let directory = try temporaryDirectory()
    defer { try? manager.removeItem(at: directory) }
    // A later on-disk timestamp makes ordering independent of the test's clock speed.
    try Data("previous".utf8).write(to: directory.appending(path: "test_20990101T000000Z_0000"))

    let sink = FileSink(
        directory: directory, name: "test",
        rotation: LogRotation(maxFileSize: 1, maxArchives: 3, naming: .timestamped),
        format: MessageFormat()
    )

    for index in 0..<20 { sink.write(line(String(index))) }
    await sink.flush()

    let names = try manager.contentsOfDirectory(atPath: directory.path).filter { $0 != "test" }.sorted()
    let archived = try names.map { try String(contentsOf: directory.appending(path: $0), encoding: .utf8) }
    #expect(names == ["test_20990101T000000Z_0011", "test_20990101T000000Z_0012", "test_20990101T000000Z_0013"])
    #expect(archived == ["16\n", "17\n", "18\n"])
}

@Test("A file sink preserves a symbolic link's target")
func logSymlinkIsPreserved() async throws {
    let manager = FileManager.default
    let directory = try temporaryDirectory()
    defer { try? manager.removeItem(at: directory) }
    let target = directory.appending(path: "other")
    let current = directory.appending(path: "test.log")
    try Data("keep".utf8).write(to: target)
    try manager.createSymbolicLink(at: current, withDestinationURL: target)

    let sink = FileSink(directory: directory, name: "test.log", format: MessageFormat())
    sink.write(line("lost"))
    await sink.flush()
    #expect(try String(contentsOf: target, encoding: .utf8) == "keep")

    try manager.removeItem(at: current)
    sink.write(line("saved"))
    await sink.flush()
    #expect(try String(contentsOf: current, encoding: .utf8) == FileSink.failureMarker(1).message + "\nsaved\n")
}

@Test("The next rotation sorts after a full hexadecimal counter from an earlier run")
func timestampedCounterRollover() async throws {
    let manager = FileManager.default
    let directory = try temporaryDirectory()
    defer { try? manager.removeItem(at: directory) }
    try Data("old".utf8).write(to: directory.appending(path: "test_20991231T235959Z_ffff.log"))
    try Data("recent".utf8).write(to: directory.appending(path: "test.log"))
    let invalid = directory.appending(path: "test_20999999T999999Z_ffff.log")
    try Data("keep".utf8).write(to: invalid)

    let sink = FileSink(directory: directory, name: "test.log", rotation: LogRotation(maxFileSize: 1, maxArchives: 1, naming: .timestamped))
    sink.write(line("current"))
    await sink.flush()

    let archive = directory.appending(path: "test_21000101T000000Z_0000.log")
    #expect(try String(contentsOf: archive, encoding: .utf8) == "recent")
    #expect(try String(contentsOf: invalid, encoding: .utf8) == "keep")
}

@Test("Sparse numbered archives shift without touching similar names")
func sparseNumberedArchives() async throws {
    let manager = FileManager.default
    let directory = try temporaryDirectory()
    defer { try? manager.removeItem(at: directory) }
    for name in ["test.log", "test.log.170", "test.log.0170", "test.log.256"] {
        try Data(name.utf8).write(to: directory.appending(path: name))
    }

    let sink = FileSink(directory: directory, name: "test.log", rotation: LogRotation(maxFileSize: 1, maxArchives: 256))
    sink.write(line("next"))
    await sink.flush()

    let names = try manager.contentsOfDirectory(atPath: directory.path)
    #expect(Set(names) == ["test.log", "test.log.1", "test.log.171", "test.log.0170"])
    #expect(try String(contentsOf: directory.appending(path: "test.log.171"), encoding: .utf8) == "test.log.170")
}

#if !os(Linux)
@Test("Timestamp pruning continues past a locked archive and writes the incoming line")
func lockedTimestampArchive() async throws {
    let manager = FileManager.default
    let directory = try temporaryDirectory()
    defer { try? manager.removeItem(at: directory) }
    let locked = directory.appending(path: "test_20000101T000000Z_0000.log")
    let stale = directory.appending(path: "test_20000101T000000Z_0001.log")
    let current = directory.appending(path: "test.log")
    for file in [locked, stale, current] { try Data("old".utf8).write(to: file) }
    #if os(Windows)
    // Windows maps the write permission bit to FILE_ATTRIBUTE_READONLY.
    try manager.setAttributes([.posixPermissions: 0o400], ofItemAtPath: locked.path)
    defer { try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: locked.path) }
    #else
    try manager.setAttributes([.immutable: true], ofItemAtPath: locked.path)
    defer { try? manager.setAttributes([.immutable: false], ofItemAtPath: locked.path) }
    #endif

    let sink = FileSink(
        directory: directory, name: "test.log",
        rotation: LogRotation(maxFileSize: 1, maxArchives: 1, naming: .timestamped), format: MessageFormat()
    )
    sink.write(line("next"))
    await sink.flush()

    #expect(try String(contentsOf: locked, encoding: .utf8) == "old")
    #expect(!manager.fileExists(atPath: stale.path))
    #expect(try String(contentsOf: current, encoding: .utf8) == "next\n")
}
#endif

@Test("Zero-archive rotation recreates a current file removed between writes")
func removedCurrentWithoutArchives() async throws {
    let manager = FileManager.default
    let directory = manager.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? manager.removeItem(at: directory) }
    let current = directory.appending(path: "test.log")
    let sink = FileSink(
        directory: directory, name: "test.log",
        rotation: LogRotation(maxFileSize: 1, maxArchives: 0), format: MessageFormat()
    )
    sink.write(line("first"))
    await sink.flush()
    try manager.removeItem(at: current)

    sink.write(line("next"))
    await sink.flush()
    #expect(try String(contentsOf: current, encoding: .utf8) == "next\n")
}

@Test("Sparse rotation respects filesystem case matching before moving archives", arguments: [false, true])
func sparseCaseVariantArchive(isDirectory: Bool) async throws {
    let manager = FileManager.default
    let directory = try temporaryDirectory()
    defer { try? manager.removeItem(at: directory) }
    let variant = directory.appending(path: "TEST.LOG.1")
    if isDirectory {
        try manager.createDirectory(at: variant, withIntermediateDirectories: false)
    } else {
        try Data("variant".utf8).write(to: variant)
    }
    let collides = manager.fileExists(atPath: directory.appending(path: "test.log.1").path)
    let last = directory.appending(path: "test.log.33")
    let current = directory.appending(path: "test.log")
    try Data("oldest".utf8).write(to: last)
    try Data("previous".utf8).write(to: current)
    try Data().write(to: directory.appending(path: "other.33"))

    let sink = FileSink(
        directory: directory, name: "test.log",
        rotation: LogRotation(maxFileSize: 1, maxArchives: 33), format: MessageFormat()
    )
    sink.write(line("next"))
    await sink.flush()

    if collides && isDirectory {
        #expect(try String(contentsOf: last, encoding: .utf8) == "oldest")
        #expect(try String(contentsOf: current, encoding: .utf8) == "previous")
    } else {
        #expect(!manager.fileExists(atPath: last.path))
        #expect(try String(contentsOf: current, encoding: .utf8) == "next\n")
        #expect(try String(contentsOf: directory.appending(path: "test.log.1"), encoding: .utf8) == "previous")
        if collides {
            #expect(try String(contentsOf: directory.appending(path: "test.log.2"), encoding: .utf8) == "variant")
        } else {
            #expect(manager.fileExists(atPath: variant.path))
        }
    }
}

@Test("Zero-archive rotation preserves a directory that replaced the open log")
func directoryReplacingCurrentSurvives() async throws {
    let manager = FileManager.default
    let directory = try temporaryDirectory()
    defer { try? manager.removeItem(at: directory) }
    let current = directory.appending(path: "test.log")
    let sink = FileSink(
        directory: directory, name: "test.log",
        rotation: LogRotation(maxFileSize: 1, maxArchives: 0), format: MessageFormat()
    )

    sink.write(line("first"))
    await sink.flush()
    try manager.moveItem(at: current, to: directory.appending(path: "original"))
    try manager.createDirectory(at: current, withIntermediateDirectories: false)
    let payload = current.appending(path: "keep")
    try Data("keep".utf8).write(to: payload)

    sink.write(line("refused"))
    await sink.flush()
    #expect(try Data(contentsOf: payload) == Data("keep".utf8))

    try manager.removeItem(at: current)
    sink.write(line("recovered"))
    await sink.flush()
    #expect(try String(contentsOf: current, encoding: .utf8) == "recovered\n")
    #expect(!manager.fileExists(atPath: directory.appending(path: "test.log.1").path))
}
