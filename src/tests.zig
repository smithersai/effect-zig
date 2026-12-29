const std = @import("std");
const t = std.testing;
const fx = @import("root.zig");

const Fault = enum { denied, missing, invalid };
const Num = fx.Effect(u8, Fault);
const Outcome = fx.Exit(u8, Fault);
const Nothing = fx.Effect(void, Fault);
const UnitExit = fx.Exit(void, Fault);

test "leaf constructors preserve values, typed errors, diagnostic bytes and optional IDs" {
    const Pair = struct { left: i32, right: ?i32 };
    const Read = fx.Effect(Pair, error{NotFound});
    const pair: Pair = .{ .left = -53, .right = null };
    try t.expectEqualDeep(pair, Read.succeed(pair).run().success);
    try t.expectEqual(error.NotFound, Read.fail(error.NotFound).run().failure);
    try t.expectEqualStrings("bad\x00input", Read.die("bad\x00input").run().defect);
    try t.expectEqual(null, Read.interrupt(null).run().interrupted);
    try t.expectEqual(0, Read.interrupt(0).run().interrupted.?);
    try t.expectEqual(std.math.maxInt(u64), Read.interrupt(std.math.maxInt(u64)).run().interrupted.?);
}

test "sync supports absent, read-only and aligned mutable contexts" {
    const Read = struct {
        fn forty(_: void) u8 {
            return 40;
        }
        fn peek(value: *const u8) u8 {
            return value.*;
        }
        fn next(value: *align(64) u8) u8 {
            value.* += 1;
            return value.*;
        }
    };
    const x: u8 = 41;
    var y: u8 align(64) = 41;
    const op = Num.sync(&y, Read.next);
    const copy = op;
    try t.expectEqual(40, Num.sync({}, Read.forty).run().success);
    try t.expectEqual(41, Num.sync(&x, Read.peek).run().success);
    try t.expectEqual(41, y);
    try t.expectEqual(42, op.run().success);
    try t.expectEqual(43, copy.run().success);
}

const Trace = struct {
    events: [64]u8 = undefined,
    len: usize = 0,
    current: Outcome = .{ .success = 4 },
    tapped: UnitExit = .{ .success = {} },
    inspected: ?Outcome = null,

    fn record(self: *Trace, event: u8) void {
        self.events[self.len] = event;
        self.len += 1;
    }

    fn expect(self: *Trace, expected: []const u8) !void {
        try t.expectEqualStrings(expected, self.events[0..self.len]);
        self.len = 0;
    }

    fn build(self: *Trace) Num {
        self.record('b');
        return Num.sync(self, read);
    }

    fn read(self: *Trace) Outcome {
        self.record('r');
        return self.current;
    }

    fn plus(self: *Trace, n: u8) u8 {
        self.record('+');
        return n + 1;
    }

    fn bind(self: *Trace, n: u8) Num {
        self.record('f');
        return Num.succeed(n * 2);
    }

    fn observe(self: *Trace, n: u8) Nothing {
        self.record('0' + n);
        return Nothing.sync(self, tapResult);
    }

    fn tapResult(self: *Trace) UnitExit {
        self.record('t');
        return self.tapped;
    }

    fn classify(self: *Trace, err: Fault) u16 {
        self.record('m');
        return switch (err) {
            .denied => 403,
            .missing => 404,
            .invalid => 422,
        };
    }

    fn fallback(self: *Trace, code: u16) Num {
        self.record('c');
        return if (code == 404) Num.succeed(8) else Num.fail(.invalid);
    }

    fn clean(self: *Trace, result: Outcome) void {
        self.record('!');
        self.inspected = result;
    }

    fn finish(self: *Trace, result: Outcome) void {
        self.record('x');
        self.inspected = result;
    }
};

