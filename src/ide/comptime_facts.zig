//! Facts about comptime-generated types and values, as zigct reports them (`zigct/fact` and
//! `zigct/deps` events, see tools/zigct/README.md), and the cache that keeps them. No process and
//! no UI in here: the query runner feeds `Entry.fromEvents`, hover and completion read `Store`.
//!
//!     var store = Store.init(gpa, 2 * 1024 * 1024);
//!     var hasher = FileHasher.init(gpa, io);
//!     const key = try makeKey(gpa, "src/a.zig", "Pair(u32)", env_hash);
//!     if (store.lookup(key, &hasher)) |hit| { use(hit.entry.fact); if (!hit.fresh) requery(); }
//!     else { ...ask zigct...; try store.put(key, entry); }
//!
//! **Validity.** A fact is a pure function of what the compiler read to produce it. Each entry
//! carries the declarations zigct reported (`deps`) and the content hash of every file they live
//! in, taken when the answer was made. The entry is fresh while all those files still hash the
//! same. That is the coarse rule (a whole file, not a declaration), deliberately: it is always
//! correct, and the per-declaration data is kept in `deps` for refining it when measurements ask.
//! A stale entry is still returned (stale-while-revalidate): the caller shows it and re-asks.
//!
//! **Size.** The store counts the bytes of its entries and drops the least recently used ones when
//! it passes its cap, never the one just added.

const std = @import("std");
const client = @import("dap/client.zig");

pub const Kind = enum { type, value, failed, unknown };

pub const Field = struct {
    name: []const u8,
    type_name: []const u8,
    /// Null for enums, unions and packed structs.
    offset: ?u64 = null,
    has_default: bool = false,
    is_comptime: bool = false,
};

pub const Fact = struct {
    kind: Kind,
    /// The type's name as the compiler writes it (`array_list.Aligned(u8,null)`); for a value, the name of its type.
    name: []const u8 = "",
    /// struct, union, enum, opaque, array, pointer, ...
    type_kind: []const u8 = "",
    size: u64 = 0,
    alignment: u64 = 0,
    /// auto, extern, packed ("n/a" for enums).
    layout: []const u8 = "",
    fields: []const Field = &.{},
    pub_decls: []const []const u8 = &.{},
    /// Where the type was declared (absolute path, 1-based line); empty when unknown.
    file: []const u8 = "",
    line: u32 = 0,
    /// The value rendered by the compiler, or the compile error's message for `.failed`.
    text: []const u8 = "",
};

pub const Dep = struct {
    /// src_hash, namespace, namespace_name, source_file, embed_file.
    kind: []const u8,
    file: []const u8,
    name: []const u8 = "",
    line: u32 = 0,
    /// The compiler's hash of the declaration's source (hex), when it has one.
    hash: []const u8 = "",
};

pub const FileHash = struct { path: []const u8, hash: u64 };

pub const Entry = struct {
    arena: std.heap.ArenaAllocator,
    fact: Fact,
    deps: []const Dep,
    files: []const FileHash,
    /// How long the query run that produced it took (0 when unknown).
    elapsed_ms: u32 = 0,
    last_used: u64 = 0,
    /// Memory the entry holds, for the store's cap.
    bytes: usize = 0,

    pub fn deinit(self: *Entry) void {
        const gpa = self.arena.child_allocator;
        self.arena.deinit();
        gpa.destroy(self);
    }

    /// Build an entry from the two event bodies of one probe. `hasher` fingerprints the files the
    /// dependencies live in (now: the answer is as fresh as the files are).
    pub fn fromEvents(gpa: std.mem.Allocator, fact_body: std.json.Value, deps_body: ?std.json.Value, hasher: *FileHasher) !*Entry {
        const self = try gpa.create(Entry);
        self.* = .{ .arena = std.heap.ArenaAllocator.init(gpa), .fact = .{ .kind = .unknown }, .deps = &.{}, .files = &.{} };
        errdefer self.deinit();
        const a = self.arena.allocator();
        self.fact = try parseFact(a, fact_body);
        if (deps_body) |db| {
            const list = client.arrayOf(if (db == .object) db.object.get("deps") else null);
            var deps: std.ArrayList(Dep) = .empty;
            var seen: std.StringHashMapUnmanaged(void) = .empty;
            defer seen.deinit(gpa);
            var files: std.ArrayList(FileHash) = .empty;
            for (list) |d| {
                if (d != .object) continue;
                const o = d.object;
                const file = try a.dupe(u8, client.strOf(o.get("file")) orelse "");
                try deps.append(a, .{
                    .kind = try a.dupe(u8, client.strOf(o.get("kind")) orelse ""),
                    .file = file,
                    .name = try a.dupe(u8, client.strOf(o.get("name")) orelse ""),
                    .line = @intCast(@max(client.intOf(o.get("line")) orelse 0, 0)),
                    .hash = try a.dupe(u8, client.strOf(o.get("hash")) orelse ""),
                });
                if (file.len > 0 and !seen.contains(file)) {
                    try seen.put(gpa, file, {});
                    if (hasher.hash(file)) |h| try files.append(a, .{ .path = file, .hash = h });
                }
            }
            self.deps = try deps.toOwnedSlice(a);
            self.files = try files.toOwnedSlice(a);
        }
        self.bytes = self.arena.queryCapacity() + @sizeOf(Entry);
        return self;
    }

    /// Do the files this answer came from still look the same?
    pub fn isFresh(self: *const Entry, hasher: *FileHasher) bool {
        for (self.files) |f| {
            const now = hasher.hash(f.path) orelse return false;
            if (now != f.hash) return false;
        }
        return true;
    }
};

