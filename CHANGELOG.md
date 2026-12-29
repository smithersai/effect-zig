# Changelog

## Unreleased

- Traverse a slice sequentially, either writing to a borrowed buffer or discarding each value.
- Sequence plans with `andThen` and replace a successful result with `as` or `asVoid`.
- Construct lazy synchronous operations with typed success and failure channels.
- Compose operations and recover typed failures without catching explicit defects or interruptions.
- Observe exits and release acquired resources with infallible cleanup callbacks.
- Compare the single-exit behavior against Effect 4.1.1.
