import Foundation

/// Sandbox-rooted filesystem gateway shared by the file-tool cluster.
///
/// All paths supplied by tools are resolved relative to `rootURL`. An absolute
/// path is also read below the root: `/a.txt` is `a.txt` in the sandbox. Each
/// path is checked twice: as written, and after its symbolic links are
/// followed. A path that leaves the root in either form is rejected with
/// ``MojenticError/invalidArgument(message:)``. The sandbox is a security
/// boundary. Links that stay inside work.
///
/// ``delete(_:)`` and ``move(from:to:)`` act on a link itself, and not on its
/// target. They refuse the root itself, in any spelling.
///
/// The sandbox has these limits:
///
/// - The check and the use of a path are separate steps. Another process that
///   can change the sandbox can put a link there between them.
/// - A hard link to an outside file looks like any other file.
///
/// Where untrusted processes can write to the directory, use the isolation of
/// the operating system too.
public struct FilesystemGateway: Sendable {
    /// Sandbox root every relative path resolves under.
    public let rootURL: URL

    /// Create a gateway rooted at `rootURL`.
    public init(rootURL: URL) {
        self.rootURL = rootURL.standardizedFileURL
    }

    /// Foundation file manager used for I/O.
    ///
    /// Routed through `FileManager.default`, which Foundation documents as
    /// thread-safe for the operations this gateway performs.
    private var manager: FileManager {
        .default
    }

    /// Resolve `relativePath` against the sandbox root.
    ///
    /// The path does not have to exist. The result is the path as written, with
    /// its links not replaced. Throws when the path, or the place that its links
    /// lead to, is outside the sandbox.
    public func resolve(_ relativePath: String) throws -> URL {
        let path = try writtenPath(relativePath)
        _ = try location(of: relativePath)
        return URL(fileURLWithPath: path)
    }

