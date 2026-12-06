# plushie-swift-probe

An experiment: **can a Swift program drive the Plushie renderer?**

This exists because a question was asked and the honest answer at the
time was an *inference*:

> *"if general business logic and framework design were done in Swift,
> would it be easier for you and other AIs?"*
> — and the follow-up correction:
> *"if you use Swift you obviously cannot use plushie"*

That correction kills the hybrid option (Swift domain logic + plushie UI),
so the only real question left is: **how hard is a Swift client, really?**
The answer "architecturally tractable, because the renderer is a separate
process speaking a wire protocol" was plausible but unproven.

This repository proves it — or doesn't. The probe is executable and runs
in CI.

## What it proves

| claim | how it is verified |
|---|---|
| A Swift process can spawn `plushie-renderer` and complete the wire handshake | handshake section: `settings` → `hello`, protocol version checked |
| The renderer accepts a UI tree sent from Swift | `snapshot` section, then the tree is read back with `query` |
| The renderer accepts an **incremental** patch from Swift | `patch` section; the query response must contain the node the patch inserted |
| Swift can decode what the renderer sends | `query_response` is parsed and its tree walked |
| It is not macOS-only | the `protocol` CI job runs on `ubuntu-latest` and `macos-latest` |

## The protocol, in brief

Official reference (language-agnostic, public):
<https://github.com/plushie-ui/plushie-rust/blob/main/docs/reference/wire-protocol.md>

- Transport: the SDK owns a duplex byte stream to the renderer — stdin/stdout
  of the renderer subprocess, or a Unix socket / TCP.
- Codec: **auto-detected from the first byte**. `{` selects JSON
  (newline-delimited), anything else selects MessagePack (4-byte big-endian
  length prefix). This probe uses JSON, so it needs no MessagePack library.
- Handshake: SDK sends `settings` (with `protocol_version`) → renderer replies
  `hello` → SDK sends `snapshot`.
- Tree node: `{ "id", "type", "props", "children" }`.
- Patch op: `{ "op", "path", ... }` where `path` is a sequence of child
  indices **from the root, addressing the parent node**, and the extra field
  depends on the op (`insert_child` → `index` + `node`).

## Running it locally

```bash
swift build -c release --disable-sandbox

export PLUSHIE_RENDERER=/path/to/plushie-renderer
export PLUSHIE_MODE=mock        # or: headless
.build/release/plushie-swift-probe
```

Exit code `0` + `PROBE_OK` means every assertion passed.

`--disable-sandbox` is needed on some machines: SwiftPM's own sandbox can
fail with `sandbox-exec: sandbox_apply: Operation not permitted`.

## Two renderer modes

The renderer has three execution modes:

- `--mock` — protocol only. No GPU, no display server. Fastest, and the
  right mode for protocol-level tests from any language.
- `--headless` — real rendering via tiny-skia, no display server. Accurate
  screenshots after interactions. **This is the mode that makes visual CI
  possible.**
- default — windowed, real windows, GPU.

The probe runs both `--mock` and `--headless` in CI.

## What this is not

- **Not a Plushie SDK.** It implements only what the probe needs. A real
  binding would need the full widget set, the tree-diff, an event loop, a
  test harness, and a MessagePack codec.
- **Not a claim that Swift should replace Gleam.** It answers a narrower
  question: the *protocol* is reachable from Swift, so the cost of a Swift
  binding is a known quantity rather than a guess.

## The two bugs worth remembering

Both cost real debugging time and both are Swift/Foundation-specific.

1. **Foundation's `Pipe` buffers 64 KiB.** A plain
   `read(upToCount:)` on the reading end does not return until that buffer
   fills or the writer closes. A renderer that sends a 635-byte `hello`
   and then waits looks like it sent *nothing*. The fix is
   `readabilityHandler`, which delivers bytes as they arrive.

2. **`try?` flattens the double optional.** `try?` on a function returning
   `T?` yields `T?`, not `T??` — so `if let x = try? f(), let x` is an
   error ("initializer for conditional binding must have Optional type").
   Write `if let x = try? f()` and treat `x` as non-optional.

## CI jobs

- `protocol` — the probe on Linux and macOS, in both `--mock` and
  `--headless` modes.
- `wasm` — builds the same package for `wasm32-unknown-unknown` using the
  official SwiftWasm SDK. This tests the claim that "Swift has no web
  target" — a claim that deserves a test rather than an assertion.
- `protocol-matrix` — the probe against several renderer releases, to check
  the wire protocol is stable across versions.
