//! Lazy, synchronous, repeatable descriptions of sequential work.
//!
//! Construct a leaf with Effect(A, E), chain operations, then call run().
//! Chains store their predecessors by value and never allocate. Context is
//! either {} (a void argument) or a borrowed *T or *const T. The caller owns
//! every referenced object, including any slices in values, errors and exits.
//! Keep it alive for all runs and any later use of results. In particular, a
//! callback returning an effect must not lend that effect its stack locals.
//!
//! Composition uses the native stack. There are no fibers, cancellation,
//! panic handlers, or combined causes. Report defects and interruptions
//! explicitly. A panic or trap does not run subsequent cleanup callbacks.

const std = @import("std");

/// A suggested process status. The caller owns logging and termination.
pub const HostStatus = struct {
    code: u8,
    report_error: bool,
};

/// The classifier is called only for a typed failure. Omitted fields
/// preserve Effect's defaults. Only portable byte-sized codes are accepted.
pub const ErrorStatus = struct {
    code: u8 = 1,
    report_error: bool = true,
};

pub fn HostOptions(comptime E: type) type {
    return struct {
        classify: if (E == noreturn) @TypeOf(null) else ?*const fn (E) ErrorStatus = null,
        disable_error_reporting: bool = false,
    };
}

/// Exactly one terminal outcome. Only failure is subject to typed recovery.
/// A defect is a borrowed diagnostic. An interruption may carry a caller's ID.
pub fn Exit(comptime A: type, comptime E: type) type {
    return union(enum) {
        success: A,
        failure: E,
        defect: []const u8,
        interrupted: ?u64,

        /// Interpret a single exit after cleanup. No process state is read
        /// or changed. Interruption IDs are independent of signal numbers.
        pub fn hostStatus(self: *const @This(), options: HostOptions(E)) HostStatus {
            const failure: ErrorStatus = switch (self.*) {
                .success => return .{ .code = 0, .report_error = false },
                .interrupted => return .{ .code = 130, .report_error = false },
                .defect => .{},
                .failure => |err| if (E == noreturn) unreachable else if (options.classify) |classify| classify(err) else .{},
            };
            return .{
                .code = failure.code,
                .report_error = !options.disable_error_reporting and failure.report_error,
            };
        }
    };
}

/// Common type of the leaf constructors, convenient as a callback return type.
/// Chaining creates a concrete type with the same methods. Value and Failure
/// are the static types of its two application-defined channels.
pub fn Effect(comptime A: type, comptime E: type) type {
    return Plan(A, E, Leaf(A, E));
}

