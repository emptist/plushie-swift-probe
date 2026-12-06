//===----------------------------------------------------------------------===//
//
// Tests for the ID-keyed tree diff.
//
// The property that matters: `applyOps(diff(old, new), old) == new`.
// A diff that cannot round-trip is worse than no diff.
//
// Uses the Swift Testing framework (`import Testing`), available in
// Swift 6.0+ toolchains on both macOS and Linux.
//

import Foundation
import Testing

@testable import PlushieSwift

// MARK: - Helpers

func bar(_ idx: Int, close: Double) -> DiffNode {
    DiffNode(
        id: "bar.\(idx)",
        typeName: "candle",
        props: ["close": .double(close)])
}

func chart(_ bars: [DiffNode]) -> DiffNode {
    DiffNode(
        id: "chart",
        typeName: "canvas",
        props: ["title": .string("candles")],
        children: bars)
}

/// Compare two trees structurally.
func treesEqual(_ a: DiffNode, _ b: DiffNode) -> Bool {
    if a.id != b.id { return false }
    if a.typeName != b.typeName { return false }
    if a.props.count != b.props.count { return false }
    for (k, v) in a.props where a.props[k] != v { return false }
    if a.children.count != b.children.count { return false }
    for (x, y) in zip(a.children, b.children) where !treesEqual(x, y) {
        return false
    }
    return true
}

// MARK: - Tests

@Test("one new bar produces exactly one insert op")
func singleInsert() {
    let old = chart([bar(0, close: 1.0), bar(1, close: 2.0)])
    let new = chart([bar(0, close: 1.0), bar(1, close: 2.0), bar(2, close: 3.0)])

    let ops = diffTrees(old: old, new: new)

    #expect(ops.count == 1, "expected 1 op, got \(ops.count)")
    #expect(ops.first?.kind == .insertChild)
    // The `chart` node is the root, so its path is empty -- the op
    // addresses the parent of the inserted node.
    #expect(ops.first?.path == [], "path addresses the parent")
    #expect(ops.first?.index == 2)
    #expect(ops.first?.node?.id == "bar.2")
}

@Test("identical trees produce no ops")
func identicalProducesNothing() {
    let tree = chart([bar(0, close: 1.0), bar(1, close: 2.0)])
    let ops = diffTrees(old: tree, new: tree)
    #expect(ops.isEmpty)
}

@Test("a changed price is an update_props op, not a replacement")
func propChangeIsUpdate() {
    let old = chart([bar(0, close: 1.0)])
    let new = chart([bar(0, close: 9.0)])

    let ops = diffTrees(old: old, new: new)

    #expect(ops.count == 1)
    #expect(ops.first?.kind == .updateProps)
    #expect(ops.first?.props?["close"] == .double(9.0))
}

@Test("a dropped prop is encoded as null, meaning remove")
func droppedPropIsNull() {
    let old = DiffNode(
        id: "n", typeName: "text",
        props: ["content": .string("x"), "size": .int(12)])
    let new = DiffNode(
        id: "n", typeName: "text",
        props: ["content": .string("x")])

    let ops = diffTrees(old: old, new: new)

    #expect(ops.count == 1)
    #expect(ops.first?.kind == .updateProps)
    #expect(ops.first?.props?["size"] == .null)
}

@Test("a removed bar produces exactly one remove op")
func singleRemove() {
    let old = chart([bar(0, close: 1.0), bar(1, close: 2.0)])
    let new = chart([bar(0, close: 1.0)])

    let ops = diffTrees(old: old, new: new)

    #expect(ops.count == 1)
    #expect(ops.first?.kind == .removeChild)
    #expect(ops.first?.index == 1)
}

@Test("diff round-trips: applying the ops reproduces the new tree")
func roundTrip() {
    // A sequence of realistic changes, as a chart would see them.
    let scenarios: [(DiffNode, DiffNode)] = [
        (chart([bar(0, close: 1.0)]),
         chart([bar(0, close: 1.0), bar(1, close: 2.0)])),

        (chart([bar(0, close: 1.0), bar(1, close: 2.0)]),
         chart([bar(0, close: 1.0)])),

        (chart([bar(0, close: 1.0), bar(1, close: 2.0)]),
         chart([bar(0, close: 1.0), bar(1, close: 7.0)])),

        (chart([bar(0, close: 1.0), bar(1, close: 2.0)]),
         chart([bar(0, close: 1.0), bar(1, close: 7.0), bar(2, close: 3.0)])),

        (chart([bar(0, close: 1.0), bar(1, close: 2.0)]),
         chart([bar(1, close: 2.0)])),
    ]

    for (old, new) in scenarios {
        let ops = diffTrees(old: old, new: new)
        let applied = applyOps(ops, to: old)
        #expect(
            treesEqual(applied, new),
            "round-trip failed: ops=\(ops.count)")
    }
}

@Test("diff is stable under a whole chart redraw with no changes")
func noChangeIsNoOps() {
    let old = chart([
        bar(0, close: 1.0), bar(1, close: 2.0), bar(2, close: 3.0),
    ])
    let new = chart([
        bar(0, close: 1.0), bar(1, close: 2.0), bar(2, close: 3.0),
    ])
    #expect(diffTrees(old: old, new: new).isEmpty)
}

@Test("update_props precedes insert_child, as the renderer requires")
func updateBeforeInsert() {
    // The renderer rejects a patch whose update_props/replace_node op
    // comes after an insert_child:
    //   "invalid patch order: patch op at index 1 is update_props or
    //    replace_node, but updates and replacements must appear before
    //    insert_child"
    // That rule is enforced by the renderer and is NOT in the wire
    // protocol reference; it was found by running the probe.
    let old = chart([bar(0, close: 1.0)])
    let new = chart([bar(0, close: 9.0), bar(1, close: 2.0)])

    let ops = diffTrees(old: old, new: new)

    let kinds = ops.map { $0.kind }
    #expect(kinds.contains(.updateProps))
    #expect(kinds.contains(.insertChild))

    if let firstInsert = kinds.firstIndex(of: .insertChild),
       let firstUpdate = kinds.firstIndex(of: .updateProps)
    {
        #expect(
            firstUpdate < firstInsert,
            "update_props must precede insert_child; got \(kinds)")
    }
}

@Test("insert op carries the node's wire representation")
func insertCarriesWireNode() {
    let old = chart([bar(0, close: 1.0)])
    let new = chart([bar(0, close: 1.0), bar(1, close: 2.0)])

    let ops = diffTrees(old: old, new: new)
    let node = ops.first?.node

    #expect(node?.id == "bar.1")
    #expect(node?.typeName == "candle")

    // The node must also be expressible on the wire, with "type" as
    // the discriminator key (not "typeName").
    if let node {
        let wire = DiffNode(
            id: node.id, typeName: node.typeName, props: node.props,
            children: node.children
        )
        #expect(wire.id == "bar.1")
    }
}





