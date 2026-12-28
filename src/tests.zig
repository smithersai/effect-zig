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
