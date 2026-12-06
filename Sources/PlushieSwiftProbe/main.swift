//===----------------------------------------------------------------------===//
//
// Plushie Swift probe -- executable entry point.
//
// What it proves, in CI, on Linux and macOS:
//
//   1. A Swift process can spawn `plushie-renderer` and complete the
//      wire handshake (settings -> hello).
//   2. It can send a full UI tree (snapshot) and the renderer accepts it.
//   3. It can send an incremental patch and the renderer accepts it.
//   4. The renderer emits inbound messages the Swift side can decode.
//
// Exit code 0 = all assertions passed. Non-zero = a specific assertion
// failed, with the reason on stdout.
//
//===----------------------------------------------------------------------===//

import Foundation
import PlushieSwift

// MARK: - Test harness

var failures: [String] = []
var checks = 0

func check(_ condition: Bool, _ label: String, _ detail: @autoclosure () -> String = "") {
    checks += 1
    if condition {
        print("  ok   \(label)")
    } else {
        let d = detail()
        print("  FAIL \(label)\(d.isEmpty ? "" : " -- \(d)")")
        failures.append(label)
    }
    // Flush eagerly: if the process is killed by a CI timeout, buffered
    // stdout would be lost and the log would be useless.
    fflush(stdout)
}

func section(_ title: String) {
    print("\n== \(title) ==")
}

// MARK: - Locate the renderer