fn Plan(comptime A: type, comptime E: type, comptime Node: type) type {
    return struct {
        const Self = @This();
        pub const Value = A;
        pub const Failure = E;

        /// Internal storage. Use the constructors and methods to keep each
        /// borrowed context paired with its correctly typed callback.
        node: Node,

        /// Evaluate once on the calling thread. No result is cached.
        pub fn run(self: *const Self) Exit(A, E) {
            return self.node.eval(null);
        }

        /// Supply a borrowed dependency while evaluating this plan. Further
        /// steps chained after this call run in the surrounding environment.
        pub fn provideService(self: Self, comptime Key: type, value: Key.Service) Provided(Self, Key) {
            return .{ .node = .{ .plan = self, .value = value } };
        }

        /// Capture a value now and return a shallow copy on each run.
        pub fn succeed(value: A) Effect(A, E) {
            return .{ .node = .{ .fixed = .{ .success = value } } };
        }

        /// Produce a recoverable, application-defined failure.
        pub fn fail(err: E) Effect(A, E) {
            return .{ .node = .{ .fixed = .{ .failure = err } } };
        }

        /// Report a defect explicitly, bypassing mapError and recover.
        pub fn die(message: []const u8) Effect(A, E) {
            return .{ .node = .{ .fixed = .{ .defect = message } } };
        }

        /// Report interruption, without scheduling or stopping other work.
        pub fn interrupt(id: ?u64) Effect(A, E) {
            return .{ .node = .{ .fixed = .{ .interrupted = id } } };
        }

        /// Call f(ctx) on each run. Return either A or Exit(A, E) from f.
        pub fn sync(ctx: anytype, comptime f: anytype) Effect(A, E) {
            return .{ .node = Leaf(A, E).deferCall(ctx, f, false) };
        }

        /// Adapt a Zig error union to the typed failure channel. The mapper
        /// runs only when f(ctx) returns an error. Panics are not caught.
        pub fn attempt(ctx: anytype, comptime f: anytype, comptime map_failure: anytype) Effect(A, E) {
            const Ctx = @TypeOf(ctx);
            const R = returnType(f);
            if (@typeInfo(R) != .error_union or @typeInfo(R).error_union.payload != A)
                @compileError("attempt must return an error union with the original success type");
            if (returnType(map_failure) != E)
                @compileError("attempt mapper must return the declared failure type");
            const Adapter = struct {
                fn call(context: Ctx) Exit(A, E) {
                    const value = f(context) catch |err| return .{ .failure = map_failure(context, err) };
                    return .{ .success = value };
                }
            };
            return sync(ctx, Adapter.call);
        }

        /// Build a fresh effect with f(ctx), then run it, on each evaluation.
        pub fn @"suspend"(ctx: anytype, comptime f: anytype) Effect(A, E) {
            return .{ .node = Leaf(A, E).deferCall(ctx, f, true) };
        }

        /// On success, replace the value with f(ctx, value).
        pub fn map(self: Self, ctx: anytype, comptime f: anytype) Step(Self, @TypeOf(ctx), .map, f, {}) {
            return .{ .node = .{ .prev = self, .ctx = ctx } };
        }

        /// On success, run f(ctx, value). Its failure type must still be E.
        pub fn flatMap(self: Self, ctx: anytype, comptime f: anytype) Step(Self, @TypeOf(ctx), .flat_map, f, {}) {
            return .{ .node = .{ .prev = self, .ctx = ctx } };
        }

        /// After success run another plan, ignoring the first value.
        pub fn andThen(self: Self, next: anytype) Sequence(Self, @TypeOf(next)) {
            return .{ .node = .{ .first = self, .second = next } };
        }

        /// Capture a replacement for a successful value. The first plan
        /// still runs each time, and every unsuccessful exit passes through.
        pub fn as(self: Self, value: anytype) Sequence(Self, Effect(@TypeOf(value), E)) {
            return self.andThen(Effect(@TypeOf(value), E).succeed(value));
        }

        /// Discard the success value without suppressing unsuccessful exits.
        pub fn asVoid(self: Self) Sequence(Self, Effect(void, E)) {
            return self.as({});
        }

        /// Run f(ctx, value) on success. Keep the original success if that
        /// effect succeeds, otherwise propagate its failure, defect or interrupt.
        pub fn tap(self: Self, ctx: anytype, comptime f: anytype) Step(Self, @TypeOf(ctx), .tap, f, {}) {
            return .{ .node = .{ .prev = self, .ctx = ctx } };
        }

        /// Run f(ctx, err) only on typed failure. A successful observer keeps
        /// the original failure. Any other exit replaces it.
        pub fn tapError(self: Self, ctx: anytype, comptime f: anytype) Step(Self, @TypeOf(ctx), .tap_error, f, {}) {
            return .{ .node = .{ .prev = self, .ctx = ctx } };
        }

        /// On typed failure, replace the error with f(ctx, err).
        pub fn mapError(self: Self, ctx: anytype, comptime f: anytype) Step(Self, @TypeOf(ctx), .map_error, f, {}) {
            return .{ .node = .{ .prev = self, .ctx = ctx } };
        }

        /// On typed failure, run f(ctx, err). Its success type must still be A.
        pub fn recover(self: Self, ctx: anytype, comptime f: anytype) Step(Self, @TypeOf(ctx), .recover, f, {}) {
            return .{ .node = .{ .prev = self, .ctx = ctx } };
        }

        /// Recover only if predicate(ctx, err) accepts the typed failure.
        /// The handler must preserve both channel types.
        pub fn catchIf(self: Self, ctx: anytype, comptime predicate: anytype, comptime handler: anytype) Step(Self, @TypeOf(ctx), .catch_if, handler, predicate) {
            return .{ .node = .{ .prev = self, .ctx = ctx } };
        }

        /// Invoke f(ctx, exit) once per unsuccessful run. This includes defects
        /// and interruptions. The callback must handle cleanup errors and return
        /// void. The exact original exit continues to the next stage.
        pub fn onError(self: Self, ctx: anytype, comptime f: anytype) Step(Self, @TypeOf(ctx), .on_error, f, {}) {
            return .{ .node = .{ .prev = self, .ctx = ctx } };
        }

        /// Like onError, also invoked for successful runs.
        pub fn onExit(self: Self, ctx: anytype, comptime f: anytype) Step(Self, @TypeOf(ctx), .on_exit, f, {}) {
            return .{ .node = .{ .prev = self, .ctx = ctx } };
        }

        /// Reserve a slot before acquiring a pointer. On success register
        /// release(ctx, pointer, exit_tag) in the nearest scope. Both borrows
        /// must remain valid through cleanup, including after a failed use.
        /// Give each live handle its own storage. Reusing a pointer to a
        /// replaced handle could release the replacement more than once.
        pub fn acquireRelease(self: Self, ctx: anytype, comptime release: anytype) Acquisition(Self, @TypeOf(ctx), release) {
            return .{ .node = .{ .plan = self, .context = Borrow.init(ctx) } };
        }

        /// Treat this effect as acquisition. Only after success, run the effect
        /// returned by use(ctx, resource), then call release(ctx, resource, exit)
        /// exactly once before returning its exit. release must return void.
        /// Do not return data that will be invalidated by release.
        pub fn acquireUseRelease(self: Self, ctx: anytype, comptime use: anytype, comptime release: anytype) Step(Self, @TypeOf(ctx), .bracket, use, release) {
            return .{ .node = .{ .prev = self, .ctx = ctx } };
        }
    };
}

