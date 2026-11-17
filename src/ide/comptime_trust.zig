//! Which projects may be analyzed at comptime. Asking zigct about a project runs its `build.zig`
//! (that is how the module graph is found), and a build script is arbitrary code, so nothing starts
//! for a project until the user said it is trusted. The answer is remembered per project folder.
//!
//! The list lives in the user's config directory (`~/.config/zigui-ide/trusted_projects.txt`, one
//! absolute path per line, `#` comments), never inside the project: a repository must not be able
//! to trust itself by shipping the file. Opening the same folder through another path (a symlink)
//! asks again, which errs on the safe side.
//!
//!     if (!comptime_trust.isTrusted(gpa, io, environ, project.root)) { ...ask the user... }
//!     try comptime_trust.setTrusted(gpa, io, environ, project.root, true);

const std = @import("std");
const settings = @import("settings.zig");

pub const file_name = "trusted_projects.txt";

fn normalized(root: []const u8) []const u8 {
    return if (root.len > 1) std.mem.trimEnd(u8, root, "/\\") else root;
}

/// Is `root` named in `text` (the list's contents)?
pub fn contains(text: []const u8, root: []const u8) bool {
    const want = normalized(root);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.eql(u8, normalized(line), want)) return true;
    }
    return false;
}

/// The list's contents with `root` added or removed (comments and other entries are kept).
pub fn with(gpa: std.mem.Allocator, text: []const u8, root: []const u8, trusted: bool) ![]u8 {
    const want = normalized(root);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        if (line[0] != '#' and std.mem.eql(u8, normalized(line), want)) continue;
        try out.appendSlice(gpa, line);
        try out.append(gpa, '\n');
    }
    if (trusted) {
        try out.appendSlice(gpa, want);
        try out.append(gpa, '\n');
    }
    return out.toOwnedSlice(gpa);
}

fn listPath(gpa: std.mem.Allocator, environ: ?*const std.process.Environ.Map) !?[]u8 {
    const dir = (try settings.globalDir(gpa, environ)) orelse return null;
    defer gpa.free(dir);
    return try std.fs.path.join(gpa, &.{ dir, file_name });
}

pub fn isTrusted(gpa: std.mem.Allocator, io: std.Io, environ: ?*const std.process.Environ.Map, root: []const u8) bool {
    const path = (listPath(gpa, environ) catch return false) orelse return false;
    defer gpa.free(path);
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20)) catch return false;
    defer gpa.free(text);
    return contains(text, root);
}

/// Remember (or forget) the choice. Fails when the config directory is unknown or not writable;
/// the caller then keeps the answer for this session only.
pub fn setTrusted(gpa: std.mem.Allocator, io: std.Io, environ: ?*const std.process.Environ.Map, root: []const u8, trusted: bool) !void {
    const path = (try listPath(gpa, environ)) orelse return error.NoConfigDirectory;
    defer gpa.free(path);
    const old = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20)) catch try gpa.dupe(u8, "# Projects whose build.zig the IDE may run for comptime analysis.\n");
    defer gpa.free(old);
    const text = try with(gpa, old, root, trusted);
    defer gpa.free(text);
    if (std.fs.path.dirname(path)) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text });
}

const testing = std.testing;

test "trust list: contains ignores comments, blanks and trailing slashes" {
    const text = "# note\n\n/home/a/proj\n/home/b/other/\n";
    try testing.expect(contains(text, "/home/a/proj"));
    try testing.expect(contains(text, "/home/a/proj/"));
    try testing.expect(contains(text, "/home/b/other"));
    try testing.expect(!contains(text, "/home/a"));
    try testing.expect(!contains(text, "/home/a/proj2"));
    try testing.expect(!contains("# /home/c\n", "/home/c"));
}

test "trust list: adding is idempotent and removing keeps the rest" {
    const gpa = testing.allocator;
    const a = try with(gpa, "# head\n", "/p/one", true);
    defer gpa.free(a);
    const b = try with(gpa, a, "/p/two", true);
    defer gpa.free(b);
    const c = try with(gpa, b, "/p/one/", true);
    defer gpa.free(c);
    try testing.expectEqualStrings("# head\n/p/two\n/p/one\n", c);
    const d = try with(gpa, c, "/p/two", false);
    defer gpa.free(d);
    try testing.expectEqualStrings("# head\n/p/one\n", d);
}

test "trust is stored in the user's config directory and survives a reload" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPathFile(io, ".", &buf);
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("XDG_CONFIG_HOME", buf[0..n]);
    try testing.expect(!isTrusted(testing.allocator, io, &env, "/work/proj"));
    try setTrusted(testing.allocator, io, &env, "/work/proj", true);
    try testing.expect(isTrusted(testing.allocator, io, &env, "/work/proj"));
    try testing.expect(!isTrusted(testing.allocator, io, &env, "/work/other"));
    try setTrusted(testing.allocator, io, &env, "/work/proj", false);
    try testing.expect(!isTrusted(testing.allocator, io, &env, "/work/proj"));
    // No config directory known: not trusted, and saving says why.
    var none = std.process.Environ.Map.init(testing.allocator);
    defer none.deinit();
    try testing.expect(!isTrusted(testing.allocator, io, &none, "/work/proj"));
    try testing.expectError(error.NoConfigDirectory, setTrusted(testing.allocator, io, &none, "/work/proj", true));
}
