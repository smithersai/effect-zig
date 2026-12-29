const std = @import("std");
const t = std.testing;
const fx = @import("root.zig");
const Fault = enum { missing };
const Unit = fx.Effect(void, Fault);
const Handle = fx.Effect(*u8, Fault);

const Trace = struct {
    events: [24]u8 = undefined,
    n: usize = 0,
    handle: u8 = 0,
    tag: ?fx.ScopeExit = null,

    fn record(self: *Trace, c: u8) void {
        self.events[self.n] = c;
        self.n += 1;
    }

    fn expect(self: *Trace, text: []const u8) !void {
        try t.expectEqualStrings(text, self.events[0..self.n]);
        self.n = 0;
    }

    fn open(self: *Trace) *u8 {
        self.record('o');
        self.handle += 1;
        return &self.handle;
    }

    fn release(self: *Trace, handle: *u8, tag: fx.ScopeExit) void {
        std.debug.assert(handle == &self.handle);
        handle.* -= 1;
        self.record('r');
        self.tag = tag;
    }

    fn inner(self: *Trace, tag: fx.ScopeExit) void {
        self.record('i');
        self.tag = tag;
    }

    fn outer(self: *Trace, tag: fx.ScopeExit) void {
        self.record('a');
        self.tag = tag;
    }

    fn observe(self: *Trace, _: fx.Exit(void, Fault)) void {
        self.record('x');
    }

    const Lease = @TypeOf(Handle.succeed(undefined).acquireRelease(@as(*Trace, undefined), release));

    fn lease(self: *Trace) Lease {
        return Handle.sync(self, open).acquireRelease(self, release);
    }

    fn retry(self: *Trace, _: Fault) Lease {
        return self.lease();
    }

    fn later(self: *Trace, _: void) Lease {
        return self.lease();
    }
};

test "register on successful acquisition, even with nested registrations" {
    var log: Trace = .{};
    const acquire = fx.addFinalizer(Fault, &log, Trace.inner).andThen(Handle.sync(&log, Trace.open));
    const op = acquire.acquireRelease(&log, Trace.release).asVoid();
    const plan = fx.scoped(2, op.onExit(&log, Trace.observe)).onExit(&log, Trace.observe);
    try log.expect("");
    for (0..2) |_| {
        try t.expect(plan.run() == .success);
        try log.expect("oxrix");
        try t.expectEqual(fx.ScopeExit.success, log.tag.?);
        try t.expectEqual(0, log.handle);
    }
    try t.expectEqualStrings("Scope full", fx.scoped(1, op).run().defect);
    try log.expect("");
}

test "release after unsuccessful uses preserves the exact exit" {
    var log: Trace = .{};
    const values = [_]Unit{ Unit.succeed({}), Unit.fail(.missing), Unit.die("no disk"), Unit.interrupt(19) };
    for (values, [_]fx.ScopeExit{ .success, .failure, .defect, .interrupted }) |value, tag| {
        const operation = fx.addFinalizer(Fault, &log, Trace.outer).andThen(log.lease())
            .andThen(fx.addFinalizer(Fault, &log, Trace.inner)).andThen(value);
        try t.expectEqualDeep(value.run(), fx.scoped(3, operation).run());
        try log.expect("oira");
        try t.expectEqual(tag, log.tag.?);
        try t.expectEqual(0, log.handle);
    }
}

test "a failed acquisition gives capacity back without losing earlier registrations" {
    var log: Trace = .{};
    const begin = fx.addFinalizer(Fault, &log, Trace.inner);
    const op = begin.andThen(Handle.fail(.missing)).acquireRelease(&log, Trace.release);
    try t.expect(fx.scoped(2, op.recover(&log, Trace.retry).asVoid()).run() == .success);
    try log.expect("ori");
    for ([_]Handle{ Handle.fail(.missing), Handle.die("gone"), Handle.interrupt(null) }) |bad| {
        const attempt = begin.andThen(bad).acquireRelease(&log, Trace.release);
        try t.expectEqualDeep(bad.run(), fx.scoped(2, attempt).run());
        try log.expect("i");
    }
}

test "reject missing and exhausted scopes before acquisition, including a full nested scope" {
    var log: Trace = .{};
    const action = log.lease().asVoid();
    const before = fx.addFinalizer(Fault, &log, Trace.outer);
    try t.expectEqualStrings("Missing scope", action.run().defect);
    try t.expectEqualStrings("Missing scope", before.run().defect);
    try t.expect(fx.scoped(0, Unit.succeed({})).run() == .success);
    try t.expectEqualStrings("Scope full", fx.scoped(0, before).run().defect);
    try t.expectEqualStrings("Scope full", fx.scoped(0, action).run().defect);
    const child = fx.scoped(1, fx.addFinalizer(Fault, &log, Trace.inner).andThen(action));
    try t.expectEqualStrings("Scope full", fx.scoped(8, before.andThen(child)).run().defect);
    try log.expect("ia");
    try t.expectEqual(fx.ScopeExit.defect, log.tag.?);
}

test "deferred plans copy pointer values, and registrations resume in the parent scope" {
    var log: Trace = .{};
    const child = fx.scoped(1, Handle.@"suspend"(&log, Trace.lease).asVoid());
    const action = child.flatMap(&log, Trace.later).andThen(fx.addFinalizer(Fault, &log, Trace.outer));
    try t.expect(fx.scoped(2, action).run() == .success);
    try log.expect("oroar");
    try t.expectEqual(0, log.handle);
}

test "reentrant cleanup starts an independent scope and can use a borrowed service" {
    const State = struct {
        const Self = @This();
        pub const Service = *Self;
        calls: usize = 0,
        released: usize = 0,

        fn close(state: *Self, value: *Self, tag: fx.ScopeExit) void {
            std.debug.assert(value == state and tag == .success);
            state.calls += 1;
            if (state.calls == 1) state.runOnce();
            state.released += 1;
        }

        fn runOnce(state: *Self) void {
            const plan = fx.service(Self, Fault).acquireRelease(state, close).asVoid();
            const out = fx.scoped(1, plan).provideService(Self, state).run();
            std.debug.assert(out == .success);
        }
    };
    var data: State = .{};
    data.runOnce();
    try t.expectEqual(2, data.calls);
    try t.expectEqual(2, data.released);
}

test "immutable resources and contexts survive a temporary plan until close" {
    const Log = struct {
        const Self = @This();
        count: *u32,

        fn finish(self: *const Self, n: *const u32, tag: fx.ScopeExit) void {
            std.debug.assert(n == self.count and tag == .success);
            self.count.* += 1;
        }

        fn done(_: void, tag: fx.ScopeExit) void {
            std.debug.assert(tag == .success);
        }
    };
    var count: u32 = 0;
    const log = Log{ .count = &count };
    const action = fx.Effect(*const u32, noreturn).succeed(&count).acquireRelease(&log, Log.finish);
    const plan = action.andThen(fx.addFinalizer(noreturn, {}, Log.done));
    try t.expect(fx.scoped(2, plan).run() == .success);
    try t.expectEqual(1, count);
}