test "suspend rebuilds on each run and all callbacks wait for run" {
    var trace: Trace = .{};
    const chain = Num.@"suspend"(&trace, Trace.build)
        .tap(&trace, Trace.observe)
        .map(&trace, Trace.plus)
        .flatMap(&trace, Trace.bind)
        .mapError(&trace, Trace.classify)
        .recover(&trace, Trace.fallback);
    try trace.expect("");
    try t.expectEqual(10, chain.run().success);
    try trace.expect("br4t+f");
    trace.current = .{ .success = 7 };
    try t.expectEqual(16, chain.run().success);
    try trace.expect("br7t+f");
    trace.current = .{ .failure = .missing };
    try t.expectEqual(8, chain.run().success);
    try trace.expect("brmc");
    trace.current = .{ .failure = .denied };
    try t.expectEqual(.invalid, chain.run().failure);
    try trace.expect("brmc");
}

test "flatMap can change success type and run a composed continuation" {
    const Print = struct {
        const Label = fx.Effect([]const u8, Fault);
        fn length(_: void, text: []const u8) usize {
            return text.len;
        }
        fn label(_: void, n: u8) Label {
            return if (n == 0) Label.fail(.invalid) else Label.succeed("hello");
        }
        fn sized(_: void, n: u8) @TypeOf(Label.succeed("").map({}, length)) {
            return label({}, n).map({}, length);
        }
    };
    const good = Num.succeed(1).flatMap({}, Print.sized);
    try t.expect(@TypeOf(good).Value == usize);
    try t.expect(@TypeOf(good).Failure == Fault);
    try t.expectEqual(5, good.run().success);
    try t.expectEqual(.invalid, Num.succeed(0).flatMap({}, Print.sized).run().failure);
    try t.expectEqual(.denied, Num.fail(.denied).flatMap({}, Print.sized).run().failure);
}

test "typed recovery and mapping bypass defects and interruptions in either direction" {
    var trace: Trace = .{};
    const program = Num.sync(&trace, Trace.read)
        .map(&trace, Trace.plus)
        .tap(&trace, Trace.observe)
        .flatMap(&trace, Trace.bind)
        .mapError(&trace, Trace.classify)
        .recover(&trace, Trace.fallback);
    for ([_]Outcome{ .{ .defect = "boom" }, .{ .interrupted = 22 }, .{ .interrupted = null } }) |outcome| {
        trace.current = outcome;
        try t.expectEqualDeep(outcome, program.run());
        try trace.expect("r");
    }
}

test "tap propagates every unsuccessful exit and stops dependent work" {
    var trace: Trace = .{};
    const program = Num.succeed(2).tap(&trace, Trace.observe).map(&trace, Trace.plus);
    trace.tapped = .{ .failure = .denied };
    try t.expectEqual(.denied, program.run().failure);
    try trace.expect("2t");
    trace.tapped = .{ .defect = "tap" };
    try t.expectEqualStrings("tap", program.run().defect);
    try trace.expect("2t");
    trace.tapped = .{ .interrupted = null };
    try t.expectEqual(null, program.run().interrupted);
    try trace.expect("2t");
}

const outcomes = [_]Outcome{
    .{ .success = 9 },
    .{ .failure = .missing },
    .{ .defect = "broken" },
    .{ .interrupted = 77 },
};

test "cleanup runs inside out, once per reached stage, without changing any exit" {
    var trace: Trace = .{};
    const program = Num.sync(&trace, Trace.read)
        .onExit(&trace, Trace.finish)
        .onError(&trace, Trace.clean)
        .onExit(&trace, Trace.finish);
    for (outcomes) |outcome| {
        trace.current = outcome;
        try t.expectEqualDeep(outcome, program.run());
        try t.expectEqualDeep(outcome, trace.inspected.?);
        try trace.expect(if (outcome == .success) "rxx" else "rx!x");
    }
}

test "recovery sees the original error after cleanup, outer onError sees the new exit" {
    var trace: Trace = .{};
    const program = Num.sync(&trace, Trace.read)
        .onError(&trace, Trace.clean)
        .mapError(&trace, Trace.classify)
        .recover(&trace, Trace.fallback)
        .onError(&trace, Trace.clean);
    trace.current = .{ .failure = .missing };
    try t.expectEqual(8, program.run().success);
    try t.expectEqual(.missing, trace.inspected.?.failure);
    try trace.expect("r!mc");
    trace.current = .{ .failure = .denied };
    try t.expectEqual(.invalid, program.run().failure);
    try t.expectEqual(.invalid, trace.inspected.?.failure);
    try trace.expect("r!mc!");
}

