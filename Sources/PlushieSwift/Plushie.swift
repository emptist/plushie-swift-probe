//===----------------------------------------------------------------------===//
//
// Minimal Swift client for the Plushie wire protocol.
//
// Purpose: prove (empirically, in CI) that the Plushie wire protocol is
// usable from Swift -- i.e. that a Swift process can drive the
// `plushie-renderer` subprocess over stdin/stdout, complete the
// handshake, send a UI tree, and receive events back.
//
// This is NOT a full Plushie SDK. It implements only what the probe
// needs, and it deliberately depends on nothing outside Foundation so
// that CI has no package-resolution step.
//
// Wire protocol reference (official, language-agnostic):
//   https://github.com/plushie-ui/plushie-rust/blob/main/docs/reference/wire-protocol.md
//
//===----------------------------------------------------------------------===//

import Foundation

// MARK: - Protocol constants

/// Wire protocol version implemented by this client.
///
/// Must match the renderer's `PROTOCOL_VERSION`; a mismatch is a fatal
/// startup error on the renderer side.
public let protocolVersion = 1

/// Per-message size cap shared with the renderer (64 MiB).
public let maxMessageSize = 67_108_864

// MARK: - Errors

public enum PlushieError: Error, CustomStringConvertible {
    case spawnFailed(String)
    case encodeFailed(String)
    case decodeFailed(String)
    case protocolMismatch(expected: Int, got: Int)
    case unexpectedMessage(String)
    case frameTooLarge(size: Int, limit: Int)
    case ioError(String)

    public var description: String {
        switch self {
        case .spawnFailed(let m): return "spawn failed: \(m)"
        case .encodeFailed(let m): return "encode failed: \(m)"
        case .decodeFailed(let m): return "decode failed: \(m)"
        case .protocolMismatch(let e, let g):
            return "protocol mismatch: expected \(e), got \(g)"
        case .unexpectedMessage(let t): return "unexpected message type: \(t)"
        case .frameTooLarge(let s, let l):
            return "frame too large: \(s) bytes (limit \(l))"
        case .ioError(let m): return "io error: \(m)"
        }
    }
}

// MARK: - JSON value

