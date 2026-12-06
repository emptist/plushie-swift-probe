//===----------------------------------------------------------------------===//
//
// ID-keyed tree diff, in Swift.
//
// This is the piece the Plushie SDK does for you and that a Swift
// client would have to own. The official protocol spec defines four
// patch ops (`replace_node`, `update_props`, `insert_child`,
// `remove_child`), each carrying a `path` of child indices from the
// root.
//
// Question this file answers: can the incremental behaviour this
// project treats as a hard requirement -- "one new bar produces one
// insert op, and nothing else changes" -- be reproduced in Swift
// without depending on plushie?
//
// The algorithm mirrors what the wire protocol needs, not what any
// particular SDK implements:
//
//   * Nodes are addressed by their **stable id**, never by position.
//   * A node present in the new tree but not the old one is an
//     `insert_child` at its parent's path.
//   * A node present in the old tree but not the new one is a
//     `remove_child` at its parent's path.
//   * A node present in both, whose props differ, is an
//     `update_props` (a merge; `null` removes a key).
//
// Paths are recomputed against the **new** tree, because the ops are
// applied in order to a tree that is being brought up to date.
//
//===----------------------------------------------------------------------===//

import Foundation

// MARK: - Model

/// A node with a stable identity, mirroring the wire shape.
public struct DiffNode {
    public var id: String
    public var typeName: String
    public var props: [String: JSONValue]
    public var children: [DiffNode]

    public init(
        id: String,
        typeName: String,
        props: [String: JSONValue] = [:],
        children: [DiffNode] = []
    ) {
        self.id = id
        self.typeName = typeName
        self.props = props
        self.children = children
    }
}

/// A computed patch operation, in wire terms.
public struct DiffOp {
    public enum Kind: String {
        case insertChild = "insert_child"
        case removeChild = "remove_child"
        case updateProps = "update_props"
        case replaceNode = "replace_node"
    }

    public var kind: Kind
    /// Child indices from the root, addressing the **parent** node.
    public var path: [Int]
    public var index: Int?
    public var node: DiffNode?
    public var props: [String: JSONValue]?

    public init(
        kind: Kind,
        path: [Int],
        index: Int? = nil,
        node: DiffNode? = nil,
        props: [String: JSONValue]? = nil
    ) {
        self.kind = kind
        self.path = path
        self.index = index
        self.node = node
        self.props = props
    }
}

// MARK: - Wire representation

/// Convert a `DiffNode` to its wire representation.
///
/// The wire shape uses `"type"` as the discriminator key (not
/// `typeName`), and `props` / `children` are always present.
public func nodeToWire(_ node: DiffNode) -> JSONValue {
    var props: [String: JSONValue] = [:]
    for (k, v) in node.props { props[k] = v }
    return .obj([
        ("id", .string(node.id)),
        ("type", .string(node.typeName)),
        ("props", .object(props)),
        ("children", .array(node.children.map { nodeToWire($0) })),
    ])
}

// MARK: - Diff

/// Compute the ops that turn `old` into `new`.
public func diffTrees(old: DiffNode, new: DiffNode) -> [DiffOp] {
    var ops: [DiffOp] = []

    // Index both trees by id, remembering each node's parent path and
    // the id of its parent node.
    var oldIndex: [String: DiffNode] = [:]
    var oldParentPath: [String: [Int]] = [:]
    var oldParentId: [String: String] = [:]
    var oldNodePath: [String: [Int]] = [:]
    collect(
        old, path: [], into: &oldIndex,
        parents: &oldParentPath, parentIds: &oldParentId,
        nodePaths: &oldNodePath)

    var newIndex: [String: DiffNode] = [:]
    var newParentPath: [String: [Int]] = [:]
    var newParentId: [String: String] = [:]
    var newNodePath: [String: [Int]] = [:]
    collect(
        new, path: [], into: &newIndex,
        parents: &newParentPath, parentIds: &newParentId,
        nodePaths: &newNodePath)

    // Prop updates for surviving nodes.
    //
    // `update_props` addresses the node **being updated**, so it needs
    // that node's own path -- not its parent's path. `nodePath` holds
    // exactly that.
    //
    // These are collected separately and appended *before* the
    // insertions, because the renderer requires it: "updates and
    // replacements must appear before insert_child". That ordering
    // rule is enforced by the renderer, not documented in the wire
    // protocol reference -- it was found by running the probe.
    var updateOps: [DiffOp] = []
    for (id, newNode) in newIndex.sorted(by: { $0.key < $1.key }) {
        guard let oldNode = oldIndex[id] else { continue }
        let changed = mergedProps(from: oldNode.props, to: newNode.props)
        if !changed.isEmpty {
            updateOps.append(
                DiffOp(
                    kind: .updateProps,
                    path: newNodePath[id] ?? [],
                    props: changed))
        }
    }

    // Removals first, deepest-first, so indices stay valid while the
    // old tree shrinks.
    var removed = oldIndex.keys.filter { newIndex[$0] == nil }
    removed.sort { lhs, rhs in
        let lp = oldParentPath[lhs] ?? []
        let rp = oldParentPath[rhs] ?? []
        if lp.count != rp.count { return lp.count > rp.count }
        return lp.lexicographicallyPrecedes(rp)
    }
    var removeOps: [DiffOp] = []
    for id in removed {
        guard let parentPath = oldParentPath[id],
              let parentId = oldParentId[id],
              let parent = oldIndex[parentId]
        else { continue }
        let idx = (parent.children.firstIndex { $0.id == id }) ?? 0
        removeOps.append(
            DiffOp(kind: .removeChild, path: parentPath, index: idx))
    }

    // Insertions, shallowest-first.
    var added = newIndex.keys.filter { oldIndex[$0] == nil }
    added.sort { lhs, rhs in
        let lp = newParentPath[lhs] ?? []
        let rp = newParentPath[rhs] ?? []
        if lp.count != rp.count { return lp.count < rp.count }
        return lp.lexicographicallyPrecedes(rp)
    }
    var insertOps: [DiffOp] = []
    for id in added {
        guard let parentPath = newParentPath[id],
              let parentId = newParentId[id],
              let parent = newIndex[parentId],
              let node = newIndex[id]
        else { continue }
        let idx = parent.children.firstIndex { $0.id == id } ?? 0
        insertOps.append(
            DiffOp(kind: .insertChild, path: parentPath, index: idx, node: node))
    }

    // The renderer enforces this order:
    //   "updates and replacements must appear before insert_child"
    // Removals go first (they shrink the tree), then updates, then
    // insertions.
    ops = removeOps + updateOps + insertOps
    return ops
}