const Lease = struct {
    const Acquire = fx.Effect(u16, Fault);
    const Acquired = fx.Exit(u16, Fault);
    acquisition: Acquired = .{ .success = 1000 },
    trace: Trace = .{},
    used: ?u16 = null,
    released: ?u16 = null,

    fn open(self: *Lease) Acquired {
        self.trace.record('a');
        return self.acquisition;
    }

    fn use(self: *Lease, resource: u16) Num {
        self.trace.record('u');
        self.used = resource;
        return Num.sync(&self.trace, Trace.read);
    }

    fn close(self: *Lease, resource: u16, result: Outcome) void {
        self.trace.record('c');
        self.released = resource;
        self.trace.inspected = result;
    }
};

test "acquireUseRelease releases once per acquisition, after use and before recovery" {
    var lease: Lease = .{};
    const program = Lease.Acquire.sync(&lease, Lease.open)
        .acquireUseRelease(&lease, Lease.use, Lease.close);
    try lease.trace.expect("");
    for (outcomes, 0..) |outcome, i| {
        const resource: u16 = @intCast(i + 257);
        lease.acquisition = .{ .success = resource };
        lease.trace.current = outcome;
        try t.expectEqualDeep(outcome, program.run());
        try t.expectEqual(resource, lease.used.?);
        try t.expectEqual(resource, lease.released.?);
        try t.expectEqualDeep(outcome, lease.trace.inspected.?);
        try lease.trace.expect("aurc");
    }
    lease.trace.current = .{ .failure = .missing };
    const restored = program.mapError(&lease.trace, Trace.classify).recover(&lease.trace, Trace.fallback);
    try t.expectEqual(8, restored.run().success);
    try t.expectEqual(.missing, lease.trace.inspected.?.failure);
    try lease.trace.expect("aurcmc");
}

test "failed, defective or interrupted acquisition skips both use and release" {
    var lease: Lease = .{};
    const program = Lease.Acquire.sync(&lease, Lease.open)
        .acquireUseRelease(&lease, Lease.use, Lease.close);
    lease.acquisition = .{ .failure = .denied };
    try t.expectEqual(.denied, program.run().failure);
    lease.acquisition = .{ .defect = "no handle" };
    try t.expectEqualStrings("no handle", program.run().defect);
    lease.acquisition = .{ .interrupted = 80 };
    try t.expectEqual(80, program.run().interrupted.?);
    try lease.trace.expect("aaa");
    try t.expectEqual(null, lease.used);
    try t.expectEqual(null, lease.released);
}

test "void stages short circuit and retain the original structured error after best-effort cleanup" {
    const Job = struct {
        const Problem = struct { step: enum { create, commit }, errno: u8 };
        const Work = fx.Effect(void, Problem);
        const Result = fx.Exit(void, Problem);
        created: bool = false,
        removed: bool = false,
        diagnosed: ?Problem = null,

        fn create(self: *@This()) void {
            self.created = true;
        }
        fn commit(_: *@This(), _: void) Work {
            return Work.fail(.{ .step = .commit, .errno = 7 });
        }
        fn rollback(self: *@This(), result: Result) void {
            self.removed = self.created;
            self.diagnosed = result.failure;
        }
    };
    var job: Job = .{};
    const work = Job.Work.sync(&job, Job.create)
        .flatMap(&job, Job.commit)
        .onError(&job, Job.rollback);
    try t.expect(!job.created and !job.removed);
    const result = work.run();
    try t.expect(job.created and job.removed);
    try t.expectEqual(.commit, result.failure.step);
    try t.expectEqual(7, result.failure.errno);
    try t.expectEqualDeep(result.failure, job.diagnosed.?);
}

test "suspend may construct a new composed branch for each run" {
    const Deferred = struct {
        choose_first: bool = true,

        fn toValue(_: void, n: u8) usize {
            return @as(usize, n) * 1000;
        }

        fn build(self: *@This()) @TypeOf(Num.succeed(0).map({}, toValue)) {
            const branch = if (self.choose_first) Num.succeed(3) else Num.fail(.missing);
            self.choose_first = !self.choose_first;
            return branch.map({}, toValue);
        }
    };
    var state: Deferred = .{};
    const program = fx.Effect(usize, Fault).@"suspend"(&state, Deferred.build);
    try t.expect(state.choose_first);
    try t.expectEqual(3000, program.run().success);
    try t.expectEqual(.missing, program.run().failure);
    try t.expectEqual(3000, program.run().success);
}

