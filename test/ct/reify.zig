comptime {
    const S = @Struct(.auto, null, &.{ "a", "b" }, &.{ u8, u16 }, &@splat(.{}));
    const s: S = .{ .a = 1, .b = 2 };
    _ = s;
}