/// The outcome of the enclosing scope, after any recovery inside it.
/// Values and failure types can change between registration and cleanup.
pub const ScopeExit = enum { success, failure, defect, interrupted };

/// Give each run its own bounded stack of infallible finalizers. Nested scopes
/// close independently. Do not let references to released resources escape.
pub fn scoped(comptime capacity: usize, plan: anytype) Scoped(capacity, @TypeOf(plan)) {
    return .{ .node = .{ .plan = plan } };
}

fn Scoped(comptime capacity: usize, comptime P: type) type {
    return Plan(P.Value, P.Failure, struct {
        plan: P,

        fn eval(self: *const @This(), env: Environment) Exit(P.Value, P.Failure) {
            var storage: [capacity]Finalizer = undefined;
            var scope = Scope{ .entries = &storage };
            const binding = Binding{ .parent = env, .key = identity(Scope), .value = Borrow.init(&scope) };
            const result = evaluate(&self.plan, &binding);
            scope.close(switch (result) {
                .success => .success,
                .failure => .failure,
                .defect => .defect,
                .interrupted => .interrupted,
            });
            return result;
        }
    });
}

/// Register cleanup(ctx, exit_tag) in the nearest scope at evaluation time.
/// ctx must remain valid until that scope closes. Missing scope or exhausted
/// capacity produces a defect without registering the callback.
pub fn addFinalizer(comptime E: type, ctx: anytype, comptime cleanup: anytype) Effect(void, E) {
    const Ctx = @TypeOf(ctx);
    if (returnType(cleanup) != void) @compileError("cleanup callbacks must return void");
    const Thunk = struct {
        fn release(context: Borrow, _: Borrow, tag: ScopeExit) void {
            cleanup(context.get(Ctx), tag);
        }

        fn call(context: Borrow, env: Environment) Exit(void, E) {
            const scope = findService(Scope, env) orelse return .{ .defect = "Missing scope" };
            if (!scope.reserve()) return .{ .defect = "Scope full" };
            scope.commit(.{ .context = context, .resource = .none, .release = release });
            return .{ .success = {} };
        }
    };
    return .{ .node = .{ .deferred = .{ .borrow = Borrow.init(ctx), .call = Thunk.call } } };
}