/// A minimal JSON value model.
///
/// Swift's `JSONSerialization` returns `Any`, which loses the distinction
/// between "absent" and "null" and makes tree construction awkward. The
/// protocol spec is explicit that **null means "remove this key"** in
/// `update_props`, so the distinction matters and is preserved here.
public indirect enum JSONValue: Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    /// Convenience for building a dictionary from pairs.
    public static func obj(_ pairs: [(String, JSONValue)]) -> JSONValue {
        var out: [String: JSONValue] = [:]
        for (k, v) in pairs { out[k] = v }
        return .object(out)
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let o) = self { return o }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var intValue: Int? {
        switch self {
        case .int(let i): return i
        case .double(let d): return Int(exactly: d)
        default: return nil
        }
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    /// The `"type"` discriminator of a protocol message.
    public var typeTag: String? { objectValue?["type"]?.stringValue }

    /// Serialize to a compact JSON object (one line, no newlines).
    ///
    /// The renderer auto-detects the codec from the **first byte**: `{`
    /// selects JSON. That byte must be the very first thing written on
    /// the channel -- no leading whitespace, no BOM, no stray newline.
    public func serialized() throws -> Data {
        var dict: [String: Any] = [:]
        switch self {
        case .null: return Data("null".utf8)
        case .bool(let b): dict["__raw"] = b
        case .int(let i): dict["__raw"] = i
        case .double(let d): dict["__raw"] = d
        case .string(let s): dict["__raw"] = s
        case .array(let a):
            dict["__raw"] = try a.map { try $0.anyValue() }
        case .object(let o):
            for (k, v) in o { dict[k] = try v.anyValue() }
        }
        // Unwrap the raw-scalar hack.
        if let raw = dict["__raw"], dict.count == 1 {
            return try JSONSerialization.data(
                withJSONObject: raw, options: [.fragmentsAllowed])
        }
        return try JSONSerialization.data(
            withJSONObject: dict, options: [.sortedKeys])
    }

    private func anyValue() throws -> Any {
        switch self {
        case .null: return NSNull()
        case .bool(let b): return b
        case .int(let i): return i
        case .double(let d): return d
        case .string(let s): return s
        case .array(let a): return try a.map { try $0.anyValue() }
        case .object(let o):
            var dict: [String: Any] = [:]
            for (k, v) in o { dict[k] = try v.anyValue() }
            return dict
        }
    }

    /// Parse from `JSONSerialization` output into the typed model.
    public static func parse(_ any: Any) -> JSONValue {
        switch any {
        case is NSNull:
            return .null
        case let n as NSNumber:
            // `NSNumber` erases Bool vs Int on Apple platforms, and the
            // CoreFoundation way to recover it
            // (`CFGetTypeID`/`CFBooleanGetTypeID`) does not exist on
            // Linux at all -- using it failed the Linux CI build
            // outright. The portable discriminator is the dynamic type
            // name: Darwin yields `__NSCFBoolean` for JSON booleans and
            // `__NSCFNumber` for numbers.
            //
            // This check must come BEFORE the numeric handling: an
            // `as? Bool` cast succeeds for the integers 0 and 1 too, so
            // testing that cast first silently turned the number 1 into
            // a Bool.
            if isBooleanNumber(n) { return .bool(n.boolValue) }
            let d = n.doubleValue
            if d == d.rounded() && abs(d) < 9.007199254740992e15 {
                return .int(n.intValue)
            }
            return .double(d)
        case let s as String:
            return .string(s)
        case let a as [Any]:
            return .array(a.map { parse($0) })
        case let o as [String: Any]:
            var out: [String: JSONValue] = [:]
            for (k, v) in o { out[k] = parse(v) }
            return .object(out)
        default:
            return .null
        }
    }

    /// Whether an `NSNumber` carries a Boolean rather than a number.
    ///
    /// Uses only portable API. On Darwin, `JSONSerialization` produces
    /// `__NSCFBoolean` for JSON booleans; swift-corelibs-foundation
    /// produces `NSNumber` subclasses whose description mentions
    /// "Bool". Checking the dynamic type's name works on both, and
    /// avoids CoreFoundation entirely.
    private static func isBooleanNumber(_ n: NSNumber) -> Bool {
        String(describing: type(of: n)).contains("Bool")
    }

    public static func parse(_ data: Data) throws -> JSONValue {
        let any = try JSONSerialization.jsonObject(with: data, options: [])
        return parse(any)
    }
}

// MARK: - Tree node

/// A node in the UI tree.
///
/// Wire shape (from the protocol spec):
/// ```json
/// { "id": "...", "type": "...", "props": {...}, "children": [...] }
/// ```
public struct TreeNode {
    public var id: String
    public var typeName: String
    public var props: [String: JSONValue]
    public var children: [TreeNode]

    public init(
        id: String,
        typeName: String,
        props: [String: JSONValue] = [:],
        children: [TreeNode] = []
    ) {
        self.id = id
        self.typeName = typeName
        self.props = props
        self.children = children
    }

    /// Convert to the wire representation.
    public func wireValue() -> JSONValue {
        var propsValue: [String: JSONValue] = [:]
        for (k, v) in props { propsValue[k] = v }
        return .obj([
            ("id", .string(id)),
            ("type", .string(typeName)),
            ("props", .object(propsValue)),
            ("children", .array(children.map { $0.wireValue() })),
        ])
    }
}

// MARK: - Patch operations

/// An incremental tree update.
///
/// The spec defines four ops: `replace_node`, `update_props`,
/// `insert_child`, `remove_child`. Each carries a `path` -- a sequence
/// of child indices from the root; the empty path targets the root.
public struct PatchOp {
    public var op: String
    public var path: [Int]
    public var extra: [String: JSONValue]

    public init(op: String, path: [Int], extra: [String: JSONValue] = [:]) {
        self.op = op
        self.path = path
        self.extra = extra
    }