fn dupeStr(a: std.mem.Allocator, v: ?std.json.Value) ![]const u8 {
    return a.dupe(u8, client.strOf(v) orelse "");
}

fn unsigned(v: ?std.json.Value) u64 {
    return @intCast(@max(client.intOf(v) orelse 0, 0));
}

/// A `zigct/fact` body. Strings are copied into `a`.
pub fn parseFact(a: std.mem.Allocator, body: std.json.Value) !Fact {
    if (body != .object) return error.BadFact;
    const o = body.object;
    const kind_text = client.strOf(o.get("kind")) orelse return error.BadFact;
    var f: Fact = .{ .kind = .unknown };
    if (std.mem.eql(u8, kind_text, "type")) {
        f.kind = .type;
        f.name = try dupeStr(a, o.get("name"));
        f.type_kind = try dupeStr(a, o.get("typeKind"));
        f.size = unsigned(o.get("size"));
        f.alignment = unsigned(o.get("alignment"));
        f.layout = try dupeStr(a, o.get("layout"));
        f.file = try dupeStr(a, o.get("file"));
        f.line = @intCast(unsigned(o.get("line")));
        var fields: std.ArrayList(Field) = .empty;
        for (client.arrayOf(o.get("fields"))) |fv| {
            if (fv != .object) continue;
            const fo = fv.object;
            const off = client.intOf(fo.get("offset")) orelse -1;
            try fields.append(a, .{
                .name = try dupeStr(a, fo.get("name")),
                .type_name = try dupeStr(a, fo.get("type")),
                .offset = if (off >= 0) @intCast(off) else null,
                .has_default = client.boolOf(fo.get("hasDefault"), false),
                .is_comptime = client.boolOf(fo.get("isComptime"), false),
            });
        }
        f.fields = try fields.toOwnedSlice(a);
        var decls: std.ArrayList([]const u8) = .empty;
        for (client.arrayOf(o.get("pubDecls"))) |dv| try decls.append(a, try dupeStr(a, dv));
        f.pub_decls = try decls.toOwnedSlice(a);
    } else if (std.mem.eql(u8, kind_text, "value")) {
        f.kind = .value;
        f.name = try dupeStr(a, o.get("type"));
        f.text = try dupeStr(a, o.get("text"));
    } else if (std.mem.eql(u8, kind_text, "error")) {
        f.kind = .failed;
        f.text = try dupeStr(a, o.get("message"));
    } else {
        f.kind = .unknown;
    }
    return f;
}