const Finalizer = struct {
    context: Borrow,
    resource: Borrow,
    release: *const fn (Borrow, Borrow, ScopeExit) void,
};

const Scope = struct {
    pub const Service = *@This();
    entries: []Finalizer,
    used: usize = 0,
    reserved: usize = 0,

    // An acquisition can itself register cleanup. Guarantee room before
    // starting it, then commit in successful completion order.
    fn reserve(self: *Scope) bool {
        if (self.reserved == self.entries.len - self.used) return false;
        self.reserved += 1;
        return true;
    }

    fn commit(self: *Scope, entry: Finalizer) void {
        self.reserved -= 1;
        self.entries[self.used] = entry;
        self.used += 1;
    }

    fn close(self: *Scope, tag: ScopeExit) void {
        std.debug.assert(self.reserved == 0);
        while (self.used > 0) {
            self.used -= 1;
            const entry = self.entries[self.used];
            entry.release(entry.context, entry.resource, tag);
        }
    }
};

fn Acquisition(comptime P: type, comptime Ctx: type, comptime release: anytype) type {
    const A = P.Value;
    if (@typeInfo(A) != .pointer or @typeInfo(A).pointer.size != .one)
        @compileError("acquireRelease requires a *T or *const T resource");
    if (returnType(release) != void) @compileError("cleanup callbacks must return void");
    return Plan(A, P.Failure, struct {
        plan: P,
        context: Borrow,

        fn cleanup(context: Borrow, resource: Borrow, tag: ScopeExit) void {
            release(context.get(Ctx), resource.get(A), tag);
        }

        fn eval(self: *const @This(), env: Environment) Exit(A, P.Failure) {
            const scope = findService(Scope, env) orelse return .{ .defect = "Missing scope" };
            if (!scope.reserve()) return .{ .defect = "Scope full" };
            const result = self.plan.node.eval(env);
            switch (result) {
                .success => |resource| scope.commit(.{
                    .context = self.context,
                    .resource = Borrow.init(resource),
                    .release = cleanup,
                }),
                else => scope.reserved -= 1,
            }
            return result;
        }
    });
}

/// Look up a dependency by its nominal key type on each run. The key
/// declares pub const Service = *T (or *const T). Absence is a defect.
pub fn service(comptime Key: type, comptime E: type) Effect(Key.Service, E) {
    return lookup(Key, E, false);
}

/// Like service, but return a successful null when no binding is in scope.
pub fn serviceOption(comptime Key: type, comptime E: type) Effect(?Key.Service, E) {
    return lookup(Key, E, true);
}

const Environment = ?*const Binding;
const Binding = struct {
    parent: Environment,
    key: *const u8,
    value: Borrow,
};

// One stable address per key type. Only the address is used. A mutable
// declaration keeps identical constants from being merged by the linker.
// Service pointers live in stack frames, never in this identity token.
fn identity(comptime Key: type) *const u8 {
    if (@typeInfo(Key.Service) != .pointer or @typeInfo(Key.Service).pointer.size != .one)
        @compileError("a service must be a borrowed *T or *const T");
    const Token = struct {
        // Capture the key inside this declaration. Otherwise Zig can reuse
        // the same anonymous container for multiple specializations.
        const Tag = Key;
        var address: u8 = 0;
    };
    return &Token.address;
}

