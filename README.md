# effect-zig

Describe a sequence of synchronous operations, then run it as often as
needed. Each run produces a value, a typed failure, an explicit defect
or an interruption. A typed recovery handler sees only the failure case.

This is a Zig library for a subset of [Effect 4.1.1](https://www.npmjs.com/package/effect/v/4.1.1).
It runs without a JavaScript engine. The core does not allocate.
Callbacks can do I/O or allocate using a caller-supplied context.

## Make a reservation

Use Zig 0.17.1 and Git. The tested platform is Linux x86-64. You need
network access for the clone. No credentials or further downloads are
needed to build the example.

```sh
git clone https://github.com/smithersai/effect-zig.git
cd effect-zig
zig build example
zig build test --summary all
```

The [example](examples/demo.zig) tries to reserve one item from two
batches. The second batch is empty. The operation that subtracts one
never runs for that batch. Expect these lines on standard error.

```text
remaining 2
empty
```

## Try it in a new application

Keep the library at a reviewed revision. In a new sibling directory,
run `zig init`. In the application's `build.zig.zon`, add this entry
to `.dependencies`.

```zig
.effect = .{ .path = "../effect-zig" },
```

In the application's `build.zig`, add this after creating `exe`.

```zig
const dep = b.dependency("effect", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("effect", dep.module("effect"));
```

Replace `src/main.zig` with this complete example.

```zig
const std = @import("std");
const fx = @import("effect");
const Ticket = fx.Effect(u32, enum { exhausted });

fn next(counter: *u32) fx.Exit(u32, Ticket.Failure) {
    if (counter.* == 2) return .{ .failure = .exhausted };
    counter.* += 1;
    return .{ .success = counter.* };
}

pub fn main() void {
    var counter: u32 = 0;
    const request = Ticket.sync(&counter, next);
    for (0..3) |_| {
        switch (request.run()) {
            .success => |number| std.debug.print("ticket {d}\n", .{number}),
            .failure => |err| std.debug.print("{s}\n", .{@tagName(err)}),
            .defect, .interrupted => unreachable,
        }
    }
}
```

Run `zig build run`. Expect these lines on standard error.

```text
ticket 1
ticket 2
exhausted
```

If the compiler cannot find `effect`, make sure the import was attached
to the executable and the dependency path points to the directory
containing the library's `build.zig.zon`.

## Values, failures and cleanup

Use `fx.Effect(A, E)` for success type `A` and failure type `E`.
Construct a value with `succeed` or `fail`. To defer an operation, use
`sync` for a callback returning a value or an explicit `fx.Exit(A, E)`.
Use `@"suspend"` when the callback constructs another operation.
Each call to `run()` evaluates the whole description again.

| Operation | Behavior |
|---|---|
| `map` | Transform a successful value. |
| `flatMap` | Start another operation from a successful value. Both operations must share the same failure type. |
| `andThen` | Run the supplied plan after a success. Both plans must share a failure type. |
| `as` | Keep the original work and replace a success with a captured value, for example `request.as(true)`. |
| `asVoid` | Discard a successful value and keep any failure, defect or interruption. |
| `tap` | Run a side effect after success. Keep the input value if that effect succeeds. |
| `tapError` | Run an effect on typed failure. A successful observer preserves that failure. |
| `catchIf` | Recover from failures accepted by a predicate. The handler must keep both channel types. |
| `mapError` | Transform a typed failure, preserving the success type. |
| `recover` | Replace a typed failure with another operation. It must have the original success type. |
| `onError` | Observe the exit on typed failure, defect or interruption. |
| `onExit` | Observe every exit. |
| `acquireUseRelease` | Run the use callback only after acquisition succeeds. Run release once after use returns any exit. |

Pass `{}` if a callback needs no context. Otherwise pass a pointer to
a live object. The description stores predecessors by value and borrows
pointers, including slices inside values and error payloads. The caller
owns all of that memory. Copying a chain shares its context. Synchronize
access when using multiple threads. Keep it alive for the entire run and as long
as any result references it. A callback must never return an operation
that points at its local variables.

Every chain has a concrete Zig type. Let Zig infer it with `const`.
Use `mapError` to bring distinct failure types together before
`flatMap`. See [the public API](src/root.zig) for callback signatures.

## Process a batch in order

Use `fx.forEach` to run a sequence and collect its values. Replace
`src/main.zig` in the sibling project with this example.

```zig
const std = @import("std");
const fx = @import("effect");
const Read = fx.Effect(u16, enum { empty });

fn measure(_: void, size: u8, index: usize) Read {
    if (size == 0) return Read.fail(.empty);
    return Read.succeed(@as(u16, size) + @as(u16, @intCast(index)));
}

pub fn main() !void {
    const sizes = [_]u8{ 3, 7, 12 };
    var output: [sizes.len]u16 = undefined;
    const batch = try fx.forEach(u8, &sizes, {}, measure, &output);
    const values = batch.run().success;
    std.debug.print("{d} {d} {d}\n", .{ values[0], values[1], values[2] });
}
```

Run `zig build run`. The three input sizes are nonzero, so the example
expects a success and prints this line on standard error.

```text
3 8 14
```

Pass the element type, input slice, context, callback and output slice.
The slices must have equal lengths. A mismatch returns
`error.LengthMismatch` before any callback runs. Each `run()` calls
`measure(context, item, index)` in order, starting at zero. A failure,
defect or interruption stops the loop before the next callback. Use a
switch on the exit when input may be invalid.

The plan borrows both slices. Keep their storage separate and alive.
The result is a read-only view into the output buffer. Running again
overwrites that buffer. On early exit, the successful prefix stays
written and the remaining entries keep their old contents, which may be
undefined. Use plain values or keep resources in a separate scope that
can clean them up even on early exit.

For side effects, `fx.forEachDiscard(u8, &sizes, {}, measure)` runs the
same callbacks without storing results. Its success value is void.
Neither mode starts parallel work or allocates a result array.

## Convert a Zig error union

An absent setting can use a default. A malformed one should still fail.
Replace the example application's `src/main.zig` with this code and run
`zig build run`. The same plan reads the current input on every run.

```zig
const std = @import("std");
const fx = @import("effect");

const Problem = enum { missing, invalid };
const Read = fx.Effect(u8, Problem);
const ReadError = error{ Missing, Invalid };

fn read(raw: *const []const u8) ReadError!u8 {
    if (raw.*.len == 0) return error.Missing;
    return std.fmt.parseInt(u8, raw.*, 10) catch error.Invalid;
}

fn classify(_: *const []const u8, err: ReadError) Problem {
    return switch (err) {
        error.Missing => .missing,
        error.Invalid => .invalid,
    };
}

fn missing(_: void, problem: Problem) bool {
    return problem == .missing;
}

fn defaultValue(_: void, _: Problem) Read {
    return Read.succeed(3);
}

pub fn main() void {
    var raw: []const u8 = "";
    const plan = Read.attempt(&raw, read, classify).catchIf({}, missing, defaultValue);
    std.debug.print("default {d}\n", .{plan.run().success});
    raw = "12";
    std.debug.print("configured {d}\n", .{plan.run().success});
    raw = "999";
    std.debug.print("rejected {s}\n", .{@tagName(plan.run().failure)});
}
```

Expected standard error

```text
default 3
configured 12
rejected invalid
```

`attempt` adapts the synchronous object form of `Effect.try`. The first
callback returns a Zig error union. Only an error return calls the mapper,
which receives the same context and the error. Use `sync` for an infallible
callback. Neither constructor catches a panic or trap.

`tapError` observes a typed failure by running another plan. If that plan
succeeds, the original failure continues. If it fails, reports a defect
or reports an interruption, the new exit takes its place. Position
`catchIf` after the observer to match the resulting failure.

## Supply a dependency

A computation can read a service without passing that argument through
each callback. Give each service its own Zig key type. Its public
`Service` declaration specifies a pointer borrowed from the provider.

Replace the example application's `src/main.zig` with the following code
and run `zig build run`.

```zig
const std = @import("std");
const fx = @import("effect");

const Limit = struct {
    pub const Service = *const usize;
};

fn remaining(_: void, quota: *const usize) usize {
    return quota.* -| 2;
}

pub fn main() void {
    var daily: usize = 12;
    const preview: usize = 5;
    const check = fx.service(Limit, void).map({}, remaining);
    const normal = check.provideService(Limit, &daily);
    const trial = check.provideService(Limit, &preview).provideService(Limit, &daily);
    std.debug.print("normal {d} preview {d}\n", .{ normal.run().success, trial.run().success });
    daily = 9;
    std.debug.print("updated {d}\n", .{normal.run().success});
}
```

Expect this output on standard error.

```text
normal 10 preview 3
updated 7
```

`fx.service(Key, E)` produces the pointer at evaluation time. A missing
service produces a defect with the Zig key name. Use
`fx.serviceOption(Key, E)` for a successful optional pointer that is
`null` when absent. The failure type `E` lets these reads compose with
the rest of your plan. Two key types can use the same pointer type
independently. Import the same key type wherever a service is shared.

The closest provider around a read wins. In the example, the preview
limit applies only inside the first `provideService`. A later step in
`first.provideService(Key, ptr).andThen(second)` sees the surrounding
bindings. To give both steps the service, write
`first.andThen(second).provideService(Key, ptr)`. A new `run()` starts
with no bindings, even inside a callback. Return a plan from `flatMap`
or `@"suspend"` to inherit the caller's bindings. An external operation
that implements only `run()` receives no bindings.

Lookup walks the active providers from the inside out. It allocates no
heap storage. Keep each service alive through every run and as long as
a result refers to it. Use `*T` for mutable services and synchronize
shared writes. The caller remains responsible for acquisition and release.

## Read a fixed group in order

Use `fx.all(E, plans)` with a tuple for positional results or a struct
for named results. Fields can return different value types. Each plan
must have failure type `E`, including plans that cannot fail. Pass
`void` when no failure payload is needed.

Replace the application's `src/main.zig` with the code below and run
`zig build run`.

```zig
const std = @import("std");
const fx = @import("effect");

const Problem = enum { missing };
const Page = struct {
    pub const Service = *const u32;
};

pub fn main() void {
    const title = fx.Effect([]const u8, Problem).succeed("Setup");
    const number = fx.service(Page, Problem);
    const summary = fx.all(Problem, .{ .title = title, .page = number });
    const page: u32 = 8;
    const row = summary.provideService(Page, &page).run().success;
    std.debug.print("{s} on page {d}\n", .{ row.title, row.page.* });

    const pair = fx.all(Problem, .{ title, number });
    const fields = pair.provideService(Page, &page).run().success;
    std.debug.print("{s} on page {d}\n", .{ fields[0], fields[1].* });
}
```

Expect two lines on standard error.

```text
Setup on page 8
Setup on page 8
```

Construction captures the plans. Each run evaluates them in declaration
order and stops at the first failure, defect or interruption. An empty
group succeeds immediately. Use `.asVoid()` to discard the result.
For a callback parameter, `@TypeOf(summary).Value` names the generated
struct. For a dynamic number of items, use `forEach` with a slice.

Group results use stack space. Keep groups small. Earlier successes
are discarded on an unsuccessful exit. Manage acquired resources
separately and keep borrowed data alive until all users are done.
This operation covers sequential `Effect.all` with one exit. Concurrent
work and collecting multiple failures need a different implementation.

## Choose a command exit code

Call `hostStatus` on the final exit after cleanup. The result tells the
caller which status to return and whether to report an error. The caller
owns the diagnostic, any remaining cleanup and process termination.

```zig
const std = @import("std");
const fx = @import("effect");

fn classify(_: error{Usage}) fx.ErrorStatus {
    return .{ .code = 2 };
}

pub fn main() void {
    const result = fx.Effect(void, error{Usage}).fail(error.Usage).run();
    const status = result.hostStatus(.{ .classify = classify });
    std.debug.print("code {d}, report {}\n", .{ status.code, status.report_error });
}
```

The example prints the decision to standard error and exits normally.

```text
code 2, report true
```

Use `result.hostStatus(.{})` for the defaults.

| Outcome | Code | Report an error |
| --- | ---: | --- |
| Success, regardless of its value | 0 | No |
| Explicit interruption, with or without an ID | 130 | No |
| Typed failure | 1 | Yes |
| Defect | 1 | Yes |

The optional classifier takes only typed failures. It can override either
field independently. For example, `.{ .code = 0 }` still reports a failure.
Use `.{ .disable_error_reporting = true }` to suppress even an explicit
request to report. This leaves the code unchanged. Only codes from 0
through 255 fit in `u8`. Validate wider inputs before conversion.

This models Effect 4.1.1's default teardown for a single cause.
JavaScript can attach status metadata to objects, including defects.
Here a defect is a string with no metadata. There are no signal handlers,
automatic logging or process exits.


## Release several resources together

Use `fx.scoped(capacity, plan)` when resources need to stay live across
several steps. Replace the application's `src/main.zig` with this example
and run `zig build run`. The simulated device must close before the final
report, even when writing fails.

```zig
const std = @import("std");
const fx = @import("effect");

const Fault = enum { full };
const Device = struct {
    open: bool = false,

    fn connect(self: *Device) *Device {
        self.open = true;
        return self;
    }

    fn close(_: void, device: *Device, tag: fx.ScopeExit) void {
        device.open = false;
        std.debug.print("closed after {s}\n", .{@tagName(tag)});
    }

    fn report(self: *const Device, _: fx.ScopeExit) void {
        std.debug.print("open = {}\n", .{self.open});
    }
};

pub fn main() void {
    var device: Device = .{};
    const log = fx.addFinalizer(Fault, &device, Device.report);
    const lease = fx.Effect(*Device, Fault).sync(&device, Device.connect)
        .acquireRelease({}, Device.close);
    const write = fx.Effect(void, Fault).fail(.full);
    const result = fx.scoped(2, log.andThen(lease).andThen(write)).run();
    std.debug.print("write {s}\n", .{@tagName(result.failure)});
}
```

Expect these lines on standard error.

```text
closed after failure
open = false
write full
```

Each run creates a fresh stack. Callbacks run once each, newest first.
An acquisition reserves room before it starts and registers a release
only on success. A failed acquisition returns its reservation. Any
callbacks it registered while running remain active. Capacity includes
pending acquisitions and registered callbacks. Keep the bound small
enough for the native stack.

Try changing `scoped(2,` to `scoped(1,` and printing `result.defect`
with `{s}` in the last line. Only the report runs, with `open = false`,
and the diagnostic is `Scope full`. The device never opened. Restore
both lines to get the first result again. Without an enclosing scope,
registration and acquisition return a `Missing scope` defect.

- A nested scope closes before the next step in its parent. Recovery
  inside a scope can turn a failure into success before cleanup. Recovery
  outside runs after cleanup.
- `fx.ScopeExit` describes the final outcome with `success`, `failure`,
  `defect` or `interrupted`. When a release needs the full exit of one
  operation, use `acquireUseRelease`.
- Acquisitions return a `*T` or `*const T`. The stack copies the pointer
  values. Keep both resources and callback contexts alive through scope
  close. Give each live handle a separate slot. If a loop overwrites one
  handle, all pending releases through that pointer will see its latest
  value. Never return references to released storage, including error
  payloads and defect messages.
- Compose with `andThen`, `flatMap` or another plan operation. A separate
  `run()` starts with an empty environment and cannot register cleanup in
  its caller. Use the original runtime for asynchronous cleanup, external
  cancellation and finalizers that can fail.


## Compatibility limits

This implementation uses the native stack and exposes one exit per
operation. Use bounded chains. It has no fiber scheduler, asynchronous
interruption, Layer construction, stream support or combined causes.
Service keys are Zig types. There is no string-key registry or automatic
check that every dependency is provided.
Interruption is an explicit value. A defect is an explicit diagnostic
slice. Zig traps and panics are never caught. They can prevent cleanup.

Cleanup callbacks return void. Use them when cleanup cannot fail or
when the caller deliberately handles cleanup errors. Retain the
original runtime if both a work error and a cleanup error must reach
the caller. Test resource lifetime, observation order and the actual
failure channels before switching any user.

## Compare the runtimes

To verify the 23 compile-time diagnostics for invalid programs, run
`bash tests/negative.sh` in the library root. Each invalid example must
fail with the expected diagnostic.

From the library root, use Node.js 24.22.2 and npm with access to the
npm registry. These are test-only dependencies.

```sh
zig build test -Doptimize=ReleaseSafe --summary all
npm ci --prefix tests --ignore-scripts --no-fund --no-audit
zig build parity
```

The [test driver](tests/parity.mjs) runs 2,628 descriptions twice with
each implementation. It compares results, failures, explicit defects,
interruption and callback order, including failed acquisition and release after a failed use.
It checks that construction is lazy
and that typed recovery preserves the other exit channels. It compares
interruption by kind because JavaScript assigns a runtime fiber ID.
The batch cases cover lengths zero through four, every failing position,
collection and discard, with a trace of exactly which items ran.
The error cases cover successful and failed reads, selective recovery,
and observers that can themselves fail, die or report interruption.
Scope cases compare cleanup after failed acquisition, nested registrations,
recovery on either side of the scope boundary and repeated runs.
Service cases compare nested overrides, optional lookup, recovery after
a failed inner operation and isolation between repeated runs.
Tuple and named-field cases check declaration order and the first
unsuccessful field at each position.
Each run checks the default status and a custom policy against
`Runtime.defaultTeardown` and `Runtime.getErrorReported`. The second
run suppresses reporting under the custom policy.
Expect `Matched 5256 runs against Effect 4.1.1`.

## Upgrade and rollback

This is the first candidate. There is no earlier supported release or
persistent state to migrate. Pin a reviewed source revision. Check the
example, both test modes and the caller's behavior on success and failure
when updating. Restore the previous source and dependency pins to roll
back. Any external effects performed by callbacks need their own recovery
plan. Remove `.zig-cache`, `zig-out` and `tests/node_modules` to clean up.

See [LICENSE](LICENSE) for the MIT terms.
