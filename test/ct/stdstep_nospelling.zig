const std = @import("std");

const List = comptime blk: {
    break :blk std.ArrayList(u32);
};

comptime {
    _ = List;
}
