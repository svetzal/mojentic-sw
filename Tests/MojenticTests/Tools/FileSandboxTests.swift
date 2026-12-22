import Foundation
@testable import Mojentic
import Testing

/// A temporary folder with a sandbox and a neighbour that the sandbox must not reach.
private struct SandboxFixture {
    let base: URL
    let root: URL
    let outside: URL

    init(linkedRoot: Bool = false) throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent(
            "mojentic-sandbox-\(UUID().uuidString)"
        )
        let realRoot = base.appendingPathComponent("root")
        root = linkedRoot ? base.appendingPathComponent("linked-root") : realRoot
        outside = base.appendingPathComponent("outside")
        for folder in [realRoot, outside] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        if linkedRoot {
            try FileManager.default.createSymbolicLink(atPath: root.path, withDestinationPath: "root")
        }
        try put("secret", at: outside.appendingPathComponent("secret.txt"))
    }

    func remove() {
        try? FileManager.default.removeItem(at: base)
    }

    var fs: FilesystemGateway {
        FilesystemGateway(rootURL: root)
    }

    /// Every entry below the outside folder, to prove that an operation left it alone.
    var outsideEntries: [String] {
        (try? FileManager.default.subpathsOfDirectory(atPath: outside.path).sorted()) ?? []
    }

    func put(_ text: String, at url: URL) throws {
        try Data(text.utf8).write(to: url)
    }

    func addFile(_ path: String, _ text: String = "text") throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try put(text, at: url)
    }

    func link(_ path: String, to target: String) throws {
        try FileManager.default.createSymbolicLink(
            atPath: root.path + "/" + path,
            withDestinationPath: target
        )
    }

    func linkTarget(_ path: String) -> String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: root.path + "/" + path)
    }
}

private func expectRefused(
    sourceLocation: SourceLocation = #_sourceLocation,
    _ operation: () throws -> Void
) {
    do {
        try operation()
        Issue.record("expected the sandbox to refuse the path", sourceLocation: sourceLocation)
    } catch MojenticError.invalidArgument {
        // Refused by the sandbox, and not by a later file error.
    } catch {
        Issue.record("wrong error: \(error)", sourceLocation: sourceLocation)
    }
}