    /// The absolute path as written, checked without following its links.
    private func writtenPath(_ relativePath: String) throws -> String {
        let path = SandboxPath.join(
            rootURL.path,
            relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        // The system ends a path at a null character, so the check would see another path.
        guard !relativePath.utf8.contains(0), SandboxPath.isWithin(rootURL.path, path) else {
            throw escapes(relativePath)
        }
        return path
    }

    /// The place that `relativePath` leads to when all its links are followed.
    private func location(of relativePath: String) throws -> String {
        try checkedLocation(of: writtenPath(relativePath), for: relativePath)
    }

    /// The place of the entry at `relativePath`, which can itself be a link.
    ///
    /// Follows the links in the parent path only. Refuses the root, because its
    /// entry is in a directory outside the sandbox.
    private func entryLocation(of relativePath: String) throws -> String {
        let path = try writtenPath(relativePath)
        guard !SandboxPath.isWithin(path, rootURL.path), let (parent, name) = SandboxPath.split(path) else {
            throw MojenticError.invalidArgument(
                message: "Path '\(relativePath)' is the sandbox root, "
                    + "which cannot be deleted, moved or replaced"
            )
        }
        return try checkedLocation(of: parent, for: relativePath) + "/" + name
    }

    private func checkedLocation(of path: String, for relativePath: String) throws -> String {
        guard
            let root = SandboxPath.followingLinks(rootURL.path),
            let location = SandboxPath.followingLinks(path)
        else {
            throw MojenticError.invalidArgument(message: "Path '\(relativePath)' cannot be resolved")
        }
        guard SandboxPath.isWithin(root, location) else { throw escapes(relativePath) }
        return location
    }

    private func escapes(_ relativePath: String) -> MojenticError {
        .invalidArgument(message: "Path '\(relativePath)' escapes the sandbox")
    }

    /// List entries (files + directories) directly under `relativePath`.
    ///
    /// The list has the name of every entry, also of a link that leads outside.
    public func list(_ relativePath: String) throws -> [String] {
        try manager.contentsOfDirectory(atPath: location(of: relativePath)).sorted()
    }

    /// Walk `relativePath` recursively, returning every file path relative to
    /// the sandbox root.
    ///
    /// The walk does not enter linked directories. It skips links that lead
    /// outside the sandbox, lead nowhere or form a loop.
    public func listAll(_ relativePath: String) throws -> [String] {
        let start = try writtenPath(relativePath)
        guard let entries = try manager.enumerator(atPath: location(of: relativePath)) else { return [] }
        var results: [String] = []
        while let entry = entries.nextObject() as? String {
            let path = SandboxPath.join(start, entry)
            switch entries.fileAttributes?[.type] as? FileAttributeType {
            case .typeDirectory:
                continue
            case .typeSymbolicLink where !leadsToFile(path):
                continue
            default:
                results.append(SandboxPath.relative(path, to: rootURL.path))
            }
        }
        return results.sorted()
    }

    /// Whether a link leads to an existing entry in the sandbox that is not a directory.
    private func leadsToFile(_ link: String) -> Bool {
        guard let target = try? checkedLocation(of: link, for: link) else { return false }
        var isDirectory: ObjCBool = false
        return manager.fileExists(atPath: target, isDirectory: &isDirectory) && !isDirectory.boolValue
    }

    /// Read a UTF-8 text file at `relativePath`.
    public func read(_ relativePath: String) throws -> String {
        let data = try Data(contentsOf: URL(fileURLWithPath: location(of: relativePath)))
        guard let text = String(data: data, encoding: .utf8) else {
            throw MojenticError.invalidArgument(message: "File '\(relativePath)' is not valid UTF-8")
        }
        return text
    }

    /// Write `content` to `relativePath`, creating parent directories as needed.
    ///
    /// When `relativePath` is a link, this writes its target and keeps the link.
    public func write(_ relativePath: String, content: String) throws {
        // An atomic write replaces the entry at its path, so give it the target of a link.
        let url = try URL(fileURLWithPath: location(of: relativePath))
        let parent = url.deletingLastPathComponent()
        try manager.createDirectory(at: parent, withIntermediateDirectories: true)
        guard let data = content.data(using: .utf8) else {
            throw MojenticError.invalidArgument(
                message: "Content for '\(relativePath)' is not encodable as UTF-8"
            )
        }
        try data.write(to: url, options: .atomic)
    }

    /// Delete the file or directory at `relativePath`.
    ///
    /// Deletes a link itself, and not its target. Refuses the sandbox root.
    public func delete(_ relativePath: String) throws {
        try manager.removeItem(atPath: entryLocation(of: relativePath))
    }

    /// Move/rename `from` to `to` (both relative to the sandbox root).
    ///
    /// Moves a link itself, and not its target. Refuses the sandbox root as either path.
    public func move(from: String, to destination: String) throws {
        let source = try entryLocation(of: from)
        // The move itself does not follow a link at the destination, but its fallback copy could.
        _ = try location(of: destination)
        let target = try URL(fileURLWithPath: entryLocation(of: destination))
        try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.moveItem(atPath: source, toPath: target.path)
    }

    /// Create the directory at `relativePath` (including intermediates).
    public func createDirectory(_ relativePath: String) throws {
        try manager.createDirectory(
            atPath: location(of: relativePath),
            withIntermediateDirectories: true
        )
    }

    /// Whether anything exists at `relativePath`, after its links are followed.
    public func exists(_ relativePath: String) throws -> Bool {
        try manager.fileExists(atPath: location(of: relativePath))
    }
}

// MARK: - Tools

/// List the non-recursive contents of a directory inside the sandbox.
public struct ListFilesTool: LLMTool {
    private let fs: FilesystemGateway

    /// Create the tool bound to a sandbox gateway.
    public init(fs: FilesystemGateway) {
        self.fs = fs
    }

    /// Descriptor surfaced to the LLM.
    public var descriptor: ToolDescriptor {
        ToolDescriptor(
            name: "list_files",
            description: "List files and directories directly under the given sandbox path.",
            parameters: [
                "type": "object", "properties": ["path": ["type": "string"]], "required": ["path"],
                "additionalProperties": false,
            ],
        )
    }