test "recover can replace the failure type and its own unsuccessful exits escape unchanged" {
    const Retry = struct {
        const Read = fx.Effect(u8, error{Exhausted});
        fn retry(_: void, fault: Fault) Read {
            return switch (fault) {
                .denied => Read.fail(error.Exhausted),
                .invalid => Read.die("malformed"),
                .missing => Read.interrupt(1),
            };
        }
    };
    const untouched = Num.succeed(5).recover({}, Retry.retry);
    try t.expect(@TypeOf(untouched).Failure == error{Exhausted});
    try t.expectEqual(5, untouched.run().success);
    try t.expectEqual(error.Exhausted, Num.fail(.denied).recover({}, Retry.retry).run().failure);
    try t.expectEqualStrings("malformed", Num.fail(.invalid).recover({}, Retry.retry).run().defect);
    try t.expectEqual(1, Num.fail(.missing).recover({}, Retry.retry).run().interrupted.?);
}

test "andThen and as preserve short circuits, borrow contexts, and change success types" {
    const Step = struct {
        fn increment(value: *u32) u32 {
            value.* += 1;
            return value.*;
        }
    };
    var count: u32 = 0;
    const second = fx.Effect(u32, Fault).sync(&count, Step.increment);
    const chain = Num.succeed(42).asVoid().andThen(second);
    try t.expectEqual(0, count);
    try t.expectEqual(1, chain.run().success);
    try t.expectEqualStrings("done", chain.as(@as([]const u8, "done")).run().success);
    try t.expectEqual(Fault.invalid, Num.fail(.invalid).andThen(second).asVoid().run().failure);
    try t.expectEqualStrings("stop", Num.die("stop").asVoid().andThen(second).run().defect);
    try t.expectEqual(88, Num.interrupt(88).andThen(second).run().interrupted.?);
    try t.expectEqual(2, count);
}

const Pass = struct {
    visits: usize = 0,
    stop: ?Outcome = null,

    fn visit(self: *Pass, item: u8, index: usize) Num {
        std.debug.assert(self.visits == index);
        self.visits += 1;
        if (index == 1) {
            if (self.stop) |*exit| return Num.sync(exit, read);
        }
        return Num.succeed(item + @as(u8, @intCast(index)));
    }

    fn read(exit: *const Outcome) Outcome {
        return exit.*;
    }
};

test "forEach borrows inputs and destination, checks lengths, and reruns in order" {
    var pass = Pass{};
    var values = [_]u8{ 2, 4, 7 };
    var results: [3]u8 = @splat(0);
    try t.expectError(error.LengthMismatch, fx.forEach(u8, &values, &pass, Pass.visit, results[0..2]));
    try t.expectError(error.LengthMismatch, fx.forEach(u8, values[0..1], &pass, Pass.visit, &results));
    const empty = try fx.forEach(u8, &.{}, &pass, Pass.visit, &.{});
    try t.expectEqual(0, empty.run().success.len);
    try t.expect(fx.forEachDiscard(u8, &.{}, &pass, Pass.visit).run() == .success);
    const plan = try fx.forEach(u8, &values, &pass, Pass.visit, &results);
    try t.expectEqual(0, pass.visits);
    const first = plan.run().success;
    try t.expectEqualSlices(u8, &.{ 2, 5, 9 }, first);
    try t.expectEqual(3, pass.visits);
    try t.expect(first.ptr == results[0..].ptr);
    pass.visits = 0;
    values[0] = 42;
    try t.expectEqualSlices(u8, &.{ 42, 5, 9 }, plan.run().success);
    try t.expectEqual(42, first[0]);
    pass.visits = 0;
    try t.expect(fx.forEachDiscard(u8, &values, &pass, Pass.visit).run() == .success);
    try t.expectEqual(3, pass.visits);
}

