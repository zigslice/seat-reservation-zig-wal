const std = @import("std");
const x = @import("common.zig");
const st = @import("store.zig");
const g = x.g;
const c = x.c;
var stopping = std.atomic.Value(bool).init(false);
fn signalStop(_: c_int) callconv(.c) void {
    stopping.store(true, .monotonic);
}
const Snapshot = struct {
    all: []u8,
    free: []u8,
    refs: std.atomic.Value(usize) = .init(1),
    fn release(self: *Snapshot) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            g.free(self.all);
            g.free(self.free);
            g.destroy(self);
        }
    }
};
const Shared = struct {
    store: *st.Store,
    cache_mu: x.Mutex = .{},
    snapshot: ?*Snapshot = null,
    fn acquire(self: *Shared) ?*Snapshot {
        self.cache_mu.lock();
        defer self.cache_mu.unlock();
        const snap = self.snapshot orelse return null;
        _ = snap.refs.fetchAdd(1, .monotonic);
        return snap;
    }
    fn refresh(self: *Shared) !void {
        const snap = try buildSnapshot(self.store);
        self.cache_mu.lock();
        const old = self.snapshot;
        self.snapshot = snap;
        self.cache_mu.unlock();
        if (old) |s| s.release();
    }
};
fn buildSnapshot(store: *st.Store) !*Snapshot {
    store.mu.lock();
    const owners = g.dupe(u64, store.owners) catch {
        store.mu.unlock();
        return error.OutOfMemory;
    };
    store.mu.unlock();
    defer g.free(owners);
    var all: x.Bytes = .empty;
    errdefer all.deinit(g);
    var free: x.Bytes = .empty;
    errdefer free.deinit(g);
    try all.ensureTotalCapacity(g, owners.len * 45);
    try free.ensureTotalCapacity(g, owners.len * 45);
    try all.append(g, '[');
    try free.append(g, '[');
    for (owners[1..], 1..) |owner, id| {
        var buf: [128]u8 = undefined;
        const entry = try std.fmt.bufPrint(&buf, "{{\"id\":{d},\"number\":\"{d:0>4}\",\"status\":{d}}}", .{ id, id, @as(u8, if (owner == 0) 1 else 0) });
        if (id > 1) try all.append(g, ',');
        try all.appendSlice(g, entry);
        if (owner == 0) {
            if (free.items.len > 1) try free.append(g, ',');
            try free.appendSlice(g, entry);
        }
    }
    try all.append(g, ']');
    try free.append(g, ']');
    const snap = try g.create(Snapshot);
    snap.* = .{ .all = try all.toOwnedSlice(g), .free = try free.toOwnedSlice(g) };
    return snap;
}
fn background(shared: *Shared) void {
    var next = x.now() + 100_000_000;
    while (!stopping.load(.monotonic)) {
        const t = x.now();
        if (t < next) {
            x.sleep(@min(next - t, 10_000_000));
            continue;
        }
        shared.store.flush() catch {};
        if (shared.store.owners.len - 1 <= 300000) shared.refresh() catch {
            stopping.store(true, .monotonic);
        };
        next = x.now() + 100_000_000;
    }
}
const Conn = struct {
    fd: c_int,
    rx: x.Bytes = .empty,
    small: x.Bytes = .empty,
    batch: x.Bytes = .empty,
    batch_sent: usize = 0,
    header: [256]u8 = undefined,
    header_len: usize = 0,
    body: []const u8 = "",
    sent: usize = 0,
    snap: ?*Snapshot = null,
    owned: ?[]u8 = null,
    active: bool = false,
    close_after: bool = false,
    last: u64 = 0,
    fn clear(self: *Conn) void {
        if (self.snap) |s| s.release();
        self.snap = null;
        if (self.owned) |b| g.free(b);
        self.owned = null;
        self.body = "";
        self.active = false;
    }
    fn deinit(self: *Conn) void {
        self.clear();
        self.rx.deinit(g);
        self.small.deinit(g);
        self.batch.deinit(g);
        _ = c.close(self.fd);
    }
    fn flushBatch(self: *Conn) !bool {
        while (self.batch_sent < self.batch.items.len) {
            const n = c.write(self.fd, self.batch.items[self.batch_sent..].ptr, self.batch.items.len - self.batch_sent);
            if (n < 0) {
                if (x.retryable()) return false;
                return error.WriteFailed;
            }
            if (n == 0) return error.WriteFailed;
            self.batch_sent += @intCast(n);
            self.last = x.now();
        }
        self.batch.clearRetainingCapacity();
        self.batch_sent = 0;
        return true;
    }
    fn respond(self: *Conn, code: u16, body: []const u8, content_type: []const u8) !void {
        const text: []const u8 = switch (code) {
            200 => "OK",
            400 => "Bad Request",
            404 => "Not Found",
            409 => "Conflict",
            413 => "Payload Too Large",
            503 => "Service Unavailable",
            else => "Error",
        };
        const h = try std.fmt.bufPrint(&self.header, "HTTP/1.1 {d} {s}\r\nContent-Length: {d}\r\nContent-Type: {s}\r\nConnection: {s}\r\n\r\n", .{ code, text, body.len, content_type, if (self.close_after) @as([]const u8, "close") else "keep-alive" });
        self.header_len = h.len;
        self.body = body;
        self.sent = 0;
        self.active = true;
    }
    fn send(self: *Conn) !bool {
        const total = self.header_len + self.body.len;
        while (self.sent < total) {
            var vec: [2]c.struct_iovec = undefined;
            var count: c_int = 0;
            if (self.sent < self.header_len) {
                vec[0] = .{ .iov_base = @ptrCast(self.header[self.sent..].ptr), .iov_len = self.header_len - self.sent };
                count = 1;
            }
            const offset = if (self.sent > self.header_len) self.sent - self.header_len else 0;
            if (offset < self.body.len) {
                vec[@intCast(count)] = .{ .iov_base = @ptrCast(@constCast(self.body[offset..].ptr)), .iov_len = self.body.len - offset };
                count += 1;
            }
            const n = c.writev(self.fd, &vec, count);
            if (n < 0) {
                if (x.retryable()) return false;
                return error.WriteFailed;
            }
            if (n == 0) return error.WriteFailed;
            self.sent += @intCast(n);
            self.last = x.now();
        }
        self.clear();
        return true;
    }
};
fn query(path: []const u8, name: []const u8) ?[]const u8 {
    const q = std.mem.indexOfScalar(u8, path, '?') orelse return null;
    var pairs = std.mem.splitScalar(u8, path[q + 1 ..], '&');
    while (pairs.next()) |p| {
        const eq = std.mem.indexOfScalar(u8, p, '=') orelse continue;
        if (std.mem.eql(u8, p[0..eq], name)) return p[eq + 1 ..];
    }
    return null;
}
fn route(shared: *Shared, conn: *Conn, method: []const u8, path: []const u8, body: []const u8, rng: std.Random) !void {
    const end = std.mem.indexOfScalar(u8, path, '?') orelse path.len;
    const base = path[0..end];
    conn.small.clearRetainingCapacity();
    const store = shared.store;
    if (std.mem.eql(u8, method, "GET")) {
        if (std.mem.eql(u8, base, "/status")) return conn.respond(200, @embedFile("assets/status.html"), "text/html; charset=utf-8");
        if (std.mem.eql(u8, base, "/status.css")) return conn.respond(200, @embedFile("assets/status.css"), "text/css");
        if (std.mem.eql(u8, base, "/status.js")) return conn.respond(200, @embedFile("assets/status.js"), "text/javascript");
        if (std.mem.eql(u8, base, "/api/v1/metrics")) {
            store.mu.lock();
            const free = store.free_count;
            const failed = store.failed;
            store.mu.unlock();
            try x.appendFmt(&conn.small, "{{\"total\":{d},\"free\":{d},\"occupied\":{d},\"journal\":{s},\"sync_ms\":100,\"journal_error\":{s}}}", .{ store.owners.len - 1, free, store.owners.len - 1 - free, if (store.fd >= 0) @as([]const u8, "true") else "false", if (failed) @as([]const u8, "true") else "false" });
            return conn.respond(200, conn.small.items, "application/json");
        }
        if (std.mem.eql(u8, base, "/api/v1/audit")) {
            conn.owned = store.audit() catch return conn.respond(503, "{}", "application/json");
            return conn.respond(200, conn.owned.?, "application/json");
        }
        if (std.mem.eql(u8, base, "/api/v1/map")) {
            const start = std.fmt.parseInt(usize, query(path, "start") orelse "1", 10) catch 0;
            const count = std.fmt.parseInt(usize, query(path, "count") orelse "1048576", 10) catch 0;
            if (start == 0 or start >= store.owners.len or count == 0 or count > 1048576) return conn.respond(400, "invalid window", "text/plain");
            const n = @min(count, store.owners.len - start);
            try conn.small.resize(g, (n + 7) / 8);
            @memset(conn.small.items, 0);
            store.mu.lock();
            for (0..n) |i| if (store.owners[start + i] != 0) {
                conn.small.items[i / 8] |= @as(u8, 1) << @as(u3, @intCast(i % 8));
            };
            store.mu.unlock();
            return conn.respond(200, conn.small.items, "application/octet-stream");
        }
        if (std.mem.eql(u8, base, "/api/v1/list")) {
            if (query(path, "sample")) |raw| {
                const n = std.fmt.parseInt(usize, raw, 10) catch 0;
                if (n < 1 or n > 65536) return conn.respond(400, "[]", "application/json");
                try conn.small.ensureTotalCapacity(g, n * 10 + 2);
                try conn.small.append(g, '[');
                store.mu.lock();
                if (store.free_count > 0) for (0..n) |i| {
                    if (i > 0) conn.small.appendAssumeCapacity(',');
                    var b: [16]u8 = undefined;
                    const digits = std.fmt.bufPrint(&b, "{d}", .{store.free[rng.uintLessThan(usize, store.free_count)]}) catch unreachable;
                    conn.small.appendSliceAssumeCapacity(digits);
                };
                store.mu.unlock();
                try conn.small.append(g, ']');
                return conn.respond(200, conn.small.items, "application/json");
            }
            conn.snap = shared.acquire() orelse try buildSnapshot(store);
            const only_free = std.mem.eql(u8, query(path, "free") orelse "0", "1");
            return conn.respond(200, if (only_free) conn.snap.?.free else conn.snap.?.all, "application/json");
        }
    } else if (std.mem.eql(u8, method, "POST") and std.mem.eql(u8, base, "/api/v1/lock")) {
        const parsed = std.json.parseFromSlice(std.json.Value, g, body, .{ .allocate = .alloc_if_needed, .parse_numbers = false }) catch return conn.respond(404, "{\"result\":\"not_found\",\"code\":404}", "application/json");
        defer parsed.deinit();
        const value = parsed.value;
        if (value != .object) return conn.respond(404, "{\"result\":\"not_found\",\"code\":404}", "application/json");
        const number_value = value.object.get("number");
        const number = if (number_value != null and number_value.? == .string) number_value.?.string else "";
        var name: ?[]const u8 = null;
        var encoded: ?[]u8 = null;
        defer if (encoded) |v| g.free(v);
        if (value.object.get("user")) |u| {
            if (u == .string) {
                name = u.string;
            } else if (u != .null) {
                encoded = try std.json.Stringify.valueAlloc(g, u, .{});
                name = encoded;
            }
        }
        if (name != null and name.?.len > 256) return conn.respond(400, "{\"result\":\"invalid_user\",\"code\":400}", "application/json");
        const owner = st.ownerFor(name);
        store.mu.lock();
        const code = store.lock(st.seatNumber(number), owner.value, owner.name);
        store.mu.unlock();
        const result: []const u8 = switch (code) {
            200 => "success",
            409 => "conflict",
            404 => "not_found",
            else => "unavailable",
        };
        const quoted = try std.json.Stringify.valueAlloc(g, number, .{});
        defer g.free(quoted);
        try x.appendFmt(&conn.small, "{{\"number\":{s},\"result\":\"{s}\",\"code\":{d}}}", .{ quoted, result, @as(u16, if (code == 200) 0 else code) });
        return conn.respond(code, conn.small.items, "application/json");
    }
    return conn.respond(404, "{}", "application/json");
}
fn drive(shared: *Shared, conn: *Conn, rng: std.Random) !void {
    if (conn.batch_sent > 0 and !try conn.flushBatch()) return;
    var budget: usize = 0;
    while (budget < 256) : (budget += 1) {
        if (conn.active) {
            if (conn.snap == null and conn.header_len + conn.body.len <= 65536) {
                if (conn.batch.items.len + conn.header_len + conn.body.len > 65536 and !try conn.flushBatch()) return;
                try conn.batch.appendSlice(g, conn.header[0..conn.header_len]);
                try conn.batch.appendSlice(g, conn.body);
                conn.clear();
            } else {
                if (!try conn.flushBatch()) return;
                if (!try conn.send()) return;
            }
            if (conn.close_after) return error.EOF;
        }
        const h = (try x.head(conn.rx.items, 8192)) orelse {
            _ = try conn.flushBatch();
            return;
        };
        if (h.chunked or h.length > 2048) return error.BadRequest;
        if (conn.rx.items.len - h.size < h.length) {
            _ = try conn.flushBatch();
            return;
        }
        var first = std.mem.splitScalar(u8, h.first, ' ');
        const method = first.next() orelse return error.BadRequest;
        const path = first.next() orelse return error.BadRequest;
        const version = first.next() orelse return error.BadRequest;
        if (!std.mem.eql(u8, version, "HTTP/1.1")) return error.BadRequest;
        try route(shared, conn, method, path, conn.rx.items[h.size..][0..h.length], rng);
        x.consume(&conn.rx, h.size + h.length);
    }
    _ = try conn.flushBatch();
}