@Suite("File sandbox: links that lead outside")
struct FileSandboxOutsideLinkTests {
    @Test("every operation refuses a path through a linked folder", arguments: ["../outside", "absolute"])
    func linkedFolder(target: String) throws {
        let box = try SandboxFixture()
        defer { box.remove() }
        try box.addFile("mine.txt")
        try box.link("out", to: target == "absolute" ? box.outside.path : target)
        let before = box.outsideEntries

        expectRefused { _ = try box.fs.resolve("out/secret.txt") }
        expectRefused { _ = try box.fs.read("out/secret.txt") }
        expectRefused { try box.fs.write("out/secret.txt", content: "changed") }
        expectRefused { try box.fs.write("out/new.txt", content: "new") }
        expectRefused { try box.fs.write("out/deep/er/new.txt", content: "new") }
        expectRefused { try box.fs.createDirectory("out/new") }
        expectRefused { try box.fs.createDirectory("out") }
        expectRefused { try box.fs.delete("out/secret.txt") }
        expectRefused { try box.fs.move(from: "out/secret.txt", to: "stolen.txt") }
        expectRefused { try box.fs.move(from: "mine.txt", to: "out/mine.txt") }
        expectRefused { try box.fs.move(from: "mine.txt", to: "out/deep/mine.txt") }
        expectRefused { _ = try box.fs.exists("out/secret.txt") }
        expectRefused { _ = try box.fs.exists("out/missing.txt") }
        expectRefused { _ = try box.fs.list("out") }
        expectRefused { _ = try box.fs.listAll("out") }

        #expect(box.outsideEntries == before)
        #expect(
            try String(contentsOf: box.outside.appendingPathComponent("secret.txt"), encoding: .utf8)
                == "secret")
        #expect(try box.fs.read("mine.txt") == "text")
    }

    @Test("a linked file is refused for reading and writing")
    func linkedFile() throws {
        let box = try SandboxFixture()
        defer { box.remove() }
        try box.link("out.txt", to: "../outside/secret.txt")

        expectRefused { _ = try box.fs.read("out.txt") }
        expectRefused { try box.fs.write("out.txt", content: "changed") }
        expectRefused { _ = try box.fs.exists("out.txt") }
        #expect(box.linkTarget("out.txt") == "../outside/secret.txt")
    }

    @Test("a dangling link outside is refused, also as a destination")
    func danglingLink() throws {
        let box = try SandboxFixture()
        defer { box.remove() }
        try box.addFile("mine.txt")
        try box.link("dangling", to: "../outside/not-yet")
        try box.link("chain", to: "dangling")

        for path in ["dangling", "chain", "dangling/below", "chain/below/deeper"] {
            expectRefused { try box.fs.write(path, content: "new") }
            expectRefused { try box.fs.createDirectory(path) }
            expectRefused { try box.fs.move(from: "mine.txt", to: path) }
            expectRefused { _ = try box.fs.exists(path) }
        }
        #expect(box.outsideEntries == ["secret.txt"])
    }

    @Test("a target that starts with the name of the sandbox is outside")
    func siblingWithSamePrefix() throws {
        let box = try SandboxFixture()
        defer { box.remove() }
        let sibling = box.base.appendingPathComponent("root-private")
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        try box.put("secret", at: sibling.appendingPathComponent("a.txt"))
        try box.link("near", to: "../root-private")

        expectRefused { _ = try box.fs.read("near/a.txt") }
    }

    @Test("a link that goes up after a missing folder is refused")
    func upAfterMissingFolder() throws {
        let box = try SandboxFixture()
        defer { box.remove() }
        try box.link("odd", to: "missing/../../outside/new.txt")

        expectRefused { try box.fs.write("odd", content: "new") }
        #expect(box.outsideEntries == ["secret.txt"])
    }

    @Test("a link in a loop is refused")
    func loop() throws {
        let box = try SandboxFixture()
        defer { box.remove() }
        try box.link("one", to: "two")
        try box.link("two", to: "one")

        expectRefused { _ = try box.fs.read("one") }
        expectRefused { try box.fs.write("one/new.txt", content: "new") }
    }

    @Test("the tools report a refused path")
    func tools() async throws {
        let box = try SandboxFixture()
        defer { box.remove() }
        try box.link("out", to: "../outside")
        await #expect(throws: MojenticError.self) {
            _ = try await ReadFileTool(fs: box.fs).execute(arguments: ["path": "out/secret.txt"])
        }
        await #expect(throws: MojenticError.self) {
            _ = try await WriteFileTool(fs: box.fs)
                .execute(arguments: ["path": "out/new.txt", "content": "new"])
        }
        #expect(box.outsideEntries == ["secret.txt"])
    }
}

@Suite("File sandbox: links as entries")
struct FileSandboxLinkEntryTests {
    @Test(
        "deleting a link leaves its target",
        arguments: [
            "../outside", "../outside/secret.txt", "../outside/missing", "loop", "kept", "kept/a.txt",
        ]
    )
    func deleteLink(target: String) throws {
        let box = try SandboxFixture()
        defer { box.remove() }
        try box.addFile("kept/a.txt")
        try box.link("loop", to: "loop")
        try box.link("entry", to: target)

        try box.fs.delete("entry/")

        #expect(box.linkTarget("entry") == nil)
        #expect(box.outsideEntries == ["secret.txt"])
        #expect(try box.fs.read("kept/a.txt") == "text")
    }

    @Test("deleting a folder leaves the targets of the links in it")
    func deleteFolderWithLinks() throws {
        let box = try SandboxFixture()
        defer { box.remove() }
        try box.addFile("folder/a.txt")
        try box.link("folder/out", to: box.outside.path)

        try box.fs.delete("folder")

        #expect(try !box.fs.exists("folder"))
        #expect(box.outsideEntries == ["secret.txt"])
    }

