const std = @import("std");

fn Pair(comptime T: type) type {
    return struct {
        a: T,
        b: u8 = 3,
        pub const tag = 1;
        pub fn get(self: @This()) T {
            return self.a;
        }
    };
}

const P = Pair(u32);
const N = 6 * 7;
const E = enum { x, y };
const L = std.ArrayList(u8);
const U = union(enum) { i: i32, f: f32 };
