fn square(x: u32) u32 {
    return x * x;
}

comptime {
    const a = square(3);
    const b = square(3);
    _ = a + b;
}
