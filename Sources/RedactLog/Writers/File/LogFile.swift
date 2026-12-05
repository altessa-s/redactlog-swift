// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation

#if os(Windows)
import ucrt
import WinSDK
#elseif canImport(Darwin)
import Darwin
#else
import Glibc
#endif

enum LogFile {
    static func windowsFileURL(_ file: URL) -> URL {
        let absolute = file.absoluteURL
        guard absolute.isFileURL, let host = absolute.host(percentEncoded: false),
              !host.isEmpty, host.caseInsensitiveCompare("localhost") != .orderedSame else { return file }

        // Foundation file operations read only the path. Keep the UNC server there for opens and archive moves alike.
        let path = absolute.path.drop(while: { $0 == "/" })
        return URL(filePath: "//\(host)/\(path)", directoryHint: absolute.hasDirectoryPath ? .isDirectory : .notDirectory)
    }

    #if os(Windows)
    static func createDirectory(_ directory: URL) throws {
        // SHCreateDirectoryExW accepts 248 UTF-16 units including NUL. Create longer paths one directory at a time.
        let manager = FileManager.default
        var ancestor = directory
        var descendants: [URL] = []
        while ancestor.path.utf16.count >= 248 {
            let parent = ancestor.deletingLastPathComponent()
            guard parent.path != ancestor.path else { throw CocoaError(.fileNoSuchFile) }
            descendants.append(ancestor)
            ancestor = parent
        }

        try manager.createDirectory(at: ancestor, withIntermediateDirectories: true)
        for folder in descendants.reversed() {
            do {
                try manager.createDirectory(at: folder, withIntermediateDirectories: false)
            } catch {
                // A previous writer or a concurrent open may have created the directory.
                var isDirectory: ObjCBool = false
                guard manager.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else { throw error }
            }
        }
    }

    static func openForAppending(_ file: URL) throws -> (FileHandle, UInt64) {
        // Append access without FILE_WRITE_DATA keeps independent handles from overwriting each other.
        let handle = try withPath(file) { path -> HANDLE in
            let opened: HANDLE? = CreateFileW(
                path, DWORD(FILE_APPEND_DATA | FILE_READ_ATTRIBUTES),
                DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                nil, DWORD(OPEN_ALWAYS), DWORD(FILE_FLAG_OPEN_REPARSE_POINT), nil
            )
            guard let opened, opened != INVALID_HANDLE_VALUE else { throw windowsError() }
            return opened
        }

        var info = BY_HANDLE_FILE_INFORMATION()
        guard GetFileInformationByHandle(handle, &info) else {
            let error = windowsError()
            CloseHandle(handle)
            throw error
        }
        guard GetFileType(handle) == DWORD(FILE_TYPE_DISK), regular(info.dwFileAttributes) else {
            CloseHandle(handle)
            throw CocoaError(.fileWriteInvalidFileName)
        }

        let descriptor = _open_osfhandle(Int(bitPattern: handle), _O_APPEND | _O_BINARY)
        guard descriptor >= 0 else {
            var code: CInt = 0
            _get_errno(&code)
            CloseHandle(handle)
            throw POSIXError(.init(rawValue: code) ?? .EIO)
        }

        let size = UInt64(info.nFileSizeHigh) << 32 | UInt64(info.nFileSizeLow)
        return (FileHandle(fileDescriptor: descriptor, closeOnDealloc: true), size)
    }

    private static func regular(_ attributes: DWORD) -> Bool {
        attributes & DWORD(FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DEVICE) == 0
    }

    static func isRegular(_ file: URL) throws -> Bool? {
        try withPath(file) { path in
            let attributes = GetFileAttributesW(path)
            guard attributes != INVALID_FILE_ATTRIBUTES else {
                let code = GetLastError()
                if code == DWORD(ERROR_FILE_NOT_FOUND) || code == DWORD(ERROR_PATH_NOT_FOUND) { return nil }
                throw windowsError(code)
            }
            return regular(attributes)
        }
    }

    static func remove(_ file: URL) throws {
        try withPath(file) { path in
            if DeleteFileW(path) { return }
            let code = GetLastError()
            if code == DWORD(ERROR_FILE_NOT_FOUND) || code == DWORD(ERROR_PATH_NOT_FOUND) { return }
            throw windowsError(code)
        }
    }

    private static func withPath<Result>(_ file: URL, _ body: (LPCWSTR) throws -> Result) throws -> Result {
        let path = try file.withUnsafeFileSystemRepresentation { raw in
            guard let raw else { throw CocoaError(.fileWriteInvalidFileName) }
            return String(cString: raw)
        }

        return try path.withCString(encodedAs: UTF16.self) { raw in
            // Keep device paths verbatim. Long drive and UNC paths need their extended form.
            if path.utf16.count < Int(MAX_PATH) || path.hasPrefix(#"\\.\"#) || path.hasPrefix(#"\\?\"#) {
                return try body(raw)
            }

            var canonical: LPWSTR?
            let result = PathAllocCanonicalize(raw, ULONG(PATHCCH_ALLOW_LONG_PATHS.rawValue), &canonical)
            guard result == S_OK, let canonical else { throw CocoaError(.fileWriteInvalidFileName) }
            defer { LocalFree(canonical) }
            return try body(UnsafePointer(canonical))
        }
    }

    private static func windowsError(_ code: DWORD = GetLastError()) -> NSError {
        NSError(domain: "NSWin32ErrorDomain", code: Int(code))
    }
    #else
    static func openForAppending(_ file: URL) throws -> (FileHandle, UInt64) {
        // O_NONBLOCK lets us reject a FIFO without waiting for a reader.
        let flags = O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
        let descriptor = open(file.path, flags, 0o666)
        guard descriptor >= 0 else { throw posixError() }

        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw posixError() }
        guard info.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EINVAL) }
        return (handle, UInt64(info.st_size))
    }

    static func isRegular(_ file: URL) throws -> Bool? {
        var info = stat()
        guard lstat(file.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw posixError()
        }
        return info.st_mode & S_IFMT == S_IFREG
    }

    // unlink never recursively removes a directory occupying an archive name.
    static func remove(_ file: URL) throws {
        guard unlink(file.path) == 0 || errno == ENOENT else { throw posixError() }
    }

    private static func posixError() -> POSIXError {
        POSIXError(.init(rawValue: errno) ?? .EIO)
    }
    #endif
}