    public func wireValue() -> JSONValue {
        var out: [String: JSONValue] = [
            "op": .string(op),
            "path": .array(path.map { .int($0) }),
        ]
        for (k, v) in extra { out[k] = v }
        return .object(out)
    }
}

// MARK: - Renderer process

/// A handle to the `plushie-renderer` subprocess.
public final class RendererProcess {
    private let process: Process
    private let input: FileHandle
    private let output: FileHandle

    /// Background reader state.
    ///
    /// **Why `readabilityHandler` and not `read(upToCount:)`.** Foundation's
    /// `Pipe` buffers up to 64 KiB, and a plain `read(upToCount:)` on the
    /// reading end does not return until that buffer fills or the writer
    /// closes. A renderer that sends a 635-byte `hello` and then waits
    /// would therefore look like it had sent *nothing*. The
    /// `readabilityHandler` path delivers bytes as they arrive.
    ///
    /// A dedicated handler thread also keeps `receive(timeout:)` from
    /// blocking the caller, so a timeout loop can actually check its
    /// deadline.
    private let queue = MessageQueue()

    /// Spawn the renderer with the given arguments.
    ///
    /// - Parameters:
    ///   - executable: path to the renderer binary.
    ///   - arguments: CLI arguments. `--mock` is protocol-only (no GPU,
    ///     no display), `--headless` renders with tiny-skia.
    public init(executable: String, arguments: [String]) throws {
        process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments

        let inPipe = Pipe()
        let outPipe = Pipe()
        // Keep stderr on a separate pipe so renderer logs never
        // contaminate the wire stream on stdout.
        let errPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = errPipe

        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty {
                let text = String(decoding: data, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    FileHandle.standardError.write(
                        Data("[renderer] \(text)\n".utf8))
                }
            }
        }

        // Wire up the wire-stream reader before launching, so no bytes
        // can be missed between spawn and handler installation.
        //
        // The partial-line buffer lives in a `final class` (reference
        // semantics) rather than being captured as a `var` by the
        // handler closure. Capturing and mutating a local `var` from a
        // concurrently-executing closure is a data race -- a warning on
        // some toolchains and a hard error under Swift 6 language mode.
        let sink = queue
        let splitter = LineSplitter()
        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                // EOF: the writer closed.
                sink.close()
                return
            }
            for line in splitter.consume(data) {
                sink.push(line)
            }
        }

        do {
            try process.run()
        } catch {
            throw PlushieError.spawnFailed(
                "could not launch \(executable): \(error)")
        }

        input = inPipe.fileHandleForWriting
        output = outPipe.fileHandleForReading
    }

    deinit {
        try? input.close()
        process.terminate()
    }

    /// Write one JSON-framed message (one line, newline terminated).
    ///
    /// The very first byte on the channel must be `{` -- the renderer
    /// uses it to pick the codec. `JSONSerialization` with `.sortedKeys`
    /// emits exactly that.
    public func send(_ value: JSONValue) throws {
        var data = try value.serialized()
        data.append(0x0A)  // newline terminator
        if data.count > maxMessageSize {
            throw PlushieError.frameTooLarge(
                size: data.count, limit: maxMessageSize)
        }
        try input.write(contentsOf: data)
    }

    /// Read one newline-delimited JSON message, waiting up to
    /// `timeout` seconds.
    ///
    /// Returns `nil` on timeout or EOF.
    public func receive(timeout: TimeInterval = 5.0) throws -> JSONValue? {
        guard let data = queue.pop(timeout: timeout) else { return nil }
        return try JSONValue.parse(data)
    }

    /// Close stdin, letting the renderer finish its loop and exit.
    public func finish() {
        try? input.close()
    }
}

// MARK: - Line splitter

/// Splits a byte stream into newline-delimited frames.
///
/// A `final class` so it can be shared by reference with a
/// concurrently-executing closure without capturing a mutable local.
/// `Sendable` because the readability handler runs off the calling
/// thread; the lock makes that safe.
final class LineSplitter: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = Data()

    /// Append `data` and return any complete lines it produced.
    func consume(_ data: Data) -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        pending.append(data)
        var lines: [Data] = []
        while let idx = pending.firstIndex(of: 0x0A) {
            let line = pending[pending.startIndex..<idx]
            pending = pending[pending.index(after: idx)...]
            if !line.isEmpty { lines.append(Data(line)) }
        }
        return lines
    }
}