test "both traversal modes stop before constructing a later operation" {
    const input = [_]u8{ 1, 2, 3 };
    for ([_]Outcome{ .{ .failure = .denied }, .{ .defect = "bad" }, .{ .interrupted = 11 }, .{ .interrupted = null } }) |exit| {
        var pass = Pass{ .stop = exit };
        var out: [3]u8 = @splat(99);
        const collect = try fx.forEach(u8, &input, &pass, Pass.visit, &out);
        const discarded = fx.forEachDiscard(u8, &input, &pass, Pass.visit);
        const result = collect.run();
        try t.expectEqual(2, pass.visits);
        try t.expectEqualSlices(u8, &.{ 1, 99, 99 }, &out);
        pass.visits = 0;
        const other = discarded.run();
        try t.expectEqual(2, pass.visits);
        switch (exit) {
            .success => unreachable,
            inline else => |payload, tag| {
                try t.expectEqualDeep(payload, @field(result, @tagName(tag)));
                try t.expectEqualDeep(payload, @field(other, @tagName(tag)));
            },
        }
    }
}

test "discard traversal supports void success and stack usage independent of item count" {
    const Observe = struct {
        fn consume(_: void, _: u8, _: usize) Nothing {
            return Nothing.succeed({});
        }
    };
    const input: [100000]u8 = @splat(1);
    const plan = fx.forEachDiscard(u8, &input, {}, Observe.consume);
    try t.expect(plan.run() == .success);
}

test "attempt reruns a fallible callback and maps only returned errors" {
    const Request = struct {
        const Problem = error{ NotFound, Invalid };
        reads: u8 = 0,
        errors: u8 = 0,

        fn read(self: *@This()) Problem!u8 {
            self.reads += 1;
            return switch (self.reads) {
                1 => error.NotFound,
                2 => 42,
                else => error.Invalid,
            };
        }

        fn classify(self: *@This(), problem: Problem) Fault {
            self.errors += 1;
            return switch (problem) {
                error.NotFound => .missing,
                error.Invalid => .invalid,
            };
        }
    };
    var request: Request = .{};
    const op = Num.attempt(&request, Request.read, Request.classify);
    try t.expectEqual(0, request.reads);
    try t.expectEqual(Fault.missing, op.run().failure);
    try t.expectEqual(42, op.run().success);
    try t.expectEqual(1, request.errors);
    try t.expectEqual(Fault.invalid, op.run().failure);
    try t.expectEqual(2, request.errors);
}

test "attempt accepts void success and immutable input" {
    const Check = struct {
        fn require(allowed: *const bool) error{Denied}!void {
            if (!allowed.*) return error.Denied;
        }
        fn classify(_: *const bool, _: error{Denied}) Fault {
            return .denied;
        }
    };
    const yes = true;
    const no = false;
    try t.expect(Nothing.attempt(&yes, Check.require, Check.classify).run() == .success);
    try t.expectEqual(Fault.denied, Nothing.attempt(&no, Check.require, Check.classify).run().failure);
}

test "typed observers can replace failures before selective recovery" {
    const Stats = struct {
        observed: usize = 0,
        matched: usize = 0,
        handled: usize = 0,

        fn observe(self: *@This(), failure: Fault) Nothing {
            self.observed += 1;
            return switch (failure) {
                .denied => Nothing.interrupt(77),
                .missing => Nothing.succeed({}),
                .invalid => Nothing.fail(.missing),
            };
        }

        fn isMissing(self: *@This(), failure: Fault) bool {
            self.matched += 1;
            return failure == .missing;
        }

        fn fallback(self: *@This(), _: Fault) Num {
            self.handled += 1;
            return Num.succeed(9);
        }

        fn apply(self: *@This(), op: Num) Outcome {
            return op.tapError(self, observe).catchIf(self, isMissing, fallback).run();
        }
    };
    var stats: Stats = .{};
    try t.expectEqual(7, stats.apply(Num.succeed(7)).success);
    try t.expectEqualStrings("stop", stats.apply(Num.die("stop")).defect);
    try t.expectEqual(58, stats.apply(Num.interrupt(58)).interrupted.?);
    try t.expectEqualDeep(Stats{}, stats);
    try t.expectEqual(77, stats.apply(Num.fail(.denied)).interrupted.?);
    try t.expectEqual(9, stats.apply(Num.fail(.invalid)).success);
    try t.expectEqual(9, stats.apply(Num.fail(.missing)).success);
    const rejected = Num.fail(.invalid).catchIf(&stats, Stats.isMissing, Stats.fallback);
    try t.expectEqual(Fault.invalid, rejected.run().failure);
    try t.expectEqualDeep(Stats{ .observed = 3, .matched = 3, .handled = 2 }, stats);
}