    @Test("moving a link moves the link, and it stays closed")
    func moveLink() throws {
        let box = try SandboxFixture()
        defer { box.remove() }
        try box.link("entry", to: box.outside.path)

        try box.fs.move(from: "entry", to: "sub/moved")

        #expect(box.linkTarget("entry") == nil)
        #expect(box.linkTarget("sub/moved") == box.outside.path)
        #expect(box.outsideEntries == ["secret.txt"])
        expectRefused { _ = try box.fs.read("sub/moved/secret.txt") }
    }
}

@Suite("File sandbox: the root itself")
struct FileSandboxRootTests {
    private static let rootPaths = [".", "", " \n", "/", "./", "sub/..", "link/.."]

    private func makeBox(linkedRoot: Bool) throws -> SandboxFixture {
        let box = try SandboxFixture(linkedRoot: linkedRoot)
        try box.addFile("sub/a.txt")
        try box.link("link", to: "sub")
        return box
    }

    /// Prove that the root, its content and a link to it are all still there.
    private func expectUntouched(_ box: SandboxFixture, linkedRoot: Bool) throws {
        #expect(try box.fs.list(".") == ["link", "sub"])
        #expect(try box.fs.read("sub/a.txt") == "text")
        let target = try? FileManager.default.destinationOfSymbolicLink(atPath: box.root.path)
        #expect(target == (linkedRoot ? "root" : nil))
    }

    @Test("the root cannot be deleted", arguments: rootPaths, [false, true])
    func delete(path: String, linkedRoot: Bool) throws {
        let box = try makeBox(linkedRoot: linkedRoot)
        defer { box.remove() }

        expectRefused { try box.fs.delete(path) }
        try expectUntouched(box, linkedRoot: linkedRoot)
    }

    @Test("the root cannot be moved", arguments: rootPaths, [false, true])
    func moveFrom(path: String, linkedRoot: Bool) throws {
        let box = try makeBox(linkedRoot: linkedRoot)
        defer { box.remove() }

        expectRefused { try box.fs.move(from: path, to: "new/moved") }
        try expectUntouched(box, linkedRoot: linkedRoot)
    }

    @Test("nothing can be moved onto the root", arguments: rootPaths, [false, true])
    func moveOnto(path: String, linkedRoot: Bool) throws {
        let box = try makeBox(linkedRoot: linkedRoot)
        defer { box.remove() }

        expectRefused { try box.fs.move(from: "sub/a.txt", to: path) }
        try expectUntouched(box, linkedRoot: linkedRoot)
    }

    @Test("the root cannot be deleted or moved through a link to its parent")
    func throughParentLink() throws {
        let box = try SandboxFixture()
        defer { box.remove() }
        try box.addFile("a.txt")
        try box.link("above", to: "..")

        expectRefused { try box.fs.delete("above/root") }
        expectRefused { try box.fs.move(from: "above/root", to: "moved") }
        #expect(try box.fs.read("a.txt") == "text")
    }

    @Test("a link to the root can be deleted, and the root stays")
    func linkToRoot() throws {
        let box = try SandboxFixture()
        defer { box.remove() }
        try box.addFile("sub/a.txt")
        try box.link("sub/up", to: "..")

        #expect(throws: (any Error).self) { try box.fs.move(from: "sub/a.txt", to: "sub/up") }
        #expect(box.linkTarget("sub/up") == "..")
        try box.fs.delete("sub/up/sub/up/")

        #expect(box.linkTarget("sub/up") == nil)
        #expect(try box.fs.read("sub/a.txt") == "text")
    }

