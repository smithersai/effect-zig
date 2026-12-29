const std = @import("std");
const fx = @import("effect");

const Number = fx.Effect(i32, i32);
const Exit = fx.Exit(i32, i32);
const Tag = enum { success, failure, defect, interrupted };
const Request = struct {
    kind: enum { scope, nested, tuple, record, service, chain, resource, tap, tap_error, catch_if, attempt, sequence, collect, discard },
    seed: i32,
    bound: bool = false,
    length: usize = 0,
    at: usize = 0,
    mode: Tag,
    acquire: Tag = .success,
    recover: bool = false,
};

fn outcome(mode: Tag, n: i32) Number {
    return switch (mode) {
        .success => Number.succeed(n * 2),
        .failure => Number.fail(n * 3),
        .defect => Number.die("stop"),
        .interrupted => Number.interrupt(null),
    };
}

const Limit = struct {
    pub const Service = *const i32;
};
const Unrelated = struct {
    pub const Service = *const i32;
};

const Trace = struct {
    item: Request,
    events: [10][]const u8 = undefined,
    count: usize = 0,

    fn record(self: *Trace, event: []const u8) void {
        self.events[self.count] = event;
        self.count += 1;
    }

    fn start(self: *Trace) Number {
        self.record("start");
        return Number.sync(self, read);
    }

    fn inner(self: *Trace, value: *const i32) Number {
        std.debug.assert(value.* == self.item.seed);
        self.record("inner");
        return outcome(self.item.mode, value.*);
    }

    fn optional(self: *Trace, value: ?*const i32) i32 {
        self.record(if (value != null) "present" else "absent");
        return if (value) |n| n.* else -1;
    }

    const Outer = @TypeOf(fx.serviceOption(Limit, i32).map(@as(*Trace, undefined), optional));

    fn readOuter(self: *Trace) Outer {
        return fx.serviceOption(Limit, i32).map(self, optional);
    }

    fn recoverOuter(self: *Trace, err: i32) Outer {
        std.debug.assert(err == self.item.seed * 3);
        self.record("recover");
        return self.readOuter();
    }

    fn read(self: *Trace) i32 {
        self.record("read");
        return self.item.seed;
    }

    fn add(self: *Trace, n: i32) i32 {
        self.record("map");
        return n + 2;
    }

    fn bind(self: *Trace, n: i32) Number {
        self.record("bind");
        return outcome(self.item.mode, n);
    }

    fn use(self: *Trace, n: i32) Number {
        self.record("use");
        return outcome(self.item.mode, n);
    }

    fn observe(self: *Trace, n: i32) @TypeOf(Number.succeed(0).asVoid()) {
        return self.use(n).asVoid();
    }

    fn attempt(self: *Trace) error{Unavailable}!i32 {
        self.record("attempt");
        if (self.item.mode == .failure) return error.Unavailable;
        return self.item.seed * 2;
    }

    fn classify(self: *Trace, _: error{Unavailable}) i32 {
        self.record("classify");
        return self.item.seed * 3;
    }

    fn accepts(self: *Trace, err: i32) bool {
        std.debug.assert(err == self.item.seed * 3);
        self.record("predicate");
        return self.item.recover;
    }

    fn then(self: *Trace) Number {
        self.record("second");
        return outcome(self.item.mode, self.item.seed);
    }

    fn part(self: *Trace, comptime index: usize) Number {
        const Callback = struct {
            fn run(ctx: *Trace) Number {
                return ctx.element(ctx.item.seed + @as(i32, @intCast(index)), index);
            }
        };
        return Number.@"suspend"(self, Callback.run);
    }

    fn element(self: *Trace, n: i32, index: usize) Number {
        self.record(([_][]const u8{ "a", "b", "c", "d" })[index]);
        return outcome(if (self.item.at == index) self.item.mode else .success, n);
    }

    fn checksum(self: *Trace, values: []const i32) i32 {
        self.record("checksum");
        var total: i32 = 0;
        for (values, 0..) |n, i| total += @as(i32, @intCast(i + 1)) * n;
        return total;
    }

    fn cleanupNamed(comptime name: []const u8) fn (*Trace, fx.ScopeExit) void {
        return struct {
            fn run(self: *Trace, tag: fx.ScopeExit) void {
                switch (tag) {
                    inline else => |value| self.record(name ++ "." ++ @tagName(value)),
                }
            }
        }.run;
    }

    fn open(self: *Trace) Number {
        self.record("open");
        return outcome(self.item.acquire, self.item.seed);
    }

    fn handle(self: *Trace, value: i32) *const i32 {
        std.debug.assert(value == self.item.seed * 2);
        return &self.item.seed;
    }

    fn close(self: *Trace, ptr: *const i32, tag: fx.ScopeExit) void {
        std.debug.assert(ptr == &self.item.seed);
        cleanupNamed("release")(self, tag);
    }

    fn work(self: *Trace) Number {
        return self.use(self.item.seed);
    }

    fn reportScope(self: *Trace, w: *std.Io.Writer, body: anytype) !void {
        const before = fx.addFinalizer(i32, self, cleanupNamed("before"));
        if (self.item.recover) {
            try self.report(w, fx.scoped(4, before.andThen(body.recover(self, recover))));
        } else {
            try self.report(w, fx.scoped(4, before.andThen(body)));
        }
    }

    fn release(self: *Trace, n: i32, result: Exit) void {
        std.debug.assert(n == self.item.seed * 2);
        switch (result) {
            inline else => |_, tag| self.record("release." ++ @tagName(tag)),
        }
    }

    fn after(self: *Trace, n: i32) i32 {
        self.record("after");
        return n + 1;
    }

    fn mapError(self: *Trace, n: i32) i32 {
        self.record("mapError");
        return n - 7;
    }

    fn cleanup(self: *Trace, _: Exit) void {
        self.record("cleanup");
    }

    fn finish(self: *Trace, result: Exit) void {
        switch (result) {
            inline else => |_, tag| self.record("finish." ++ @tagName(tag)),
        }
    }

    fn recover(self: *Trace, n: i32) Number {
        self.record("recover");
        return Number.succeed(n + 42);
    }

    fn hostPolicy(n: i32) fx.ErrorStatus {
        return .{ .code = @intCast(@mod(n, 256)), .report_error = @mod(n, 2) == 0 };
    }

    fn report(self: *Trace, w: *std.Io.Writer, operation: anytype) !void {
        if (self.count != 0) return error.EagerExecution;
        try w.writeByte('[');
        for (0..2) |iteration| {
            if (iteration != 0) try w.writeByte(',');
            self.count = 0;
            const result = operation.run();
            const value: ?i32 = switch (result) {
                .success, .failure => |n| n,
                .defect, .interrupted => null,
            };
            const defect: ?[]const u8 = if (result == .defect) result.defect else null;
            try std.json.Stringify.value(.{
                .tag = @tagName(result),
                .value = value,
                .defect = defect,
                .host = result.hostStatus(.{}),
                .custom = result.hostStatus(.{
                    .classify = hostPolicy,
                    .disable_error_reporting = iteration != 0,
                }),
                .trace = self.events[0..self.count],
            }, .{}, w);
        }
        try w.writeByte(']');
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    var input_buffer: [4096]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(init.io, &input_buffer);
    const bytes = try input.interface.allocRemaining(arena, .limited(1 << 20));
    const items = try std.json.parseFromSliceLeaky([]const Request, arena, bytes, .{});
    var output_buffer: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writer(init.io, &output_buffer);
    const w = &output.interface;
    try w.writeByte('[');
    for (items, 0..) |item, i| {
        if (i != 0) try w.writeByte(',');
        var trace = Trace{ .item = item };
        const acquire = outcome(item.acquire, item.seed);
        switch (item.kind) {
            .scope, .nested => {
                const resource = fx.addFinalizer(i32, &trace, Trace.cleanupNamed("acquiring"))
                    .andThen(Number.@"suspend"(&trace, Trace.open))
                    .map(&trace, Trace.handle)
                    .acquireRelease(&trace, Trace.close);
                const action = resource.andThen(fx.addFinalizer(i32, &trace, Trace.cleanupNamed("using")))
                    .andThen(Number.@"suspend"(&trace, Trace.work));
                if (item.kind == .nested) {
                    try trace.reportScope(w, fx.scoped(3, action));
                } else {
                    try trace.reportScope(w, action);
                }
                continue;
            },
            .tuple => {
                const group = fx.all(i32, .{ trace.part(0), trace.part(1), trace.part(2) });
                const Sum = struct {
                    fn total(_: void, values: @TypeOf(group).Value) i32 {
                        return values[0] + 2 * values[1] + 3 * values[2];
                    }
                };
                try trace.report(w, group.map({}, Sum.total));
                continue;
            },
            .record => {
                const group = fx.all(i32, .{ .z = trace.part(0), .a = trace.part(1), .m = trace.part(2) });
                const Sum = struct {
                    fn total(_: void, values: @TypeOf(group).Value) i32 {
                        return values.z + 2 * values.a + 3 * values.m;
                    }
                };
                try trace.report(w, group.map({}, Sum.total));
                continue;
            },
            .service => {
                const other: i32 = 17;
                const outer = item.seed + 1;
                const plan = fx.service(Limit, i32)
                    .flatMap(&trace, Trace.inner)
                    .provideService(Limit, &item.seed)
                    .andThen(trace.readOuter())
                    .recover(&trace, Trace.recoverOuter)
                    .provideService(Unrelated, &other);
                if (item.bound) {
                    try trace.report(w, plan.provideService(Limit, &outer));
                } else {
                    try trace.report(w, plan);
                }
                continue;
            },
            .sequence => {
                const next = Number.@"suspend"(&trace, Trace.then);
                try trace.report(w, acquire.asVoid().andThen(next));
                continue;
            },
            .collect, .discard => {
                const inputs = [_]i32{ item.seed, item.seed + 1, item.seed - 2, item.seed + 3 };
                const slice = inputs[0..item.length];
                if (item.kind == .discard) {
                    try trace.report(w, fx.forEachDiscard(i32, slice, &trace, Trace.element).as(item.seed));
                } else {
                    var results: [4]i32 = undefined;
                    const sequence = try fx.forEach(i32, slice, &trace, Trace.element, results[0..item.length]);
                    try trace.report(w, sequence.map(&trace, Trace.checksum));
                }
                continue;
            },
            .attempt => {
                const attempt = Number.attempt(&trace, Trace.attempt, Trace.classify);
                if (item.recover) {
                    try trace.report(w, attempt.recover(&trace, Trace.recover));
                } else {
                    try trace.report(w, attempt);
                }
                continue;
            },
            .catch_if => {
                try trace.report(w, acquire.catchIf(&trace, Trace.accepts, Trace.use));
                continue;
            },
            .tap_error => {
                try trace.report(w, acquire.tapError(&trace, Trace.observe));
                continue;
            },
            .tap => {
                try trace.report(w, acquire.tap(&trace, Trace.observe));
                continue;
            },
            .resource => {
                try trace.report(w, acquire.acquireUseRelease(&trace, Trace.use, Trace.release));
                continue;
            },
            .chain => {},
        }
        const op = Number.@"suspend"(&trace, Trace.start)
            .map(&trace, Trace.add)
            .flatMap(&trace, Trace.bind)
            .map(&trace, Trace.after)
            .mapError(&trace, Trace.mapError)
            .onError(&trace, Trace.cleanup)
            .onExit(&trace, Trace.finish);
        if (item.recover) {
            try trace.report(w, op.recover(&trace, Trace.recover));
        } else {
            try trace.report(w, op);
        }
    }
    try w.writeAll("]\n");
    try w.flush();
}
