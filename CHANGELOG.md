# Changelog

## Unreleased

- Register bounded synchronous cleanup with `scoped`, `acquireRelease` and `addFinalizer`.
- Derive a process code and reporting decision from an exit with `hostStatus`.
- Run a fixed group of plans sequentially with `all`, preserving tuple positions or named fields.
- Read required or optional services and scope borrowed dependencies to a plan.
- Wrap fallible callbacks with `attempt`, observe typed failures with `tapError` and select recoverable failures with `catchIf`.
- Preserve pointer and slice reassignment in borrowed callback contexts.
- Traverse a slice sequentially, either writing to a borrowed buffer or discarding each value.
- Sequence plans with `andThen` and replace a successful result with `as` or `asVoid`.
- Construct lazy synchronous operations with typed success and failure channels.
- Compose operations and recover typed failures without catching explicit defects or interruptions.
- Observe exits and release acquired resources with infallible cleanup callbacks.
- Compare the single-exit behavior against Effect 4.1.1.