fn Provided(comptime P: type, comptime Key: type) type {
    return Plan(P.Value, P.Failure, struct {
        plan: P,
        value: Key.Service,

        fn eval(self: *const @This(), env: Environment) Exit(P.Value, P.Failure) {
            const binding = Binding{ .parent = env, .key = identity(Key), .value = Borrow.init(self.value) };
            return self.plan.node.eval(&binding);
        }
    });
}

fn findService(comptime Key: type, env: Environment) ?Key.Service {
    var cursor = env;
    while (cursor) |binding| : (cursor = binding.parent) {
        if (binding.key == identity(Key)) return binding.value.get(Key.Service);
    }
    return null;
}

fn lookup(comptime Key: type, comptime E: type, comptime optional: bool) Effect(if (optional) ?Key.Service else Key.Service, E) {
    const Thunk = struct {
        fn call(_: Borrow, env: Environment) Exit(if (optional) ?Key.Service else Key.Service, E) {
            if (findService(Key, env)) |value| return .{ .success = value };
            if (optional) return .{ .success = null };
            return .{ .defect = "Service not found: " ++ @typeName(Key) };
        }
    };
    return .{ .node = .{ .deferred = .{ .borrow = .none, .call = Thunk.call } } };
}

// Preserve the run() contract for existing user-defined operations.
// Only native plans can consume the internal service environment.
// Borrow the operation in place. Its result can point into its storage.
fn evaluate(plan: anytype, env: Environment) @TypeOf(plan.*.run()) {
    const P = @TypeOf(plan.*);
    if (@typeInfo(P) == .pointer and @typeInfo(P).pointer.size == .one)
        return evaluate(plan.*, env);
    if (@typeInfo(P) == .@"struct" and @hasField(P, "node") and
        @hasDecl(P, "Value") and @hasDecl(P, "Failure") and
        P == Plan(P.Value, P.Failure, @TypeOf(plan.node)))
    {
        return plan.node.eval(env);
    }
    return plan.*.run();
}

fn Sequence(comptime First: type, comptime Second: type) type {
    if (First.Failure != Second.Failure)
        @compileError("use mapError to give both effects the same failure type");
    return Plan(Second.Value, First.Failure, struct {
        first: First,
        second: Second,

        fn eval(self: *const @This(), env: Environment) Exit(Second.Value, First.Failure) {
            return switch (self.first.node.eval(env)) {
                .success => evaluate(&self.second, env),
                .failure => |err| .{ .failure = err },
                .defect => |msg| .{ .defect = msg },
                .interrupted => |id| .{ .interrupted = id },
            };
        }
    });
}

/// Run the plans in a tuple or struct in field declaration order. Stop at
/// the first unsuccessful exit. Each result keeps its own value type.
/// Pass E explicitly so an empty group has a well-defined failure type.
pub fn all(comptime E: type, plans: anytype) Group(@TypeOf(plans), E) {
    return .{ .node = .{ .plans = plans } };
}

fn Group(comptime P: type, comptime E: type) type {
    if (@typeInfo(P) != .@"struct") @compileError("all expects a tuple or struct of plans");
    const info = @typeInfo(P).@"struct";
    const names = info.field_names;
    var types: [names.len]type = undefined;
    for (names, 0..) |name, i| {
        const OpType = @FieldType(P, name);
        if (@typeInfo(OpType) != .@"struct" or !@hasDecl(OpType, "Value") or !@hasDecl(OpType, "Failure") or !@hasDecl(OpType, "run"))
            @compileError("all expects a plan in field " ++ name);
        if (OpType.Failure != E) @compileError("use mapError to give all plans the same failure type");
        types[i] = OpType.Value;
    }
    const Values = if (info.is_tuple)
        @Tuple(&types)
    else
        @Struct(.auto, null, names, &types, &@splat(.{}));

    return Plan(Values, E, struct {
        plans: P,

        fn eval(self: *const @This(), env: Environment) Exit(Values, E) {
            var result: Values = undefined;
            inline for (names) |name| {
                switch (evaluate(&@field(self.plans, name), env)) {
                    .success => |value| @field(result, name) = value,
                    .failure => |err| return .{ .failure = err },
                    .defect => |message| return .{ .defect = message },
                    .interrupted => |id| return .{ .interrupted = id },
                }
            }
            return .{ .success = result };
        }
    });
}