/// Content hashes of files, remembered by (size, modification time) so asking again is a stat.
/// `overrides` takes precedence: the editor puts the hash of an unsaved buffer there, so facts
/// follow what is on screen rather than what is on disk.
pub const FileHasher = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    memo: std.StringHashMapUnmanaged(Memo) = .empty,
    overrides: std.StringHashMapUnmanaged(u64) = .empty,

    const Memo = struct { size: u64, mtime: i96, hash: u64 };

    pub fn init(gpa: std.mem.Allocator, io: std.Io) FileHasher {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(self: *FileHasher) void {
        var it = self.memo.keyIterator();
        while (it.next()) |k| self.gpa.free(k.*);
        self.memo.deinit(self.gpa);
        var ot = self.overrides.keyIterator();
        while (ot.next()) |k| self.gpa.free(k.*);
        self.overrides.deinit(self.gpa);
    }

    /// Use `hash` for `path` from now on (until `clearOverride`), whatever the disk says.
    pub fn setOverride(self: *FileHasher, path: []const u8, content_hash: u64) !void {
        const gop = try self.overrides.getOrPut(self.gpa, path);
        if (!gop.found_existing) gop.key_ptr.* = try self.gpa.dupe(u8, path);
        gop.value_ptr.* = content_hash;
    }

    pub fn clearOverride(self: *FileHasher, path: []const u8) void {
        if (self.overrides.fetchRemove(path)) |kv| self.gpa.free(kv.key);
    }

    /// The hash of the text of a buffer (what `setOverride` wants).
    pub fn hashText(text: []const u8) u64 {
        return std.hash.Wyhash.hash(0, text);
    }

    /// The content hash of `path`, null when it cannot be read.
    pub fn hash(self: *FileHasher, path: []const u8) ?u64 {
        if (self.overrides.get(path)) |h| return h;
        const st = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch return null;
        const mtime: i96 = st.mtime.nanoseconds;
        if (self.memo.get(path)) |m| {
            if (m.size == st.size and m.mtime == mtime) return m.hash;
        }
        const text = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.gpa, .limited(64 << 20)) catch return null;
        defer self.gpa.free(text);
        const h = hashText(text);
        const gop = self.memo.getOrPut(self.gpa, path) catch return h;
        if (!gop.found_existing) gop.key_ptr.* = self.gpa.dupe(u8, path) catch {
            _ = self.memo.remove(path);
            return h;
        };
        gop.value_ptr.* = .{ .size = st.size, .mtime = mtime, .hash = h };
        return h;
    }
};

/// The identity of one question: where it is asked, what is asked, and the environment (compiler
/// version, target, optimize mode, build options) as a hash.
pub fn makeKey(gpa: std.mem.Allocator, file: []const u8, expr: []const u8, env_hash: u64) ![]u8 {
    return std.fmt.allocPrint(gpa, "{x}\x00{s}\x00{s}", .{ env_hash, file, expr });
}

pub const Hit = struct { entry: *Entry, fresh: bool };

pub const Store = struct {
    gpa: std.mem.Allocator,
    map: std.StringHashMapUnmanaged(*Entry) = .empty,
    cap_bytes: usize,
    bytes: usize = 0,
    clock: u64 = 0,
    /// Entries dropped for space since the store was made (the Comptime panel shows it).
    evictions: u64 = 0,

    pub fn init(gpa: std.mem.Allocator, cap_bytes: usize) Store {
        return .{ .gpa = gpa, .cap_bytes = cap_bytes };
    }

    pub fn deinit(self: *Store) void {
        self.clear();
        self.map.deinit(self.gpa);
    }

    pub fn clear(self: *Store) void {
        var it = self.map.iterator();
        while (it.next()) |kv| {
            self.gpa.free(kv.key_ptr.*);
            kv.value_ptr.*.deinit();
        }
        self.map.clearRetainingCapacity();
        self.bytes = 0;
    }

    pub fn count(self: *const Store) usize {
        return self.map.count();
    }

    /// The entry for `key` and whether its files still look the same; null when there is none.
    pub fn lookup(self: *Store, key: []const u8, hasher: *FileHasher) ?Hit {
        const e = self.map.get(key) orelse return null;
        self.clock += 1;
        e.last_used = self.clock;
        return .{ .entry = e, .fresh = e.isFresh(hasher) };
    }

    /// Keep `entry` (the store owns it from here on; `key` is copied). Replaces an older one.
    pub fn put(self: *Store, key: []const u8, entry: *Entry) !void {
        errdefer entry.deinit();
        self.clock += 1;
        entry.last_used = self.clock;
        if (self.map.fetchRemove(key)) |old| {
            self.bytes -= old.value.bytes;
            self.gpa.free(old.key);
            old.value.deinit();
        }
        const k = try self.gpa.dupe(u8, key);
        errdefer self.gpa.free(k);
        try self.map.put(self.gpa, k, entry);
        self.bytes += entry.bytes;
        self.evict(entry);
    }

    /// Change the cap (the setting was edited); drops entries at once if it shrank.
    pub fn setCap(self: *Store, cap_bytes: usize) void {
        self.cap_bytes = cap_bytes;
        self.evict(null);
    }

    fn evict(self: *Store, keep: ?*Entry) void {
        while (self.bytes > self.cap_bytes) {
            var oldest_key: ?[]const u8 = null;
            var oldest: u64 = std.math.maxInt(u64);
            var it = self.map.iterator();
            while (it.next()) |kv| {
                if (kv.value_ptr.* == keep) continue;
                if (kv.value_ptr.*.last_used < oldest) {
                    oldest = kv.value_ptr.*.last_used;
                    oldest_key = kv.key_ptr.*;
                }
            }
            const k = oldest_key orelse return;
            const kv = self.map.fetchRemove(k).?;
            self.bytes -= kv.value.bytes;
            self.gpa.free(kv.key);
            kv.value.deinit();
            self.evictions += 1;
        }
    }
};

