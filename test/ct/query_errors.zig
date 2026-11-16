const Good = struct { a: u8 };
const Bad = @compileError("nope");

fn Gen(comptime n: usize) type {
    if (n == 0) @compileError("zero");
    return [n]u8;
}