func findRenderer() -> String? {
    // 1. explicit override
    if let p = ProcessInfo.processInfo.environment["PLUSHIE_RENDERER"],
       FileManager.default.isExecutableFile(atPath: p)
    {
        return p
    }
    // 2. alongside the executable (CI places it there)
    let exeDir = URL(fileURLWithPath: CommandLine.arguments[0])
        .deletingLastPathComponent()
    for name in ["plushie-renderer", "plushie-renderer.exe"] {
        let candidate = exeDir.appendingPathComponent(name).path
        if FileManager.default.isExecutableFile(atPath: candidate) {
            return candidate
        }
    }
    // 3. PATH
    let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
    for dir in path.split(separator: ":") {
        for name in ["plushie-renderer", "plushie-renderer.exe"] {
            let candidate = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
    }
    return nil
}

// MARK: - Main

guard let rendererPath = findRenderer() else {
    print("FATAL: plushie-renderer not found.")
    print("  set PLUSHIE_RENDERER=/path/to/plushie-renderer")
    exit(2)
}
print("renderer: \(rendererPath)")

// `--mock` is protocol-only: no GPU, no display server. That is what
// makes this probe runnable on a headless CI runner.
let mode = ProcessInfo.processInfo.environment["PLUSHIE_MODE"] ?? "mock"
let rendererArgs: [String] = mode == "headless"
    ? ["--headless", "--json"]
    : ["--mock", "--json"]

let client: PlushieClient
do {
    client = try PlushieClient(
        executable: rendererPath, arguments: rendererArgs)
} catch {
    print("FATAL: could not start renderer: \(error)")
    exit(2)
}

// MARK: 1. Handshake

section("1. handshake (settings -> hello)")

var hello: JSONValue?
do {
    hello = try client.handshake(settings: [
        "antialiasing": .bool(true),
        "default_text_size": .double(14),
        "vsync": .bool(true),
        "scale_factor": .double(1.0),
    ])
    check(true, "handshake completed")
} catch {
    check(false, "handshake completed", "\(error)")
    client.finish()
    exit(1)
}

if let h = hello {
    let obj = h.objectValue ?? [:]
    check(
        h.typeTag == "hello", "hello message type",
        "got \(h.typeTag ?? "nil")")
    check(
        obj["protocol_version"]?.intValue == protocolVersion,
        "protocol_version == \(protocolVersion)",
        "got \(String(describing: obj["protocol_version"]))")
    check(
        obj["mode"]?.stringValue == mode,
        "renderer mode == \(mode)",
        "got \(String(describing: obj["mode"]))")
    check(
        obj["codec"]?.stringValue == "json",
        "negotiated codec == json",
        "got \(String(describing: obj["codec"]))")
    check(
        obj["widgets"]?.arrayValue != nil,
        "hello advertises widget type names")
    print("  hello: \(obj["version"]?.stringValue ?? "?") "
        + "backend=\(obj["backend"]?.stringValue ?? "?") "
        + "transport=\(obj["transport"]?.stringValue ?? "?")")
}

// MARK: 2. Snapshot

section("2. snapshot (full UI tree)")

// A minimal but real tree: a window containing a column with a text
// and a button -- enough to exercise node encoding, props and nesting.
let tree = TreeNode(
    id: "root",
    typeName: "window",
    props: ["title": .string("Swift probe")],
    children: [
        TreeNode(
            id: "root/column",
            typeName: "column",
            props: ["padding": .int(16), "spacing": .int(8)],
            children: [
                TreeNode(
                    id: "root/column/label",
                    typeName: "text",
                    props: ["content": .string("hello from swift")]),
                TreeNode(
                    id: "root/column/button",
                    typeName: "button",
                    props: ["label": .string("press me")]),
            ]),
    ])

do {
    try client.sendSnapshot(tree)
    check(true, "snapshot sent")
} catch {
    check(false, "snapshot sent", "\(error)")
    client.finish()
    exit(1)
}

// MARK: 3. Patch

section("3. patch (incremental update)")

// `insert_child` at path [0] -> the column (child 0 of root) gets a
// third child at index 2.
//
// The `path` in a patch op addresses the **parent** node, as a
// sequence of child indices from the root. The `index` field is where
// the new child goes inside that parent. (Addressing [0, 2] instead
// would mean "navigate to the column's third child", which does not
// exist yet -- the renderer rejects it as out of bounds.)
do {
    try client.sendPatch([
        PatchOp(op: "insert_child", path: [0], extra: [
            "index": .int(2),
            "node": TreeNode(
                id: "root/column/text2",
                typeName: "text",
                props: ["content": .string("added by patch")]
            ).wireValue(),
        ]),
    ])
    check(true, "insert_child patch sent")
} catch {
    check(false, "insert_child patch sent", "\(error)")
}

// An empty patch list must be suppressed entirely (spec: identical trees
// produce an empty op list, which the SDK suppresses).
do {
    try client.sendPatch([])
    check(true, "empty patch suppressed (no write)")
} catch {
    check(false, "empty patch suppressed (no write)", "\(error)")
}

// MARK: 4. Inbound messages

section("4. inbound messages")

// Drain whatever the renderer has already sent (the `hello` was
// consumed by the handshake; anything else is unsolicited and must
// still decode cleanly).
var inbound: [JSONValue] = []
let deadline = Date().addingTimeInterval(1.0)
while Date() < deadline && inbound.count < 8 {
    // `try?` flattens the double optional, so a successful read yields
    // a non-optional `JSONValue`; a nil means timeout or EOF.
    if let msg = try? client.receive(timeout: 0.3) {
        inbound.append(msg)
    }
}

print("  received \(inbound.count) unsolicited inbound message(s)")
for msg in inbound {
    let tag = msg.typeTag ?? "<none>"
    let family = msg.objectValue?["family"]?.stringValue ?? ""
    print("    type=\(tag)\(family.isEmpty ? "" : " family=\(family)")")
    check(true, "inbound message decoded (\(tag))")
}

// The renderer must not have reported a fatal error. A protocol
// violation would arrive as `{"type":"error", ...}`.
let fatal = inbound.first {
    $0.typeTag == "error"
}
check(fatal == nil, "no fatal error message from renderer",
      fatal?.objectValue?["message"]?.stringValue ?? "")

// MARK: 5. Tree query (read renderer state back)

section("5. query (read renderer state)")

do {
    try client.send(.obj([
        ("type", .string("query")),
        ("session", .string("")),
        ("id", .string("q1")),
        ("target", .string("tree")),
        ("selector", .null),
    ]))
    check(true, "query sent")
} catch {
    check(false, "query sent", "\(error)")
}

// Read until a query_response arrives (or the deadline passes).
//
// Note the ordering: the query is sent *after* the snapshot and patch,
// and only then do we read. The renderer answers a query with the tree
// it currently holds, so the response is the proof that both the
// snapshot and the patch actually landed.
var gotResponse = false
var responseTree: JSONValue?
let qDeadline = Date().addingTimeInterval(10.0)
while Date() < qDeadline && !gotResponse {
    if let msg = try? client.receive(timeout: 0.5) {
        if msg.typeTag == "query_response" {
            gotResponse = true
            responseTree = msg.objectValue?["data"]
        }
    }
}

if let treeObj = responseTree?.objectValue {
    check(true, "query_response received")
    check(treeObj["id"]?.stringValue == "root",
          "renderer reports our root node id",
          "got \(String(describing: treeObj["id"]))")
    check(treeObj["type"]?.stringValue == "window",
          "renderer reports our root node type",
          "got \(String(describing: treeObj["type"]))")

    // Walk down: root -> column -> children.
    let column = treeObj["children"]?.arrayValue?.first?.objectValue
    check(column?["id"]?.stringValue == "root/column",
          "renderer kept our column node",
          "got \(String(describing: column?["id"]))")

    let kids = column?["children"]?.arrayValue ?? []
    let kidIDs = kids.compactMap { $0.objectValue?["id"]?.stringValue }
    print("  column children: \(kidIDs)")
    check(kidIDs.count == 3,
          "renderer has 3 children (2 from snapshot + 1 from patch)",
          "got \(kidIDs.count)")
    check(kidIDs.contains("root/column/text2"),
          "the node inserted by our patch is present",
          "got \(kidIDs)")
} else {
    check(false, "query_response received",
          "no query_response within 10s")
}

// MARK: Done

client.finish()

print("\n== summary ==")
print("  \(checks - failures.count)/\(checks) checks passed")
if failures.isEmpty {
    print("PROBE_OK")
    exit(0)
} else {
    for f in failures { print("  failed: \(f)") }
    print("PROBE_FAILED")
    exit(1)
}