    @Test("the tools return the refusal with its reason")
    func tools() async throws {
        let box = try makeBox(linkedRoot: false)
        defer { box.remove() }
        let isRootRefusal: @Sendable (any Error) -> Bool = { error in
            guard case MojenticError.invalidArgument(let message) = error else { return false }
            return message == "Path '.' is the sandbox root, which cannot be deleted, moved or replaced"
        }

        await #expect {
            _ = try await DeleteFileTool(fs: box.fs).execute(arguments: ["path": "."])
        } throws: {
            isRootRefusal($0)
        }
        await #expect {
            _ = try await MoveFileTool(fs: box.fs).execute(arguments: ["from": ".", "to": "new"])
        } throws: {
            isRootRefusal($0)
        }
        await #expect {
            _ = try await MoveFileTool(fs: box.fs).execute(arguments: ["from": "sub/a.txt", "to": "."])
        } throws: {
            isRootRefusal($0)
        }
        try expectUntouched(box, linkedRoot: false)
    }
}

@Suite("File sandbox: paths that stay inside")
struct FileSandboxInsideTests {
    @Test("inside links work for every operation", arguments: [false, true])
    func insideLinks(linkedRoot: Bool) throws {
        let box = try SandboxFixture(linkedRoot: linkedRoot)
        defer { box.remove() }
        try box.addFile("real/a.txt", "a")
        try box.link("relative", to: "real")
        try box.link("absolute", to: box.root.path + "/real")

        for link in ["relative", "absolute"] {
            #expect(try box.fs.read("\(link)/a.txt") == "a")
            #expect(try box.fs.list(link) == ["a.txt"])
            #expect(try box.fs.listAll(link) == ["\(link)/a.txt"])
            #expect(try !box.fs.exists("\(link)/missing.txt"))
            try box.fs.write("\(link)/new/b.txt", content: "b")
            #expect(try box.fs.read("real/new/b.txt") == "b")
            try box.fs.move(from: "\(link)/new/b.txt", to: "\(link)/c.txt")
            #expect(try box.fs.exists("real/c.txt"))
            try box.fs.delete("\(link)/c.txt")
            try box.fs.delete("\(link)/new")
            try box.fs.createDirectory("\(link)/made")
            #expect(try box.fs.list("real") == ["a.txt", "made"])
            try box.fs.delete("real/made")
        }
    }

    @Test("writing to an inside link changes its target and keeps the link")
    func writeThroughLink() throws {
        let box = try SandboxFixture()
        defer { box.remove() }
        try box.addFile("real.txt", "old")
        try box.link("link.txt", to: "real.txt")
        try box.link("new.txt", to: "folder/not-yet.txt")

        try box.fs.write("link.txt", content: "changed")
        try box.fs.write("new.txt", content: "created")

        #expect(box.linkTarget("link.txt") == "real.txt")
        #expect(try box.fs.read("real.txt") == "changed")
        #expect(box.linkTarget("new.txt") == "folder/not-yet.txt")
        #expect(try box.fs.read("folder/not-yet.txt") == "created")
    }

    @Test("a missing root is created on the first write")
    func missingRoot() throws {
        let box = try SandboxFixture()
        defer { box.remove() }
        let fs = FilesystemGateway(rootURL: box.base.appendingPathComponent("later/root"))

        #expect(try !fs.exists("a.txt"))
        try fs.write("sub/a.txt", content: "a")

        #expect(try fs.listAll(".") == ["sub/a.txt"])
    }

    @Test("resolve gives the path as written, with links not replaced")
    func resolveKeepsLinks() throws {
        let box = try SandboxFixture(linkedRoot: true)
        defer { box.remove() }
        try box.addFile("real/a.txt")
        try box.link("link", to: "real")

        #expect(try box.fs.resolve("./link/x/../a.txt").path == box.fs.rootURL.path + "/link/a.txt")
        #expect(try box.fs.resolve("").path == box.fs.rootURL.path)
    }

    @Test("an absolute path is read below the root")
    func absolutePath() throws {
        let box = try SandboxFixture()
        defer { box.remove() }
        try box.addFile("etc/hosts", "mine")

        #expect(try box.fs.read("/etc/hosts") == "mine")
    }