test "leaf callbacks borrow the address of a slice or pointer, including reassignment" {
    const Access = struct {
        fn length(slice: *const []const u8) usize {
            return slice.*.len;
        }
        fn incrementSelected(current: **u8) u8 {
            current.*.* += 1;
            return current.*.*;
        }
    };
    var raw: []const u8 = "abc";
    const view: *const []const u8 = &raw;
    const length = fx.Effect(usize, Fault).sync(view, Access.length);
    try t.expectEqual(3, length.run().success);
    raw = "";
    try t.expectEqual(0, length.run().success);
    var left: u8 = 11;
    var right: u8 = 21;
    var current = &left;
    const increment = Num.sync(&current, Access.incrementSelected);
    try t.expectEqual(12, increment.run().success);
    current = &right;
    try t.expectEqual(22, increment.run().success);
    try t.expectEqual(12, left);
}

const Primary = struct {
    pub const Service = *const u8;
};
const Secondary = struct {
    pub const Service = *const u8;
};
const CounterKey = struct {
    pub const Service = *usize;
};

test "required and optional services use key identity, including keys of identical service type" {
    const read = fx.service(Primary, Fault);
    const optional = fx.serviceOption(Primary, Fault);
    const n: u8 = 7;
    const other: u8 = 8;
    try t.expectEqualStrings("Service not found: " ++ @typeName(Primary), read.run().defect);
    try t.expectEqual(null, optional.provideService(Secondary, &other).run().success);
    const pair = read.provideService(Secondary, &other).provideService(Primary, &n);
    try t.expectEqual(&n, pair.run().success);
    try t.expectEqual(&n, optional.provideService(Primary, &n).run().success.?);
    try t.expectEqual(null, optional.run().success);
}

test "nearest binding wins and returning from the inner plan restores the outer dependency" {
    const read = fx.service(Primary, Fault);
    const inner: u8 = 27;
    const outer: u8 = 45;
    const inspect = struct {
        fn check(expected: *const u8, got: *const u8) Nothing {
            return if (got == expected) Nothing.succeed({}) else Nothing.fail(.invalid);
        }
    }.check;
    const nested = read.provideService(Primary, &inner).flatMap(&inner, inspect).andThen(read);
    try t.expectEqual(&outer, nested.provideService(Primary, &outer).run().success);
    try t.expect(nested.run() == .defect);
}

test "suspended and sequential operations borrow live services without caching or leaking a binding" {
    const Work = struct {
        fn bump(_: void, counter: *usize) void {
            counter.* += 1;
        }
        fn current(_: void) fx.Effect(*usize, Fault) {
            return fx.service(CounterKey, Fault);
        }
        fn visit(_: void, _: u8, _: usize) @TypeOf(current({}).map({}, bump)) {
            return fx.Effect(*usize, Fault).@"suspend"({}, current).map({}, bump);
        }
    };
    var counter: usize = 0;
    const batch = fx.forEachDiscard(u8, "abcd", {}, Work.visit);
    const plan = batch.provideService(CounterKey, &counter);
    try t.expectEqual(0, counter);
    try t.expect(plan.run() == .success);
    try t.expectEqual(4, counter);
    try t.expect(batch.run() == .defect);
    try t.expect(plan.run() == .success);
    try t.expectEqual(8, counter);
}

test "an existing run-only operation composes with native plans" {
    const Adapter = struct {
        pub const Value = u8;
        pub const Failure = Fault;

        pub fn run(_: @This()) Outcome {
            return .{ .success = 42 };
        }
    };
    try t.expectEqual(42, Num.succeed(7).andThen(Adapter{}).run().success);
}

