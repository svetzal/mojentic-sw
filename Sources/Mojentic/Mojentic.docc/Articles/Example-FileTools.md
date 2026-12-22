#  Example — File Tools

Reference implementation of sandbox-rooted filesystem access for LLM
tool calls.

## Overview

> Important: The file tools shipped with Mojentic are **reference
> implementations, not a core library feature**. Use them directly when
> they fit your sandboxing model, or read them as a template for building
> your own tools.

The `FileTools` cluster pairs a single ``FilesystemGateway`` (a
sandbox-rooted wrapper around `FileManager`) with eight ``LLMTool``
implementations: list, recursive list, read, write, delete, move,
create-directory, and exists. Every path supplied by the LLM resolves
relative to the sandbox root, also an absolute path: `/notes/a.txt` is
`notes/a.txt` in the sandbox.

## Security

The gateway refuses a path that leads outside the sandbox with
``MojenticError/invalidArgument(message:)``. It checks the path as written, and
again after it follows the symbolic links in it. This includes the paths of new
files and folders.

Symbolic links that stay inside the sandbox work:

- Reading, writing and listing follow a link. A write changes the target and
  keeps the link.
- Deleting and moving act on the link itself, and not on its target. You can
  thus also delete a link that leads outside.
- Deleting and moving refuse the sandbox root itself, for example `.`, `/` or an
  empty path. Nothing can be moved onto the root.
- `list_all_files` lists a link to a file in the sandbox. It does not enter
  linked folders, and it skips links that lead outside, lead nowhere or form a
  loop.
- `list_files` shows the name of every entry, also of a link that leads outside.
  The target stays closed.

The sandbox has these limits:

- The gateway checks a path and then uses it. Another process that can change
  the sandbox can put a link there between the two steps.
- A hard link to an outside file looks like any other file.

If untrusted processes can write to the directory, use the isolation of the
operating system too, such as a container.

## Wiring up

```swift
import Mojentic

let root = URL(fileURLWithPath: "/tmp/agent-workspace")
let fs = FilesystemGateway(rootURL: root)
let tools = FileTools.bundle(for: fs)
let broker = LLMBroker(gateway: OpenAIGateway(apiKey: key))
let response = try await broker.complete(
    model: "gpt-4o-mini",
    messages: [
        .system("Use the file tools to inspect the project."),
        .user("Read the README.md and summarise it."),
    ],
    tools: tools
)
```

`FileTools.bundle(for:)` returns the full eight-tool set bound to one
gateway instance. Pick a smaller subset if the model only needs read
access:

```swift
let tools: [any LLMTool] = [
    ListFilesTool(fs: fs),
    ReadFileTool(fs: fs),
]
```

## Customising / extending

To author your own filesystem tool, conform to ``LLMTool`` and reuse the
``FilesystemGateway`` for path resolution:

```swift
struct CopyFileTool: LLMTool {
    let fs: FilesystemGateway

    var descriptor: ToolDescriptor {
        ToolDescriptor(
            name: "copy_file",
            description: "Copy a file from one sandbox path to another.",
            parameters: [
                "type": "object",
                "properties": [
                    "from": ["type": "string"],
                    "to": ["type": "string"],
                ],
                "required": ["from", "to"],
                "additionalProperties": false,
            ]
        )
    }

    func execute(arguments: JSONValue) async throws -> JSONValue {
        let from = try fs.resolve(arguments.objectValue?["from"]?.stringValue ?? "")
        let to = try fs.resolve(arguments.objectValue?["to"]?.stringValue ?? "")
        try FileManager.default.copyItem(at: from, to: to)
        return ["copied": .bool(true)]
    }
}
```

The gateway's `resolve(_:)` checks the path and its links before you touch the
underlying filesystem. It returns the path as written, with its links not
replaced.

## See Also

- ``FilesystemGateway``
- ``ListFilesTool``
- ``ReadFileTool``
- ``WriteFileTool``
- ``FileTools``
