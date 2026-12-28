const std = @import("std");
const fx = @import("effect");
const Quantity = fx.Effect(u32, enum { empty });

fn requireAvailable(_: void, count: u32) Quantity {
    return if (count == 0) Quantity.fail(.empty) else Quantity.succeed(count);
}

fn reserveOne(_: void, count: u32) u32 {
    return count - 1;
}

pub fn main() void {
    for ([_]u32{ 3, 0 }) |count| {
        const reserve = Quantity.succeed(count)
            .flatMap({}, requireAvailable)
            .map({}, reserveOne);
        switch (reserve.run()) {
            .success => |remaining| std.debug.print("remaining {d}\n", .{remaining}),
            .failure => |problem| std.debug.print("{s}\n", .{@tagName(problem)}),
            .defect, .interrupted => unreachable,
        }
    }
}