    /// Execute the tool.
    public func execute(arguments: JSONValue) async throws -> JSONValue {
        let path = arguments.objectValue?["path"]?.stringValue ?? "."
        let entries = try fs.list(path)
        return .array(entries.map(JSONValue.string))
    }
}

/// Recursively list every file under a sandbox path.
public struct ListAllFilesTool: LLMTool {
    private let fs: FilesystemGateway

    /// Create the tool bound to a sandbox gateway.
    public init(fs: FilesystemGateway) {
        self.fs = fs
    }

    /// Descriptor surfaced to the LLM.
    public var descriptor: ToolDescriptor {
        ToolDescriptor(
            name: "list_all_files",
            description: "Recursively list every file under the given sandbox path.",
            parameters: [
                "type": "object", "properties": ["path": ["type": "string"]], "required": ["path"],
                "additionalProperties": false,
            ],
        )
    }

    /// Execute the tool.
    public func execute(arguments: JSONValue) async throws -> JSONValue {
        let path = arguments.objectValue?["path"]?.stringValue ?? "."
        let entries = try fs.listAll(path)
        return .array(entries.map(JSONValue.string))
    }
}

/// Read a UTF-8 text file from the sandbox.
public struct ReadFileTool: LLMTool {
    private let fs: FilesystemGateway

    /// Create the tool bound to a sandbox gateway.
    public init(fs: FilesystemGateway) {
        self.fs = fs
    }

    /// Descriptor surfaced to the LLM.
    public var descriptor: ToolDescriptor {
        ToolDescriptor(
            name: "read_file",
            description: "Read a UTF-8 text file from the sandbox.",
            parameters: [
                "type": "object", "properties": ["path": ["type": "string"]], "required": ["path"],
                "additionalProperties": false,
            ],
        )
    }

    /// Execute the tool.
    public func execute(arguments: JSONValue) async throws -> JSONValue {
        guard let path = arguments.objectValue?["path"]?.stringValue else {
            throw MojenticError.invalidArgument(message: "read_file requires 'path'")
        }
        let content = try fs.read(path)
        return .string(content)
    }
}

/// Write a UTF-8 text file into the sandbox.
public struct WriteFileTool: LLMTool {
    private let fs: FilesystemGateway

    /// Create the tool bound to a sandbox gateway.
    public init(fs: FilesystemGateway) {
        self.fs = fs
    }

    /// Descriptor surfaced to the LLM.
    public var descriptor: ToolDescriptor {
        ToolDescriptor(
            name: "write_file",
            description: "Write UTF-8 content to a file in the sandbox, creating parents as needed.",
            parameters: [
                "type": "object", "properties": ["path": ["type": "string"], "content": ["type": "string"]],
                "required": ["path", "content"], "additionalProperties": false,
            ],
        )
    }

    /// Execute the tool.
    public func execute(arguments: JSONValue) async throws -> JSONValue {
        guard
            let path = arguments.objectValue?["path"]?.stringValue,
            let content = arguments.objectValue?["content"]?.stringValue
        else { throw MojenticError.invalidArgument(message: "write_file requires 'path' and 'content'") }
        try fs.write(path, content: content)
        return ["status": "ok", "path": .string(path)]
    }
}

/// Delete a file or directory inside the sandbox.
public struct DeleteFileTool: LLMTool {
    private let fs: FilesystemGateway

    /// Create the tool bound to a sandbox gateway.
    public init(fs: FilesystemGateway) {
        self.fs = fs
    }

    /// Descriptor surfaced to the LLM.
    public var descriptor: ToolDescriptor {
        ToolDescriptor(
            name: "delete_file",
            description: "Delete a file or directory inside the sandbox.",
            parameters: [
                "type": "object", "properties": ["path": ["type": "string"]], "required": ["path"],
                "additionalProperties": false,
            ],
        )
    }