test "a fresh run inside a callback has its own environment" {
    const View = struct {
        fn inspect(_: void, value: *const u8) u8 {
            return if (fx.serviceOption(Primary, Fault).run().success == null) value.* else 0;
        }
    };
    const value: u8 = 9;
    const operation = fx.service(Primary, Fault).map({}, View.inspect).provideService(Primary, &value);
    try t.expectEqual(9, operation.run().success);
}

test "a run-only operation may return a view of its own storage" {
    const Inline = struct {
        pub const Value = []const u8;
        pub const Failure = Fault;
        bytes: [64]u8 = @splat('x'),
        pub fn run(self: *const @This()) fx.Exit(Value, Failure) {
            return .{ .success = &self.bytes };
        }
    };
    const plan = Num.succeed(7).andThen(Inline{});
    const got = plan.run().success;
    try t.expectEqual(@intFromPtr(&plan.node.second.bytes), @intFromPtr(got.ptr));
}

test "a suspended plan borrowed through a pointer inherits services" {
    const Read = fx.Effect(Primary.Service, Fault);
    const Forward = struct {
        fn get(plan: *const Read) *const Read {
            return plan;
        }
    };
    const value: u8 = 99;
    const read = fx.service(Primary, Fault);
    const result = Read.@"suspend"(&read, Forward.get).provideService(Primary, &value).run();
    try t.expect(result == .success);
    try t.expectEqual(&value, result.success);
}

test "success, failure and resource callbacks return plans that inherit the caller's bindings" {
    const Read = fx.Effect(Primary.Service, Fault);
    const Handlers = struct {
        fn read(_: *bool, _: u8) Read {
            return fx.service(Primary, Fault);
        }
        fn onFailure(_: void, _: Fault) Read {
            return fx.service(Primary, Fault);
        }
        fn accepts(_: void, err: Fault) bool {
            return err == .missing;
        }
        fn release(released: *bool, _: u8, result: fx.Exit(Primary.Service, Fault)) void {
            released.* = result == .success;
        }
    };
    const value: u8 = 81;
    var released = false;
    const start = Num.succeed(3);
    const fail = Read.fail(.missing);
    const bind = start.flatMap(&released, Handlers.read);
    try t.expectEqual(&value, bind.provideService(Primary, &value).run().success);
    const tapped = start.tap(&released, Handlers.read);
    try t.expectEqual(3, tapped.provideService(Primary, &value).run().success);
    const observed = fail.tapError({}, Handlers.onFailure);
    try t.expectEqual(Fault.missing, observed.provideService(Primary, &value).run().failure);
    const recovered = fail.catchIf({}, Handlers.accepts, Handlers.onFailure);
    try t.expectEqual(&value, recovered.provideService(Primary, &value).run().success);
    const fallback = fail.recover({}, Handlers.onFailure);
    try t.expectEqual(&value, fallback.provideService(Primary, &value).run().success);
    const resource = start.acquireUseRelease(&released, Handlers.read, Handlers.release);
    try t.expect(!released);
    try t.expectEqual(&value, resource.provideService(Primary, &value).run().success);
    try t.expect(released);
}

test "all retains tuple positions, field names and heterogeneous types" {
    const text = fx.Effect([]const u8, Fault).succeed("ready");
    const tick = Num.succeed(7);
    const pair = fx.all(Fault, .{ text, tick });
    const values = pair.run().success;
    try t.expectEqualStrings("ready", values[0]);
    try t.expectEqual(7, values[1]);
    const record = fx.all(Fault, .{ .count = tick, .describe = pair, .empty = tick.asVoid() });
    const fields = record.run().success;
    try t.expectEqual(7, fields.count);
    try t.expectEqualStrings("ready", fields.describe[0]);
    try t.expectEqual(7, fields.describe[1]);
    try t.expectEqual({}, fields.empty);
    try t.expect(fx.all(Fault, .{}).run() == .success);
    try t.expect(fx.all(Fault, struct {}{}).run() == .success);
}