// ---- tests -----------------------------------------------------------------

const testing = std.testing;

const sample_fact =
    \\{"probe":1,"kind":"type","name":"query.Pair(u32)","typeKind":"struct","size":8,"alignment":4,"layout":"auto",
    \\ "isTuple":false,"fields":[{"name":"a","type":"u32","offset":0,"isComptime":false,"hasDefault":false},
    \\ {"name":"b","type":"u8","offset":4,"isComptime":false,"hasDefault":true}],
    \\ "pubDecls":["tag","get"],"file":"/p/query.zig","line":4}
;

fn sampleDeps(file: []const u8, buf: []u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "{{\"probe\":1,\"deps\":[{{\"kind\":\"src_hash\",\"file\":\"{s}\",\"name\":\"P\",\"line\":3,\"inst\":9,\"hash\":\"ab12\"}}," ++
        "{{\"kind\":\"src_hash\",\"file\":\"{s}\",\"name\":\"Pair\",\"line\":2,\"inst\":4,\"hash\":\"cd34\"}}]}}", .{ file, file });
}

fn makeEntry(path: []const u8, hasher: *FileHasher) !*Entry {
    var fact = try std.json.parseFromSlice(std.json.Value, testing.allocator, sample_fact, .{});
    defer fact.deinit();
    var buf: [512]u8 = undefined;
    var deps = try std.json.parseFromSlice(std.json.Value, testing.allocator, try sampleDeps(path, &buf), .{});
    defer deps.deinit();
    return Entry.fromEvents(testing.allocator, fact.value, deps.value, hasher);
}

test "a type fact and its dependencies parse into an entry" {
    var hasher = FileHasher.init(testing.allocator, testing.io);
    defer hasher.deinit();
    try hasher.setOverride("/p/query.zig", 7);
    const e = try makeEntry("/p/query.zig", &hasher);
    defer e.deinit();
    try testing.expectEqual(Kind.type, e.fact.kind);
    try testing.expectEqualStrings("query.Pair(u32)", e.fact.name);
    try testing.expectEqual(@as(u64, 8), e.fact.size);
    try testing.expectEqual(@as(usize, 2), e.fact.fields.len);
    try testing.expectEqual(@as(?u64, 4), e.fact.fields[1].offset);
    try testing.expect(e.fact.fields[1].has_default);
    try testing.expectEqualStrings("get", e.fact.pub_decls[1]);
    try testing.expectEqual(@as(usize, 2), e.deps.len);
    try testing.expectEqualStrings("Pair", e.deps[1].name);
    // Two declarations in one file: one file fingerprint.
    try testing.expectEqual(@as(usize, 1), e.files.len);
    try testing.expectEqual(@as(u64, 7), e.files[0].hash);
}

test "values, errors and unknown answers" {
    const cases = [_]struct { json: []const u8, kind: Kind, text: []const u8 }{
        .{ .json = "{\"kind\":\"value\",\"type\":\"comptime_int\",\"text\":\"42\"}", .kind = .value, .text = "42" },
        .{ .json = "{\"kind\":\"error\",\"message\":\"nope\"}", .kind = .failed, .text = "nope" },
        .{ .json = "{\"kind\":\"unknown\"}", .kind = .unknown, .text = "" },
    };
    for (cases) |c| {
        var p = try std.json.parseFromSlice(std.json.Value, testing.allocator, c.json, .{});
        defer p.deinit();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const f = try parseFact(arena.allocator(), p.value);
        try testing.expectEqual(c.kind, f.kind);
        try testing.expectEqualStrings(c.text, f.text);
    }
    var bad = try std.json.parseFromSlice(std.json.Value, testing.allocator, "[1]", .{});
    defer bad.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.BadFact, parseFact(arena.allocator(), bad.value));
}

