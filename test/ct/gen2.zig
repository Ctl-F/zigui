fn Pair(comptime A: type, comptime B: type) type {
    return struct {
        first: A,
        second: B,
        const Self = @This();
        pub fn swap(self: Self) Pair(B, A) {
            return .{ .first = self.second, .second = self.first };
        }
    };
}

const Color = enum { red, green };

comptime {
    const P = Pair(u32, Color);
    const x: P = .{ .first = 1, .second = .green };
    const Q = Pair(P, P);
    const q: Q = .{ .first = x, .second = x };
    _ = q;
}