test "all runs lazily in declaration order and preserves the first unsuccessful exit" {
    const State = struct {
        count: u8 = 0,
        fn next(self: *@This()) u8 {
            self.count += 1;
            return self.count;
        }
    };
    var state: State = .{};
    const number = Num.sync(&state, State.next);
    const serial = fx.all(Fault, .{ .z = number, .a = number });
    try t.expectEqual(0, state.count);
    const first = serial.run().success;
    try t.expectEqual(1, first.z);
    try t.expectEqual(2, first.a);
    try t.expectEqual(3, serial.run().success.z);
    try t.expectEqual(4, state.count);
    const failed = fx.all(Fault, .{ number, Num.fail(.denied), number });
    try t.expectEqual(Fault.denied, failed.run().failure);
    try t.expectEqual(5, state.count);
    try t.expectEqualStrings("stop", fx.all(Fault, .{ Num.die("stop"), number }).run().defect);
    try t.expectEqual(12, fx.all(Fault, .{ Num.interrupt(12), number }).run().interrupted.?);
    try t.expectEqual(5, state.count);
}

test "groups inherit the current environment and keep overrides local to a field" {
    const inner: u8 = 8;
    const outer: u8 = 9;
    const read = fx.service(Primary, Fault);
    const pair = fx.all(Fault, .{ .inner = read.provideService(Primary, &inner), .outer = read });
    try t.expect(pair.run() == .defect);
    const scoped = pair.provideService(Primary, &outer).run().success;
    try t.expectEqual(&inner, scoped.inner);
    try t.expectEqual(&outer, scoped.outer);
}

test "a host classifier sees only typed failures and never interprets success or interruption IDs as codes" {
    const Host = struct {
        fn unexpected(_: Fault) fx.ErrorStatus {
            @panic("classifier called outside the failure channel");
        }
    };
    const options: fx.HostOptions(Fault) = .{ .classify = Host.unexpected };
    const ok = Num.succeed(7).run();
    try t.expectEqual(fx.HostStatus{ .code = 0, .report_error = false }, ok.hostStatus(options));
    for ([_]?u64{ null, 0, 17, 143 }) |id| {
        const stopped = Num.interrupt(id).run();
        try t.expectEqual(fx.HostStatus{ .code = 130, .report_error = false }, stopped.hostStatus(options));
    }
    const defect = Num.die("").run();
    try t.expectEqual(fx.HostStatus{ .code = 1, .report_error = true }, defect.hostStatus(options));
    try t.expectEqual(fx.HostStatus{ .code = 1, .report_error = false }, defect.hostStatus(.{ .disable_error_reporting = true }));
}

test "failure code and reporting are independent across all byte values" {
    const Issue = union(enum) { plain, custom: fx.ErrorStatus };
    const Classifier = struct {
        fn apply(issue: Issue) fx.ErrorStatus {
            return switch (issue) {
                .plain => .{},
                .custom => |status| status,
            };
        }
    };
    const Plan = fx.Effect(void, Issue);
    const plain = Plan.fail(.plain).run();
    try t.expectEqual(fx.HostStatus{ .code = 1, .report_error = true }, plain.hostStatus(.{}));
    try t.expectEqual(plain.hostStatus(.{}), plain.hostStatus(.{ .classify = Classifier.apply }));
    for (0..256) |i| {
        const code: u8 = @intCast(i);
        for ([_]bool{ true, false }) |report| {
            const failed = Plan.fail(.{ .custom = .{ .code = code, .report_error = report } }).run();
            for ([_]bool{ true, false }) |disabled| {
                const result = failed.hostStatus(.{ .classify = Classifier.apply, .disable_error_reporting = disabled });
                try t.expectEqual(code, result.code);
                try t.expectEqual(report and !disabled, result.report_error);
            }
            try t.expectEqual(plain.hostStatus(.{}), failed.hostStatus(.{}));
        }
    }
}

test "host statuses accept Zig error sets and infallible plans" {
    const Host = struct {
        fn usage(_: error{Usage}) fx.ErrorStatus {
            return .{ .code = 2 };
        }
    };
    const usage = fx.Effect(void, error{Usage}).fail(error.Usage).run();
    try t.expectEqual(fx.HostStatus{ .code = 2, .report_error = true }, usage.hostStatus(.{ .classify = Host.usage }));
    const infallible: fx.Exit(void, noreturn) = .{ .success = {} };
    try t.expectEqual(fx.HostStatus{ .code = 0, .report_error = false }, infallible.hostStatus(.{}));
}
