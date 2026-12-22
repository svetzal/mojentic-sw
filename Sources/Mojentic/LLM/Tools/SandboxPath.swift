import Foundation

/// Path rules of the file sandbox, for absolute paths.
///
/// Paths are compared byte by byte. Swift compares strings by canonical
/// equivalence, which treats two different file names on Linux as the same.
enum SandboxPath {
    private static let slash = UInt8(ascii: "/")

    /// Join `path` to `directory` and remove its `.` and `..` segments.
    ///
    /// This reads the text only. It does not follow links.
    static func join(_ directory: String, _ path: String) -> String {
        var kept: [Substring.UTF8View] = []
        for segment in segments(directory) + segments(path) {
            if segment.elementsEqual("..".utf8) {
                _ = kept.popLast()
            } else {
                kept.append(segment)
            }
        }
        return absolutePath(kept)
    }

    /// Whether `target` is `directory` or something below it.
    static func isWithin(_ directory: String, _ target: String) -> Bool {
        segments(target).starts(with: segments(directory)) { $0.elementsEqual($1) }
    }

    /// The path of `target` relative to a `directory` that contains it.
    static func relative(_ target: String, to directory: String) -> String {
        segments(target).dropFirst(segments(directory).count).map(Substring.init).joined(separator: "/")
    }

    /// The last segment of `path`, and the path of the directory that holds it.
    static func split(_ path: String) -> (parent: String, name: String)? {
        var parts = segments(path)
        guard let name = parts.popLast() else { return nil }
        return (absolutePath(parts), String(Substring(name)))
    }

    /// Follow every symbolic link in `path` and return the location it leads to.
    ///
    /// The location does not have to exist. For a new file, or for a link whose
    /// target is missing, the result is the place that a write would create.
    /// Returns `nil` when the links form a loop or the path cannot be followed.
    static func followingLinks(_ path: String) -> String? {
        if let location = realpath(path, nil) {
            defer { free(location) }
            return String(validatingCString: location)
        }
        guard errno == ENOENT || errno == ENOTDIR else { return nil }

        // Something in the path is missing. A `..` after it leads nowhere.
        guard let (parent, name) = split(path), name != "..", let realParent = followingLinks(parent) else {
            return nil
        }
        let location = absolutePath(segments(realParent) + segments(name))
        switch readLink(location) {
        case .notALink:
            return location
        case .unreadable:
            return nil
        case .link(let target):
            // Not `join`: it would drop a `link/..` pair before the link is followed.
            return followingLinks(target.utf8.first == slash ? target : realParent + "/" + target)
        }
    }

    private enum LinkContent {
        case link(String)
        case notALink
        case unreadable
    }

    /// Read a link itself, without following it.
    private static func readLink(_ path: String) -> LinkContent {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let length = readlink(path, &buffer, buffer.count - 1)
        if length >= 0 {
            let target = buffer.withUnsafeBufferPointer { bytes in
                bytes.baseAddress.flatMap { String(validatingCString: $0) }
            }
            return target.map(LinkContent.link) ?? .unreadable
        }
        return [EINVAL, ENOENT, ENOTDIR].contains(errno) ? .notALink : .unreadable
    }

    /// Split at each slash, without empty and `.` segments.
    private static func segments(_ path: String) -> [Substring.UTF8View] {
        path.utf8.split(separator: slash).filter { !$0.elementsEqual(".".utf8) }
    }

    private static func absolutePath(_ segments: [Substring.UTF8View]) -> String {
        "/" + segments.map(Substring.init).joined(separator: "/")
    }
}
