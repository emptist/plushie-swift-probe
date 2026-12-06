//===----------------------------------------------------------------------===//
//
// Tests for the wire-protocol layer.
//
// These exist to pin down behaviour that differs between platforms.
// The Bool-vs-Int discrimination in particular: `NSNumber` erases the
// distinction on Apple platforms, and the CoreFoundation way to
// recover it (`CFGetTypeID`/`CFBooleanGetTypeID`) does not exist on
// Linux at all -- it failed the Linux CI build outright.
//
//===----------------------------------------------------------------------===//

import Foundation
import Testing

@testable import PlushieSwift

@Test("JSON booleans are not confused with the integers 0 and 1")
func boolIsNotInt() {
    let json = #"{"t": true, "f": false, "one": 1, "zero": 0}"#
    let value = try! JSONValue.parse(Data(json.utf8))
    let obj = value.objectValue!

    #expect(obj["t"] == .bool(true))
    #expect(obj["f"] == .bool(false))
    #expect(obj["one"] == .int(1))
    #expect(obj["zero"] == .int(0))
}

@Test("numbers keep their kind: integers stay Int, fractions stay Double")
func numberKinds() {
    let json = #"{"i": 42, "d": 2.5, "neg": -7}"#
    let value = try! JSONValue.parse(Data(json.utf8))
    let obj = value.objectValue!

    #expect(obj["i"] == .int(42))
    #expect(obj["d"] == .double(2.5))
    #expect(obj["neg"] == .int(-7))
}

@Test("nested structures round-trip")
func nestedRoundTrip() {
    let json = #"{"a": [1, "two", true], "b": {"c": null}}"#
    let value = try! JSONValue.parse(Data(json.utf8))

    #expect(value.objectValue?["a"]?.arrayValue?.count == 3)
    #expect(value.objectValue?["a"]?.arrayValue?[1] == .string("two"))
    #expect(value.objectValue?["b"]?.objectValue?["c"] == .null)

    // Re-serialize and parse again: must be identical.
    let again = try! JSONValue.parse(try! value.serialized())
    #expect(again == value)
}

@Test("the serialized form starts with '{', which is how the renderer picks JSON")
func serializedStartsWithBrace() {
    let value = JSONValue.obj([
        ("type", .string("settings")),
        ("session", .string("")),
        ("settings", .object(["protocol_version": .int(1)])),
    ])
    let data = try! value.serialized()
    #expect(data.first == Character("{").asciiValue)
}

@Test("a tree node serializes with 'type' as the discriminator key")
func nodeWireShape() {
    let node = TreeNode(
        id: "root/label",
        typeName: "text",
        props: ["content": .string("hi")])
    let wire = node.wireValue()
    let obj = wire.objectValue!

    #expect(obj["id"] == .string("root/label"))
    #expect(obj["type"] == .string("text"))
    #expect(obj["props"]?.objectValue?["content"] == .string("hi"))
    #expect(obj["children"]?.arrayValue?.isEmpty == true)
}

@Test("protocol version matches the renderer's")
func protocolVersionIsOne() {
    // The renderer rejects a mismatched version at startup, and the
    // public wire-protocol reference states the renderer expects 1.
    #expect(protocolVersion == 1)
}