/// Props that differ, expressed as a merge patch.
///
/// A key whose new value is `null` means "remove this key" -- the
/// protocol spec is explicit that `update_props` uses null that way.
private func mergedProps(
    from old: [String: JSONValue],
    to new: [String: JSONValue]
) -> [String: JSONValue] {
    var out: [String: JSONValue] = [:]
    for (key, newValue) in new {
        let oldValue = old[key]
        if oldValue == nil || oldValue != newValue {
            out[key] = newValue
        }
    }
    // Keys dropped entirely are removals.
    for key in old.keys where new[key] == nil {
        out[key] = .null
    }
    return out
}

/// Walk the tree, recording each node, its parent path, its parent's id
/// and its own path.
private func collect(
    _ node: DiffNode,
    path: [Int],
    into index: inout [String: DiffNode],
    parents: inout [String: [Int]],
    parentIds: inout [String: String],
    nodePaths: inout [String: [Int]]
) {
    index[node.id] = node
    nodePaths[node.id] = path
    for (i, child) in node.children.enumerated() {
        parents[child.id] = path
        // The parent of `child` is `node`.
        parentIds[child.id] = node.id
        collect(
            child, path: path + [i], into: &index,
            parents: &parents, parentIds: &parentIds,
            nodePaths: &nodePaths)
    }
}

// MARK: - Applying

/// Apply ops to a tree, producing the new tree.
///
/// This exists so the diff can be **verified**, not just generated: a
/// diff that cannot round-trip is worthless.
public func applyOps(_ ops: [DiffOp], to tree: DiffNode) -> DiffNode {
    var working = tree

    // Group by target path and apply deepest-first for removals.
    for op in ops.sorted(by: { a, b in
        if a.path.count != b.path.count { return a.path.count > b.path.count }
        return a.path.lexicographicallyPrecedes(b.path)
    }) {
        switch op.kind {
        case .removeChild:
            guard let idx = op.index else { continue }
            working = removeChild(at: op.path, index: idx, from: working)
        case .insertChild:
            guard let idx = op.index, let node = op.node else { continue }
            working = insertChild(at: op.path, index: idx, node: node, into: working)
        case .updateProps:
            guard let props = op.props else { continue }
            working = updateProps(at: op.path, props: props, in: working)
        case .replaceNode:
            guard let node = op.node else { continue }
            working = replaceNode(at: op.path, with: node, in: working)
        }
    }
    return working
}

private func nodeAt(_ path: [Int], in tree: DiffNode) -> DiffNode? {
    if path.isEmpty { return tree }
    guard let parent = nodeAt(Array(path.dropLast()), in: tree) else { return nil }
    let idx = path[path.count - 1]
    guard idx < parent.children.count else { return nil }
    return parent.children[idx]
}

private func replacing(
    _ path: [Int],
    _ transform: (DiffNode) -> DiffNode,
    in tree: DiffNode
) -> DiffNode {
    if path.isEmpty { return transform(tree) }
    guard !tree.children.isEmpty else { return tree }
    let idx = path[0]
    guard idx < tree.children.count else { return tree }
    var copy = tree
    copy.children[idx] = replacing(Array(path.dropFirst()), transform, in: tree.children[idx])
    return copy
}

private func removeChild(at path: [Int], index: Int, from tree: DiffNode) -> DiffNode {
    replacing(path, { parent in
        var copy = parent
        if index < copy.children.count {
            copy.children.remove(at: index)
        }
        return copy
    }, in: tree)
}

private func insertChild(
    at path: [Int], index: Int, node: DiffNode, into tree: DiffNode
) -> DiffNode {
    replacing(path, { parent in
        var copy = parent
        copy.children.insert(node, at: min(index, copy.children.count))
        return copy
    }, in: tree)
}

private func updateProps(
    at path: [Int], props: [String: JSONValue], in tree: DiffNode
) -> DiffNode {
    replacing(path, { node in
        var copy = node
        for (key, value) in props {
            if case .null = value {
                copy.props.removeValue(forKey: key)
            } else {
                copy.props[key] = value
            }
        }
        return copy
    }, in: tree)
}

private func replaceNode(
    at path: [Int], with node: DiffNode, in tree: DiffNode
) -> DiffNode {
    replacing(path, { _ in node }, in: tree)
}