// MARK: - Message queue

/// A thread-safe FIFO of raw message lines with a timed wait.
final class MessageQueue: @unchecked Sendable {
    private var items: [Data] = []
    private var isClosed = false
    private let condition = NSCondition()

    func push(_ data: Data) {
        condition.lock()
        items.append(data)
        condition.signal()
        condition.unlock()
    }

    func close() {
        condition.lock()
        isClosed = true
        condition.broadcast()
        condition.unlock()
    }

    func pop(timeout: TimeInterval) -> Data? {
        let deadline = Date().addingTimeInterval(timeout)
        condition.lock()
        while items.isEmpty && !isClosed {
            if !condition.wait(until: deadline) { break }
        }
        defer { condition.unlock() }
        if items.isEmpty { return nil }
        return items.removeFirst()
    }
}

// MARK: - Client

/// A minimal Plushie wire client.
public final class PlushieClient {
    private let renderer: RendererProcess

    public init(executable: String, arguments: [String]) throws {
        renderer = try RendererProcess(executable: executable, arguments: arguments)
    }

    /// Perform the handshake and return the renderer's `hello` message.
    ///
    /// The order matters and is easy to get wrong: the **renderer speaks
    /// first**. It emits `hello` before it reads `settings`. A client
    /// that writes `settings` and then reads will work only by luck of
    /// buffering; a client that *waits* for `hello` before writing
    /// `settings` deadlocks against a renderer that waits for `settings`
    /// before reading. The correct order is: write `settings`, then read
    /// `hello` -- the renderer's stdout is a pipe, so the `hello` it
    /// wrote is already buffered.
    @discardableResult
    public func handshake(settings: [String: JSONValue]) throws -> JSONValue {
        var settingsObj: [String: JSONValue] = settings
        settingsObj["protocol_version"] = .int(protocolVersion)

        try renderer.send(.obj([
            ("type", .string("settings")),
            ("session", .string("")),
            ("settings", .object(settingsObj)),
        ]))

        guard let hello = try renderer.receive() else {
            throw PlushieError.unexpectedMessage("<eof during handshake>")
        }
        guard hello.typeTag == "hello" else {
            throw PlushieError.unexpectedMessage(
                hello.typeTag ?? "<no type tag>")
        }
        if let v = hello.objectValue?["protocol_version"]?.intValue,
           v != protocolVersion
        {
            throw PlushieError.protocolMismatch(
                expected: protocolVersion, got: v)
        }
        return hello
    }

    /// Send a full UI tree (replaces renderer state).
    public func sendSnapshot(_ tree: TreeNode) throws {
        try renderer.send(.obj([
            ("type", .string("snapshot")),
            ("session", .string("")),
            ("tree", tree.wireValue()),
        ]))
    }

    /// Send an incremental patch.
    public func sendPatch(_ ops: [PatchOp]) throws {
        // Identical trees produce an empty op list, which the SDK
        // suppresses entirely; do the same.
        if ops.isEmpty { return }
        try renderer.send(.obj([
            ("type", .string("patch")),
            ("session", .string("")),
            ("ops", .array(ops.map { $0.wireValue() })),
        ]))
    }

    /// Send an arbitrary outbound message.
    ///
    /// The protocol spec defines many message kinds beyond the three
    /// with dedicated helpers (`settings`, `snapshot`, `patch`); this
    /// is the escape hatch for them.
    public func send(_ value: JSONValue) throws {
        try renderer.send(value)
    }

    /// Read the next inbound message, waiting up to `timeout` seconds.
    public func receive(timeout: TimeInterval = 5.0) throws -> JSONValue? {
        try renderer.receive(timeout: timeout)
    }

    /// Close the connection.
    public func finish() { renderer.finish() }
}
