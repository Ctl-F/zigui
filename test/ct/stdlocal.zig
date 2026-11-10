const std = @import("std");

const Foo = struct {
    payload: u32,
};

pub fn main(init: std.process.Init) !void {
    const List = comptime blk: {
        _ = 10;
        const t = std.ArrayList(Foo);
        _ = 145;
        break :blk t;
    };
    var a: List = .empty;
    defer a.deinit(init.gpa);
}

comptime {
    _ = &main;
}