/// Run f(ctx, element, index) sequentially. Each success initializes the
/// corresponding element in results. No callbacks run until run() is called.
/// On early exit, the written prefix remains in results. Use trivially
/// disposable values or manage the resources in a separate scope.
pub fn forEach(
    comptime T: type,
    items: []const T,
    ctx: anytype,
    comptime f: anytype,
    results: []returnType(f).Value,
) error{LengthMismatch}!Traversal(T, @TypeOf(ctx), f, false) {
    if (items.len != results.len) return error.LengthMismatch;
    return .{ .node = .{ .items = items, .results = results, .ctx = ctx } };
}

/// Like forEach, with no output storage. Stop at the first unsuccessful exit.
pub fn forEachDiscard(
    comptime T: type,
    items: []const T,
    ctx: anytype,
    comptime f: anytype,
) Traversal(T, @TypeOf(ctx), f, true) {
    return .{ .node = .{ .items = items, .results = {}, .ctx = ctx } };
}

fn Traversal(comptime T: type, comptime Ctx: type, comptime f: anytype, comptime discard: bool) type {
    checkContext(Ctx);
    const R = returnType(f);
    const A = if (discard) void else []const R.Value;

    return Plan(A, R.Failure, struct {
        items: []const T,
        results: if (discard) void else []R.Value,
        ctx: Ctx,

        fn eval(self: *const @This(), env: Environment) Exit(A, R.Failure) {
            for (self.items, 0..) |item, i| {
                switch (evaluate(&f(self.ctx, item, i), env)) {
                    .success => |value| if (!discard) {
                        self.results[i] = value;
                    },
                    .failure => |err| return .{ .failure = err },
                    .defect => |msg| return .{ .defect = msg },
                    .interrupted => |id| return .{ .interrupted = id },
                }
            }
            return .{ .success = self.results };
        }
    });
}

fn checkContext(comptime Ctx: type) void {
    if (Ctx == void) return;
    if (@typeInfo(Ctx) != .pointer or @typeInfo(Ctx).pointer.size != .one)
        @compileError("pass a borrowed *T, *const T, or {} for a void context");
}

// Only leaves need a uniform representation, so a callback can choose one
// at runtime. The thunk is specialized for exactly the pointer type stored.
// Keep mutable and immutable borrows distinct even through type erasure.
const Borrow = union(enum) {
    none,
    mutable: *anyopaque,
    immutable: *const anyopaque,

    fn init(ctx: anytype) Borrow {
        const Ctx = @TypeOf(ctx);
        comptime checkContext(Ctx);
        if (Ctx == void) return .none;
        if (@typeInfo(Ctx).pointer.attrs.@"const") return .{ .immutable = @ptrCast(ctx) };
        return .{ .mutable = @ptrCast(ctx) };
    }

    fn get(self: Borrow, comptime Ctx: type) Ctx {
        if (Ctx == void) return {};
        if (@typeInfo(Ctx).pointer.attrs.@"const") return @ptrCast(@alignCast(self.immutable));
        return @ptrCast(@alignCast(self.mutable));
    }
};