test "an entry is fresh until a file it read changes; stale entries are still returned" {
    var hasher = FileHasher.init(testing.allocator, testing.io);
    defer hasher.deinit();
    try hasher.setOverride("/p/query.zig", FileHasher.hashText("v1"));
    var store = Store.init(testing.allocator, 1 << 20);
    defer store.deinit();
    const key = try makeKey(testing.allocator, "/p/query.zig", "P", 1);
    defer testing.allocator.free(key);
    try testing.expect(store.lookup(key, &hasher) == null);
    try store.put(key, try makeEntry("/p/query.zig", &hasher));
    const hit = store.lookup(key, &hasher).?;
    try testing.expect(hit.fresh);
    // The buffer is edited: the answer is still there, marked stale.
    try hasher.setOverride("/p/query.zig", FileHasher.hashText("v2"));
    const stale = store.lookup(key, &hasher).?;
    try testing.expect(!stale.fresh);
    try testing.expectEqualStrings("query.Pair(u32)", stale.entry.fact.name);
    // Undoing the edit makes it fresh again (the fingerprint is the content, not a counter).
    try hasher.setOverride("/p/query.zig", FileHasher.hashText("v1"));
    try testing.expect(store.lookup(key, &hasher).?.fresh);
    // A file that cannot be read any more is stale too.
    hasher.clearOverride("/p/query.zig");
    try testing.expect(!store.lookup(key, &hasher).?.fresh);
}

test "the file hasher reads real files and notices changes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "const a = 1;\n" });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPathFile(io, "a.zig", &buf);
    const path = buf[0..n];
    var hasher = FileHasher.init(testing.allocator, io);
    defer hasher.deinit();
    const h1 = hasher.hash(path).?;
    try testing.expectEqual(FileHasher.hashText("const a = 1;\n"), h1);
    try testing.expectEqual(h1, hasher.hash(path).?); // from the memo
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "const a = 22;\n" });
    try testing.expectEqual(FileHasher.hashText("const a = 22;\n"), hasher.hash(path).?);
    try testing.expect(hasher.hash("/nonexistent/zz.zig") == null);
}

test "the store drops the least recently used entries past its cap, never the new one" {
    var hasher = FileHasher.init(testing.allocator, testing.io);
    defer hasher.deinit();
    try hasher.setOverride("/p/query.zig", 1);
    const one = try makeEntry("/p/query.zig", &hasher);
    const each = one.bytes;
    one.deinit();
    var store = Store.init(testing.allocator, each * 2 + each / 2);
    defer store.deinit();
    const names = [_][]const u8{ "a", "b", "c" };
    for (names) |nm| {
        const key = try makeKey(testing.allocator, "/p/query.zig", nm, 1);
        defer testing.allocator.free(key);
        try store.put(key, try makeEntry("/p/query.zig", &hasher));
        if (std.mem.eql(u8, nm, "b")) {
            // Touch `a` so that `b` is the older one.
            const ka = try makeKey(testing.allocator, "/p/query.zig", "a", 1);
            defer testing.allocator.free(ka);
            _ = store.lookup(ka, &hasher).?;
        }
    }
    try testing.expectEqual(@as(usize, 2), store.count());
    try testing.expectEqual(@as(u64, 1), store.evictions);
    const kb = try makeKey(testing.allocator, "/p/query.zig", "b", 1);
    defer testing.allocator.free(kb);
    try testing.expect(store.lookup(kb, &hasher) == null);
    // Shrinking the cap drops more; an entry bigger than the cap is kept alone.
    store.setCap(1);
    try testing.expectEqual(@as(usize, 0), store.count());
    const kc = try makeKey(testing.allocator, "/p/query.zig", "z", 1);
    defer testing.allocator.free(kc);
    try store.put(kc, try makeEntry("/p/query.zig", &hasher));
    try testing.expectEqual(@as(usize, 1), store.count());
}

test "putting a key again replaces the entry and keeps the byte count right" {
    var hasher = FileHasher.init(testing.allocator, testing.io);
    defer hasher.deinit();
    try hasher.setOverride("/p/query.zig", 1);
    var store = Store.init(testing.allocator, 1 << 20);
    defer store.deinit();
    const key = try makeKey(testing.allocator, "/p/query.zig", "P", 9);
    defer testing.allocator.free(key);
    try store.put(key, try makeEntry("/p/query.zig", &hasher));
    const first = store.bytes;
    try store.put(key, try makeEntry("/p/query.zig", &hasher));
    try testing.expectEqual(first, store.bytes);
    try testing.expectEqual(@as(usize, 1), store.count());
}
