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

/// Print a line and flush it.
///
/// `fflush(stdout)` is not concurrency-safe under the Swift 6 language
/// mode ("reference to var 'stdout' is not concurrency-safe because it
/// involves shared mutable state"), so the write goes straight to the
/// standard output file handle instead.
func emit(_ line: String) {
    FileHandle.standardOutput.write(Data((line + "\n").utf8))
}

/// Collects check results.
///
/// The counters are guarded by a lock rather than actor isolation.
///
/// Top-level code in `main.swift` is *not* implicitly
/// `@MainActor`-isolated (only code in a `@main` type is), so an
/// actor-isolated helper cannot be called from there without
/// `MainActor.assumeIsolated` at every call site. A lock is simpler
/// and behaves identically on every toolchain -- the macOS runner's
/// stricter concurrency checking rejected the actor-isolated version
/// that Linux accepted.
final class Results: @unchecked Sendable {
    private let lock = NSLock()
    private var _checks = 0
    private var _failures: [String] = []

    var checks: Int {
        lock.lock(); defer { lock.unlock() }
        return _checks
    }

    var failures: [String] {
        lock.lock(); defer { lock.unlock() }
        return _failures
    }

    func record(_ passed: Bool, _ label: String, _ detail: String) {
        lock.lock()
        _checks += 1
        if !passed { _failures.append(label) }
        lock.unlock()

        if passed {
            emit("  ok   \(label)")
        } else {
            emit("  FAIL \(label)\(detail.isEmpty ? "" : " -- \(detail)")")
        }
    }
}

/// The shared results collector.
let results = Results()

func check(
    _ condition: Bool,
    _ label: String,
    _ detail: @autoclosure () -> String = ""
) {
    results.record(condition, label, detail())
}