fn Leaf(comptime A: type, comptime E: type) type {
    const Out = Exit(A, E);
    return union(enum) {
        fixed: Out,
        deferred: struct {
            borrow: Borrow,
            call: *const fn (Borrow, Environment) Out,
        },

        fn deferCall(ctx: anytype, comptime f: anytype, comptime suspended: bool) @This() {
            const Ctx = @TypeOf(ctx);
            const Thunk = struct {
                fn call(borrow: Borrow, env: Environment) Out {
                    const result = f(borrow.get(Ctx));
                    if (suspended) return evaluate(&result, env);
                    if (@TypeOf(result) == Out) return result;
                    return .{ .success = result };
                }
            };
            return .{ .deferred = .{ .borrow = Borrow.init(ctx), .call = Thunk.call } };
        }

        fn eval(self: *const @This(), env: Environment) Out {
            return switch (self.*) {
                .fixed => |exit| exit,
                .deferred => |action| action.call(action.borrow, env),
            };
        }
    };
}

fn returnType(comptime f: anytype) type {
    const info = @typeInfo(@TypeOf(f));
    if (info != .@"fn") @compileError("pass a function with a concrete return type");
    return info.@"fn".return_type orelse @compileError("callback must have a concrete return type");
}

const Op = enum { map, flat_map, tap, tap_error, map_error, recover, catch_if, on_error, on_exit, bracket };

fn Step(comptime Prev: type, comptime Ctx: type, comptime op: Op, comptime f: anytype, comptime extra: anytype) type {
    checkContext(Ctx);
    const R = returnType(f);
    if (op == .bracket and returnType(extra) != void)
        @compileError("release must handle cleanup errors and return void");
    const A = switch (op) {
        .map => R,
        .flat_map, .bracket => R.Value,
        else => Prev.Value,
    };
    const E = switch (op) {
        .map_error => R,
        .recover => R.Failure,
        else => Prev.Failure,
    };
    switch (op) {
        .flat_map, .tap, .tap_error, .bracket => if (R.Failure != E)
            @compileError("use mapError to give both effects the same failure type"),
        .catch_if => {
            if (returnType(extra) != bool) @compileError("catchIf predicate must return bool");
            if (R.Value != A or R.Failure != E) @compileError("catchIf handler must preserve both channel types");
        },
        .recover => if (R.Value != A)
            @compileError("recover must produce the original success type"),
        .on_error, .on_exit => if (R != void)
            @compileError("cleanup callbacks must return void"),
        else => {},
    }

    return Plan(A, E, struct {
        prev: Prev,
        ctx: Ctx,

        fn afterTap(input: Exit(A, E), observed: anytype) Exit(A, E) {
            return switch (observed) {
                .success => input,
                .failure => |err| .{ .failure = err },
                .defect => |msg| .{ .defect = msg },
                .interrupted => |id| .{ .interrupted = id },
            };
        }

        fn eval(self: *const @This(), env: Environment) Exit(A, E) {
            const input = self.prev.node.eval(env);
            const ctx = self.ctx;
            if (op == .on_exit or op == .on_error) {
                if (op == .on_exit or input != .success) f(ctx, input);
                return input;
            }
            return switch (input) {
                .defect => |msg| .{ .defect = msg },
                .interrupted => |id| .{ .interrupted = id },
                .failure => |err| switch (op) {
                    .map_error => .{ .failure = f(ctx, err) },
                    .recover => evaluate(&f(ctx, err), env),
                    .catch_if => if (extra(ctx, err)) evaluate(&f(ctx, err), env) else input,
                    .tap_error => afterTap(input, evaluate(&f(ctx, err), env)),
                    else => .{ .failure = err },
                },
                .success => |value| switch (op) {
                    .map => .{ .success = f(ctx, value) },
                    .flat_map => evaluate(&f(ctx, value), env),
                    .tap => afterTap(input, evaluate(&f(ctx, value), env)),
                    .bracket => blk: {
                        const exit = evaluate(&f(ctx, value), env);
                        extra(ctx, value, exit);
                        break :blk exit;
                    },
                    else => .{ .success = value },
                },
            };
        }
    });
}

test {
    _ = @import("tests.zig");
    _ = @import("scope_test.zig");
}