    @Test(
        "parent segments cannot leave the root in any operation",
        arguments: ["../outside", "a/../../outside"])
    func parentSegments(path: String) throws {
        let box = try SandboxFixture()
        defer { box.remove() }
        try box.addFile("mine.txt")

        expectRefused { _ = try box.fs.read(path + "/secret.txt") }
        expectRefused { try box.fs.write(path + "/new.txt", content: "new") }
        expectRefused { try box.fs.delete(path + "/secret.txt") }
        expectRefused { try box.fs.delete(path) }
        expectRefused { try box.fs.move(from: path + "/secret.txt", to: "stolen.txt") }
        expectRefused { try box.fs.move(from: "mine.txt", to: path + "/mine.txt") }
        #expect(box.outsideEntries == ["secret.txt"])
    }

    @Test("a path with a null character is refused")
    func nullCharacter() throws {
        let box = try SandboxFixture()
        defer { box.remove() }
        try box.addFile("a.txt")

        expectRefused { _ = try box.fs.read("a.txt\0.png") }
        expectRefused { try box.fs.delete("a.txt\0.png") }
        #expect(try box.fs.exists("a.txt"))
    }
}

@Suite("File sandbox: listing")
struct FileSandboxListingTests {
    @Test("a recursive list skips links that lead outside, nowhere or in a cycle")
    func listAllSkipsLinks() throws {
        let box = try SandboxFixture()
        defer { box.remove() }
        try box.addFile("sub/a.txt")
        try box.addFile(".hidden")
        try box.link("inside.txt", to: "sub/a.txt")
        try box.link("outside.txt", to: "../outside/secret.txt")
        try box.link("outside", to: "../outside")
        try box.link("dangling", to: "missing")
        try box.link("loop", to: "loop")
        try box.link("sub/up", to: "..")

        #expect(try box.fs.listAll(".") == [".hidden", "inside.txt", "sub/a.txt"])
        #expect(try box.fs.listAll("sub") == ["sub/a.txt"])
    }

    @Test("a recursive list keeps names that end in a space")
    func listAllKeepsSpaces() throws {
        let box = try SandboxFixture()
        defer { box.remove() }
        try box.addFile("sub/a.txt ")
        try box.link("sub/link ", to: "a.txt ")

        #expect(try box.fs.listAll("sub") == ["sub/a.txt ", "sub/link "])
    }

    @Test("a plain list shows the name of a link that leads outside")
    func listShowsNames() throws {
        let box = try SandboxFixture()
        defer { box.remove() }
        try box.link("outside", to: "../outside")

        #expect(try box.fs.list(".") == ["outside"])
    }

    @Test("a recursive list of a file or a missing folder is empty")
    func listAllWithoutFolder() throws {
        let box = try SandboxFixture()
        defer { box.remove() }
        try box.addFile("a.txt")

        #expect(try box.fs.listAll("a.txt").isEmpty)
        #expect(try box.fs.listAll("missing").isEmpty)
    }
}

@Suite("SandboxPath")
struct SandboxPathTests {
    @Test("containment compares whole segments, byte by byte")
    func containment() {
        #expect(SandboxPath.isWithin("/box", "/box"))
        #expect(SandboxPath.isWithin("/box", "/box/a"))
        #expect(SandboxPath.isWithin("/", "/a"))
        #expect(!SandboxPath.isWithin("/box", "/boxes/a"))
        #expect(!SandboxPath.isWithin("/box/a", "/box"))
        // The same letter in its composed and decomposed form names two files on Linux.
        #expect(!SandboxPath.isWithin("/caf\u{E9}", "/cafe\u{301}/a"))
    }

    @Test("a combining mark after a slash does not hide a parent segment")
    func combiningMark() {
        #expect(SandboxPath.join("/box", "a/../../\u{301}x") == "/\u{301}x")
    }

    @Test("joining removes dot and parent segments and stops at the top")
    func joining() {
        #expect(SandboxPath.join("/box", "./a//b/../c/") == "/box/a/c")
        #expect(SandboxPath.join("/box", "") == "/box")
        #expect(SandboxPath.join("/box", "../../..") == "/")
    }
}