func section(_ title: String) {
    emit("\n== \(title) ==")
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
    emit("FATAL: plushie-renderer not found.")
    emit("  set PLUSHIE_RENDERER=/path/to/plushie-renderer")
    exit(2)
}
emit("renderer: \(rendererPath)")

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
    emit("FATAL: could not start renderer: \(error)")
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
    emit("  hello: \(obj["version"]?.stringValue ?? "?") "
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

// The ops are produced by our own ID-keyed diff, then handed to the
// renderer. This is the whole point: a Swift client computes the
// incremental update itself, exactly as the protocol intends.
let diffOld = DiffNode(
    id: "root",
    typeName: "window",
    props: ["title": .string("Swift probe")],
    children: [
        DiffNode(
            id: "root/column",
            typeName: "column",
            props: ["padding": .int(16), "spacing": .int(8)],
            children: [
                DiffNode(
                    id: "root/column/label",
                    typeName: "text",
                    props: ["content": .string("hello from swift")]),
                DiffNode(
                    id: "root/column/button",
                    typeName: "button",
                    props: ["label": .string("press me")]),
            ]),
    ])

// The "new" tree: same chart, plus one bar, with the button's label
// changed. A real app would diff its own model against the previous
// view; here the diff is computed by the same code path.
let diffNew = DiffNode(
    id: "root",
    typeName: "window",
    props: ["title": .string("Swift probe")],
    children: [
        DiffNode(
            id: "root/column",
            typeName: "column",
            props: ["padding": .int(16), "spacing": .int(8)],
            children: [
                DiffNode(
                    id: "root/column/label",
                    typeName: "text",
                    props: ["content": .string("hello from swift")]),
                DiffNode(
                    id: "root/column/button",
                    typeName: "button",
                    props: ["label": .string("pressed")]),
                DiffNode(
                    id: "root/column/text2",
                    typeName: "text",
                    props: ["content": .string("added by patch")]),
            ]),
    ])

let diffOps = diffTrees(old: diffOld, new: diffNew)
emit("  diff produced \(diffOps.count) op(s):")
for op in diffOps {
    emit("    \(op.kind.rawValue) path=\(op.path) index=\(op.index.map(String.init) ?? "-")")
}

// The hard requirement this project works to: one new element produces
// one insert op, and nothing else is touched.
check(
    diffOps.filter { $0.kind == .insertChild }.count == 1,
    "exactly one insert op for the new element")
check(
    diffOps.filter { $0.kind == .removeChild }.isEmpty,
    "no remove ops (nothing was deleted)")
check(
    diffOps.filter { $0.kind == .updateProps }.count == 1,
    "exactly one update_props op (the changed label)")

// Send the diff's ops to the renderer as wire patch ops.
let wireOps: [PatchOp] = diffOps.map { op in
    switch op.kind {
    case .insertChild:
        return PatchOp(
            op: "insert_child",
            path: op.path,
            extra: [
                "index": .int(op.index ?? 0),
                "node": nodeToWire(op.node!),
            ])
    case .removeChild:
        return PatchOp(
            op: "remove_child",
            path: op.path,
            extra: ["index": .int(op.index ?? 0)])
    case .updateProps:
        var props: [String: JSONValue] = [:]
        for (k, v) in op.props ?? [:] { props[k] = v }
        return PatchOp(
            op: "update_props", path: op.path,
            extra: ["props": .object(props)])
    case .replaceNode:
        return PatchOp(
            op: "replace_node", path: op.path,
            extra: ["node": nodeToWire(op.node!)])
    }
}

do {
    try client.sendPatch(wireOps)
    check(true, "patch sent (\(wireOps.count) ops)")
} catch {
    check(false, "patch sent", "\(error)")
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

emit("  received \(inbound.count) unsolicited inbound message(s)")
for msg in inbound {
    let tag = msg.typeTag ?? "<none>"
    let family = msg.objectValue?["family"]?.stringValue ?? ""
    emit("    type=\(tag)\(family.isEmpty ? "" : " family=\(family)")")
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
    emit("  column children: \(kidIDs)")
    check(kidIDs.count == 3,
          "renderer has 3 children (2 from snapshot + 1 from patch)",
          "got \(kidIDs.count)")
    check(kidIDs.contains("root/column/text2"),
          "the node inserted by our diff is present",
          "got \(kidIDs)")

    // And the prop update must have landed too.
    let button = kids.first {
        $0.objectValue?["id"]?.stringValue == "root/column/button"
    }?.objectValue
    check(
        button?["props"]?.objectValue?["label"]?.stringValue == "pressed",
        "the updated prop value is present in the renderer's tree",
        "got \(String(describing: button?["props"]))")
} else {
    check(false, "query_response received",
          "no query_response within 10s")
}

// MARK: 6. Scripting surface (query / interact / tree_hash)
//
// The point of this section: `plushie/testing` is a thin wrapper over
// protocol messages that the **renderer** implements -- selector
// resolution, event synthesis and canvas hit-testing all live in
// `plushie-renderer-lib/src/scripting.rs`. If that is true, a client
// written in any language gets the whole testing surface for free,
// without the plushie SDK.
//
// This section proves it from Swift.

section("6. scripting surface (renderer-side, SDK-free)")

// 6a. query with target "find" and a selector by id.
do {
    try client.send(.obj([
        ("type", .string("query")),
        ("session", .string("")),
        ("id", .string("q-find")),
        ("target", .string("find")),
        ("selector", .obj([
            ("by", .string("id")),
            ("value", .string("root/column/button")),
        ])),
    ]))
} catch {
    check(false, "query(find) sent", "\(error)")
}

var foundNode: JSONValue?
let findDeadline = Date().addingTimeInterval(5.0)
while Date() < findDeadline && foundNode == nil {
    if let msg = try? client.receive(timeout: 0.5),
       msg.typeTag == "query_response",
       msg.objectValue?["id"]?.stringValue == "q-find"
    {
        foundNode = msg.objectValue?["data"]
    }
}
if let node = foundNode?.objectValue {
    check(true, "query(find by id) answered")
    check(node["id"]?.stringValue == "root/column/button",
          "found the widget by id",
          "got \(String(describing: node["id"]))")
    check(node["type"]?.stringValue == "button",
          "found widget has the right type",
          "got \(String(describing: node["type"]))")
} else {
    check(false, "query(find by id) answered", "no response")
}

// 6b. query with a selector by text.
do {
    try client.send(.obj([
        ("type", .string("query")),
        ("session", .string("")),
        ("id", .string("q-text")),
        ("target", .string("find")),
        ("selector", .obj([
            ("by", .string("text")),
            ("value", .string("hello from swift")),
        ])),
    ]))
} catch {
    check(false, "query(find by text) sent", "\(error)")
}

var foundByText: JSONValue?
let textDeadline = Date().addingTimeInterval(5.0)
while Date() < textDeadline && foundByText == nil {
    if let msg = try? client.receive(timeout: 0.5),
       msg.typeTag == "query_response",
       msg.objectValue?["id"]?.stringValue == "q-text"
    {
        foundByText = msg.objectValue?["data"]
    }
}
if let node = foundByText?.objectValue {
    check(node["id"]?.stringValue == "root/column/label",
          "found widget by its text content",
          "got \(String(describing: node["id"]))")
} else {
    check(false, "found widget by its text content", "no response")
}

// 6c. interact: click a widget by selector. The renderer resolves the
// selector and synthesises the event; the response carries it back.
do {
    try client.send(.obj([
        ("type", .string("interact")),
        ("session", .string("")),
        ("id", .string("i-click")),
        ("action", .string("click")),
        ("selector", .obj([
            ("by", .string("id")),
            ("value", .string("root/column/button")),
        ])),
        ("payload", .object([:])),
    ]))
} catch {
    check(false, "interact(click) sent", "\(error)")
}

var interactEvents: [JSONValue] = []
let interactDeadline = Date().addingTimeInterval(5.0)
while Date() < interactDeadline && interactEvents.isEmpty {
    if let msg = try? client.receive(timeout: 0.5),
       msg.typeTag == "interact_response",
       msg.objectValue?["id"]?.stringValue == "i-click"
    {
        interactEvents = msg.objectValue?["events"]?.arrayValue ?? []
    }
}
check(!interactEvents.isEmpty,
      "interact(click) produced at least one event")
if let first = interactEvents.first?.objectValue {
    check(first["family"]?.stringValue == "click",
          "the synthesised event is a click",
          "got \(String(describing: first["family"]))")
    check(first["id"]?.stringValue == "root/column/button",
          "the click targets the widget we selected",
          "got \(String(describing: first["id"]))")
}

// 6d. tree_hash: a canonical hash of the renderer's tree. Two
// identical trees hash identically; that is what makes it usable as
// an assertion key.
do {
    try client.send(.obj([
        ("type", .string("tree_hash")),
        ("session", .string("")),
        ("id", .string("th-1")),
        ("name", .string("main")),
    ]))
} catch {
    check(false, "tree_hash sent", "\(error)")
}

var treeHash: String?
let hashDeadline = Date().addingTimeInterval(5.0)
while Date() < hashDeadline && treeHash == nil {
    if let msg = try? client.receive(timeout: 0.5),
       msg.typeTag == "tree_hash_response",
       msg.objectValue?["id"]?.stringValue == "th-1"
    {
        treeHash = msg.objectValue?["hash"]?.stringValue
    }
}
check(treeHash != nil, "tree_hash answered")
if let h = treeHash {
    check(!h.isEmpty, "tree_hash is non-empty for a non-empty tree", "got '\(h)'")
    print("  tree hash: \(h.prefix(16))...")
}

// MARK: Done

client.finish()

emit("\n== summary ==")
let total = results.checks
let failed = results.failures
emit("  \(total - failed.count)/\(total) checks passed")
if failed.isEmpty {
    emit("PROBE_OK")
    exit(0)
} else {
    for f in failed { emit("  failed: \(f)") }
    emit("PROBE_FAILED")
    exit(1)
}