fn worker(shared: *Shared, control: c_int, index: usize) void {
    const seed = x.now() + index;
    var accepted_total: usize = 0;
    defer std.debug.print("worker {d}: accepted={d}\n", .{ index, accepted_total });
    var rng = std.Random.DefaultPrng.init(seed);
    var conns: std.ArrayList(Conn) = .empty;
    defer {
        for (conns.items) |*conn| conn.deinit();
        conns.deinit(g);
    }
    var polls: std.ArrayList(c.struct_pollfd) = .empty;
    defer polls.deinit(g);
    while (!stopping.load(.monotonic)) {
        polls.clearRetainingCapacity();
        polls.append(g, .{ .fd = control, .events = c.POLLIN, .revents = 0 }) catch @panic("OOM");
        for (conns.items) |conn| polls.append(g, .{ .fd = conn.fd, .events = if (conn.active or conn.batch.items.len > 0) c.POLLOUT else c.POLLIN, .revents = 0 }) catch @panic("OOM");
        const rc = c.poll(polls.items.ptr, @intCast(polls.items.len), 100);
        if (rc < 0) {
            if (x.errno() == c.EINTR) continue;
            stopping.store(true, .monotonic);
            break;
        }
        var i = conns.items.len;
        while (i > 0) {
            i -= 1;
            const conn = &conns.items[i];
            const revents = polls.items[i + 1].revents;
            if (revents == 0 and x.now() - conn.last < 120_000_000_000) continue;
            var bad = (revents & (c.POLLERR | c.POLLNVAL)) != 0 or x.now() - conn.last >= 120_000_000_000;
            if (!bad and (revents & c.POLLIN) != 0) {
                _ = x.recvMore(conn.fd, &conn.rx, 65536) catch blk: {
                    bad = true;
                    break :blk false;
                };
                conn.last = x.now();
            }
            if (!bad) drive(shared, conn, rng.random()) catch |err| {
                std.debug.print("connection {d}: {s}\n", .{ conn.fd, @errorName(err) });
                bad = true;
            };
            if ((revents & c.POLLHUP) != 0) bad = true;
            if (bad) {
                conn.deinit();
                _ = conns.swapRemove(i);
            }
        }
        if ((polls.items[0].revents & c.POLLIN) != 0) {
            var incoming: [64]c_int = undefined;
            const bytes = c.read(control, &incoming, @sizeOf(@TypeOf(incoming)));
            if (bytes > 0) {
                if (@mod(bytes, @sizeOf(c_int)) != 0) @panic("descriptor framing");
                for (incoming[0 .. @as(usize, @intCast(bytes)) / @sizeOf(c_int)]) |fd| {
                    accepted_total += 1;
                    conns.append(g, .{ .fd = fd, .last = x.now() }) catch {
                        _ = c.close(fd);
                    };
                }
            }
        }
    }
}
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const port = try x.num(args, "--port", 19302);
    const n = try x.num(args, "--seats", 2700);
    const workers = try x.num(args, "--workers", 4);
    if (port == 0 or port > 65535 or workers < 1 or workers > 64) return error.BadArguments;
    _ = c.signal(c.SIGPIPE, x.ignoreSignal);
    _ = c.signal(c.SIGTERM, signalStop);
    _ = c.signal(c.SIGINT, signalStop);
    const store = try st.Store.init(@intCast(n), x.option(args, "--wal", "seats.wal"));
    defer store.deinit();
    const fd = try x.listen(@intCast(port));
    defer _ = c.close(fd);
    var shared = Shared{ .store = store };
    shared.cache_mu.init();
    defer shared.cache_mu.deinit();
    if (n <= 300000) try shared.refresh();
    defer if (shared.snapshot) |snap| snap.release();
    const bg = try std.Thread.spawn(.{}, background, .{&shared});
    var threads: [64]std.Thread = undefined;
    var spawned: usize = 0;
    var pipes: [64][2]c_int = undefined;
    var pipes_created: usize = 0;
    defer {
        stopping.store(true, .monotonic);
        for (threads[0..spawned]) |t| t.join();
        bg.join();
        for (pipes[0..pipes_created]) |pair| {
            _ = c.close(pair[0]);
            _ = c.close(pair[1]);
        }
    }
    for (0..@intCast(workers)) |i| {
        if (c.pipe(&pipes[i]) != 0) return error.Pipe;
        pipes_created += 1;
        try x.nonblock(pipes[i][0]);
        threads[i] = try std.Thread.spawn(.{}, worker, .{ &shared, pipes[i][0], i });
        spawned += 1;
    }
    std.debug.print("Zig HTTP ready port={d} seats={d} workers={d}\n", .{ port, n, workers });
    var next_worker: usize = 0;
    while (!stopping.load(.monotonic)) {
        var pollfd = c.struct_pollfd{ .fd = fd, .events = c.POLLIN, .revents = 0 };
        const rc = c.poll(&pollfd, 1, 100);
        if (rc < 0) {
            if (x.errno() == c.EINTR) continue;
            return error.Poll;
        }
        if ((pollfd.revents & c.POLLIN) == 0) continue;
        var budget: usize = 0;
        while (budget < 64) : (budget += 1) {
            const accepted = c.accept(fd, null, null);
            if (accepted < 0) break;
            x.tune(accepted);
            x.nonblock(accepted) catch {
                _ = c.close(accepted);
                continue;
            };
            const bytes = std.mem.asBytes(&accepted);
            x.writeAll(pipes[next_worker][1], bytes) catch {
                _ = c.close(accepted);
                return error.Pipe;
            };
            next_worker = (next_worker + 1) % @as(usize, @intCast(workers));
        }
    }
    try store.flush();
}
