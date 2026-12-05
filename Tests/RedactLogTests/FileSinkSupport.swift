// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation

/// A directory of its own per case, removed after it.
func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appending(path: "redactlog-filesink-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// What the file holds, line by line.
///
/// Read after `flush()`, once the writer has processed the submitted lines.
func contents(of file: URL) -> [String] {
    ((try? String(contentsOf: file, encoding: .utf8)) ?? "")
        .split(separator: "\n").map(String.init)
}
