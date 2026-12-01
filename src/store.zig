const std = @import("std");
const x = @import("common.zig");
const g = x.g;
const c = x.c;
pub const named_owner = std.math.maxInt(u64);
pub const anonymous_owner = named_owner - 1;
pub const Store = struct {
    mu: x.Mutex = .{},
    flush_mu: x.Mutex = .{},
    owners: []u64,
    free: []u32,
    pos: []u32,
    free_count: usize,
    names: std.AutoHashMapUnmanaged(u32, []u8) = .empty,
    fd: c_int = -1,
    pending: x.Bytes = .empty,
    spare: x.Bytes = .empty,
    failed: bool = false,
    pub fn init(n: usize, path: []const u8) !*Store {
        if (n < 1 or n > 99999999) return error.BadSeats;
        const self = try g.create(Store);
        self.* = .{ .owners = try g.alloc(u64, n + 1), .free = try g.alloc(u32, n), .pos = try g.alloc(u32, n + 1), .free_count = n };
        self.mu.init();
        self.flush_mu.init();
        errdefer self.deinit();
        @memset(self.owners, 0);
        for (1..n + 1) |id| {
            self.free[id - 1] = @intCast(id);
            self.pos[id] = @intCast(id - 1);
        }
        if (path.len == 0) return self;
        const z = try g.dupeZ(u8, path);
        defer g.free(z);
        self.fd = c.open(z.ptr, c.O_RDWR | c.O_CREAT, @as(c_uint, 0o600));
        if (self.fd < 0) return error.OpenJournal;
        if (c.flock(self.fd, c.LOCK_EX | c.LOCK_NB) != 0) return error.JournalLocked;
        var header: [16]u8 = @splat(0);
        @memcpy(header[0..8], "SEATWAL1");
        std.mem.writeInt(u64, header[8..16], @intCast(n), .little);
        const size = c.lseek(self.fd, 0, c.SEEK_END);
        if (size < 0 or c.lseek(self.fd, 0, c.SEEK_SET) < 0) return error.JournalIO;
        if (size == 0) {
            try x.writeAll(self.fd, &header);
            if (c.fsync(self.fd) != 0) return error.JournalIO;
        } else {
            var got: [16]u8 = undefined;
            if (try x.readExact(self.fd, &got) != 16 or !std.mem.eql(u8, &got, &header)) return error.JournalHeader;
            var offset: i64 = 16;
            while (offset < size) {
                var rec: [16]u8 = undefined;
                if (try x.readExact(self.fd, &rec) != 16) {
                    if (c.ftruncate(self.fd, offset) != 0) return error.JournalIO;
                    break;
                }
                const id = std.mem.readInt(u32, rec[0..4], .little);
                const owner = std.mem.readInt(u64, rec[4..12], .little);
                const len = std.mem.readInt(u32, rec[12..16], .little);
                if (id == 0 or id > n or owner == 0 or len > 256 or self.owners[id] != 0) return error.CorruptJournal;
                var name: [256]u8 = undefined;
                if (try x.readExact(self.fd, name[0..len]) != len) {
                    if (c.ftruncate(self.fd, offset) != 0) return error.JournalIO;
                    break;
                }
                try self.take(id, owner, name[0..len]);
                offset += 16 + @as(i64, len);
            }
        }
        if (c.lseek(self.fd, 0, c.SEEK_END) < 0) return error.JournalIO;
        try self.pending.ensureTotalCapacity(g, 1024 * 1024);
        return self;
    }
    fn take(self: *Store, id: u32, owner: u64, name: []const u8) !void {
        if (owner == named_owner) {
            const copy = try g.dupe(u8, name);
            errdefer g.free(copy);
            try self.names.put(g, id, copy);
        }
        const p = self.pos[id];
        const last = self.free[self.free_count - 1];
        self.free[p] = last;
        self.pos[last] = p;
        self.free_count -= 1;
        self.owners[id] = owner;
    }
    // Caller holds mu. ACK means in-memory journal append, not durable fsync.
    pub fn lock(self: *Store, id: u32, owner: u64, name: []const u8) u16 {
        if (id == 0 or id >= self.owners.len) return 404;
        if (self.failed) return 503;
        const old = self.owners[id];
        if (old != 0) {
            if (old == owner and owner != anonymous_owner and (owner != named_owner or std.mem.eql(u8, self.names.get(id) orelse "", name))) return 200;
            return 409;
        }
        if (name.len > 256 or owner == 0) return 400;
        // Reserve every allocation before appending/publishing so OOM cannot leave a ghost WAL record.
        if (owner == named_owner) {
            const copy = g.dupe(u8, name) catch {
                self.failed = true;
                return 503;
            };
            self.names.put(g, id, copy) catch {
                g.free(copy);
                self.failed = true;
                return 503;
            };
        }
        if (self.fd >= 0) {
            var rec: [16]u8 = undefined;
            std.mem.writeInt(u32, rec[0..4], id, .little);
            std.mem.writeInt(u64, rec[4..12], owner, .little);
            std.mem.writeInt(u32, rec[12..16], @intCast(name.len), .little);
            self.pending.ensureUnusedCapacity(g, 16 + name.len) catch {
                self.failed = true;
                return 503;
            };
            self.pending.appendSliceAssumeCapacity(&rec);
            self.pending.appendSliceAssumeCapacity(name);
        }
        const p = self.pos[id];
        const last = self.free[self.free_count - 1];
        self.free[p] = last;
        self.pos[last] = p;
        self.free_count -= 1;
        self.owners[id] = owner;
        return 200;
    }
    pub fn flush(self: *Store) !void {
        self.flush_mu.lock();
        defer self.flush_mu.unlock();
        self.mu.lock();
        if (self.failed) {
            self.mu.unlock();
            return error.JournalIO;
        }
        if (self.fd < 0) {
            self.mu.unlock();
            return;
        }
        std.mem.swap(x.Bytes, &self.pending, &self.spare);
        self.mu.unlock();
        x.writeAll(self.fd, self.spare.items) catch {
            self.mu.lock();
            self.failed = true;
            self.mu.unlock();
            return error.JournalIO;
        };
        self.spare.clearRetainingCapacity();
        if (c.fsync(self.fd) != 0) {
            self.mu.lock();
            self.failed = true;
            self.mu.unlock();
            return error.JournalIO;
        }
    }
    pub fn bitmap(self: *Store) ![]u8 {
        const bits = try g.alloc(u8, (self.owners.len - 1 + 7) / 8);
        @memset(bits, 0);
        self.mu.lock();
        defer self.mu.unlock();
        for (self.owners[1..], 0..) |owner, i| if (owner != 0) {
            bits[i / 8] |= @as(u8, 1) << @as(u3, @intCast(i % 8));
        };
        return bits;
    }
    pub fn audit(self: *Store) ![]u8 {
        try self.flush();
        const bits = try self.bitmap();
        defer g.free(bits);
        const hash = x.hexHash(bits);
        var occupied: usize = 0;
        for (bits) |b| {
            occupied += @popCount(b);
        }
        var out: x.Bytes = .empty;
        try x.appendFmt(&out, "{{\"total\":{d},\"occupied\":{d},\"free\":{d},\"bitmap_sha256\":\"{s}\",\"journal_error\":\"<nil>\"}}", .{ self.owners.len - 1, occupied, self.owners.len - 1 - occupied, hash });
        return out.toOwnedSlice(g);
    }
    pub fn deinit(self: *Store) void {
        if (self.fd >= 0) {
            self.flush() catch {};
            _ = c.close(self.fd);
        }
        var it = self.names.valueIterator();
        while (it.next()) |name| g.free(name.*);
        self.names.deinit(g);
        self.pending.deinit(g);
        self.spare.deinit(g);
        g.free(self.owners);
        g.free(self.free);
        g.free(self.pos);
        self.mu.deinit();
        self.flush_mu.deinit();
        g.destroy(self);
    }
};
pub const Owner = struct { value: u64, name: []const u8 };
pub fn ownerFor(user: ?[]const u8) Owner {
    const name = user orelse return .{ .value = anonymous_owner, .name = "" };
    if (std.mem.startsWith(u8, name, "user")) {
        const raw = name[4..];
        if (raw.len > 0 and (raw.len == 1 or raw[0] != '0')) {
            const n = std.fmt.parseInt(u62, raw, 10) catch return .{ .value = named_owner, .name = name };
            for (raw) |ch| if (ch < '0' or ch > '9') return .{ .value = named_owner, .name = name };
            return .{ .value = @as(u64, n) + 1, .name = "" };
        }
    }
    return .{ .value = named_owner, .name = name };
}
pub fn seatNumber(number: []const u8) u32 {
    if (number.len < 4 or number.len > 8 or (number.len > 4 and number[0] == '0')) return 0;
    for (number) |ch| if (ch < '0' or ch > '9') return 0;
    return std.fmt.parseInt(u32, number, 10) catch 0;
}