    /// Execute the tool.
    public func execute(arguments: JSONValue) async throws -> JSONValue {
        guard let path = arguments.objectValue?["path"]?.stringValue else {
            throw MojenticError.invalidArgument(message: "delete_file requires 'path'")
        }
        try fs.delete(path)
        return ["status": "ok"]
    }
}

/// Move or rename a file/directory inside the sandbox.
public struct MoveFileTool: LLMTool {
    private let fs: FilesystemGateway

    /// Create the tool bound to a sandbox gateway.
    public init(fs: FilesystemGateway) {
        self.fs = fs
    }

    /// Descriptor surfaced to the LLM.
    public var descriptor: ToolDescriptor {
        ToolDescriptor(
            name: "move_file",
            description: "Move or rename a file/directory inside the sandbox.",
            parameters: [
                "type": "object", "properties": ["from": ["type": "string"], "to": ["type": "string"]],
                "required": ["from", "to"], "additionalProperties": false,
            ],
        )
    }

    /// Execute the tool.
    public func execute(arguments: JSONValue) async throws -> JSONValue {
        guard
            let from = arguments.objectValue?["from"]?.stringValue,
            let dest = arguments.objectValue?["to"]?.stringValue
        else { throw MojenticError.invalidArgument(message: "move_file requires 'from' and 'to'") }
        try fs.move(from: from, to: dest)
        return ["status": "ok"]
    }
}

/// Create a directory inside the sandbox (and any missing parents).
public struct CreateDirectoryTool: LLMTool {
    private let fs: FilesystemGateway

    /// Create the tool bound to a sandbox gateway.
    public init(fs: FilesystemGateway) {
        self.fs = fs
    }

    /// Descriptor surfaced to the LLM.
    public var descriptor: ToolDescriptor {
        ToolDescriptor(
            name: "create_directory",
            description: "Create a directory inside the sandbox (and any missing parents).",
            parameters: [
                "type": "object", "properties": ["path": ["type": "string"]], "required": ["path"],
                "additionalProperties": false,
            ],
        )
    }

    /// Execute the tool.
    public func execute(arguments: JSONValue) async throws -> JSONValue {
        guard let path = arguments.objectValue?["path"]?.stringValue else {
            throw MojenticError.invalidArgument(message: "create_directory requires 'path'")
        }
        try fs.createDirectory(path)
        return ["status": "ok"]
    }
}

/// Check whether something exists at a sandbox path.
public struct FileExistsTool: LLMTool {
    private let fs: FilesystemGateway

    /// Create the tool bound to a sandbox gateway.
    public init(fs: FilesystemGateway) {
        self.fs = fs
    }

    /// Descriptor surfaced to the LLM.
    public var descriptor: ToolDescriptor {
        ToolDescriptor(
            name: "file_exists",
            description: "Check whether anything exists at a sandbox path.",
            parameters: [
                "type": "object", "properties": ["path": ["type": "string"]], "required": ["path"],
                "additionalProperties": false,
            ],
        )
    }

    /// Execute the tool.
    public func execute(arguments: JSONValue) async throws -> JSONValue {
        guard let path = arguments.objectValue?["path"]?.stringValue else {
            throw MojenticError.invalidArgument(message: "file_exists requires 'path'")
        }
        let exists = try fs.exists(path)
        return ["exists": .bool(exists)]
    }
}

/// Convenience bundle of every file tool sharing one ``FilesystemGateway``.
public enum FileTools {
    /// Return all eight file tools wired to the supplied gateway.
    public static func bundle(for fs: FilesystemGateway) -> [any LLMTool] {
        [
            ListFilesTool(fs: fs), ListAllFilesTool(fs: fs), ReadFileTool(fs: fs), WriteFileTool(fs: fs),
            DeleteFileTool(fs: fs), MoveFileTool(fs: fs), CreateDirectoryTool(fs: fs), FileExistsTool(fs: fs),
        ]
    }
}
