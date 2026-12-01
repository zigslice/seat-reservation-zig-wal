const std = @import("std");
const x = @import("common.zig");
const hist = @import("histogram.zig");
const g = x.g;
const c = x.c;
const Atomic = std.atomic.Value;
const Audit = struct { total: usize, occupied: usize, free: usize, bitmap_sha256: []const u8, journal_error: []const u8 };
const Phase = enum { page, list, waiting, lock, done };
const Slot = struct { user: u64 = 0, admitted: u64 = 0, attempt: u64 = 0, started: u64 = 0, listed: u64 = 0, ids: [64]u32 = undefined, count: usize = 0, chosen: u32 = 0 };
const Lane = struct {
    fd: c_int,
    slots: [64]Slot = undefined,
    count: usize = 0,
    depth: usize,
    phase: Phase = .page,
    tx: x.Bytes = .empty,
    sent: usize = 0,
    rx: x.Bytes = .empty,
    received: usize = 0,
    strict_body: x.Bytes = .empty,
    strict_count: usize = 0,
    due: u64 = 0,
    last: u64 = 0,
    fn deinit(self: *Lane) void {
        _ = c.close(self.fd);
        self.tx.deinit(g);
        self.rx.deinit(g);
        self.strict_body.deinit(g);
    }
};
const Config = struct { port: u16, users: u64, active: usize, connections: usize, workers: usize, sample_size: usize, strict: bool, delay: u64, timeout: u64, latency: bool };
const Shared = struct {
    cfg: Config,
    start: u64,
    next: Atomic(u64) = .init(0),
    exhausted: Atomic(bool) = .init(false),
    aborted: Atomic(bool) = .init(false),
    bits: []Atomic(u64),
    success: Atomic(u64) = .init(0),
    duplicates: Atomic(u64) = .init(0),
    min_wait: Atomic(u64) = .init(std.math.maxInt(u64)),
};
const Stats = struct {
    status: u64 = 0,
    list: u64 = 0,
    lock: u64 = 0,
    success: u64 = 0,
    conflicts: u64 = 0,
    errors: u64 = 0,
    bytes: u64 = 0,
    h: [9]hist.Histogram = @splat(.{}),
    fn response(self: *Stats, kind: usize, started: u64, ended: u64, enabled: bool) void {
        if (!enabled) return;
        self.h[kind].record(ended - started);
        self.h[5].record(ended - started);
    }
    fn merge(self: *Stats, other: *const Stats) void {
        self.status += other.status;
        self.list += other.list;
        self.lock += other.lock;
        self.success += other.success;
        self.conflicts += other.conflicts;
        self.errors += other.errors;
        self.bytes += other.bytes;
        for (&self.h, &other.h) |*a, *b| a.merge(b);
    }
};
fn fill(lane: *Lane, shared: *Shared) void {
    while (lane.count < lane.depth and !shared.exhausted.load(.monotonic)) {
        const user = shared.next.fetchAdd(1, .monotonic) + 1;
        if (user > shared.cfg.users) break;
        lane.slots[lane.count] = .{ .user = user, .admitted = x.now() };
        lane.count += 1;
    }
}
fn begin(lane: *Lane, phase: Phase, shared: *Shared, rng: std.Random) !void {
    lane.tx.clearRetainingCapacity();
    lane.sent = 0;
    lane.received = 0;
    lane.phase = phase;
    if (lane.count == 0 or shared.exhausted.load(.monotonic)) {
        lane.phase = .done;
        return;
    }
    const cfg = shared.cfg;
    for (lane.slots[0..lane.count]) |*slot| {
        slot.started = x.now();
        switch (phase) {
            .page => {
                slot.attempt = slot.started;
                try lane.tx.appendSlice(g, "GET /status HTTP/1.1\r\nHost: localhost\r\n\r\n");
            },
            .list => {
                if (cfg.strict) try lane.tx.appendSlice(g, "GET /api/v1/list?free=1 HTTP/1.1\r\nHost: localhost\r\n\r\n") else try x.appendFmt(&lane.tx, "GET /api/v1/list?sample={d} HTTP/1.1\r\nHost: localhost\r\n\r\n", .{cfg.sample_size});
            },
            .lock => {
                // Selection occurs here, after the complete list response and >=100ms.
                const observed = x.now() - slot.listed;
                _ = shared.min_wait.fetchMin(observed, .monotonic);
                if (observed < cfg.delay) return error.EarlyOrder;
                slot.chosen = if (cfg.strict) try pickRank(lane.strict_body.items, rng.uintLessThan(usize, lane.strict_count)) else slot.ids[rng.uintLessThan(usize, slot.count)];
                var buf: [128]u8 = undefined;
                const body = try std.fmt.bufPrint(&buf, "{{\"number\":\"{d:0>4}\",\"user\":\"user{d}\"}}", .{ slot.chosen, slot.user });
                try x.appendFmt(&lane.tx, "POST /api/v1/lock HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body });
            },
            else => unreachable,
        }
    }
}
// Fixed-key SIMD scan: general findPos builds a search table for every match.
// Each mask bit denotes exactly one literal `"id":` field, not a preassigned seat.
fn idMask(body: []const u8, pos: usize) u16 {
    const V = @Vector(16, u8);
    const a: V = body[pos..][0..16].*;
    const b: V = body[pos + 1 ..][0..16].*;
    const d: V = body[pos + 2 ..][0..16].*;
    const e: V = body[pos + 3 ..][0..16].*;
    const f: V = body[pos + 4 ..][0..16].*;
    return @as(u16, @bitCast(a == @as(V, @splat('"')))) & @as(u16, @bitCast(b == @as(V, @splat('i')))) & @as(u16, @bitCast(d == @as(V, @splat('d')))) & @as(u16, @bitCast(e == @as(V, @splat('"')))) & @as(u16, @bitCast(f == @as(V, @splat(':'))));
}
fn idAt(body: []const u8, pos: usize) bool {
    return body[pos] == '"' and body[pos + 1] == 'i' and body[pos + 2] == 'd' and body[pos + 3] == '"' and body[pos + 4] == ':';
}
pub fn countIDs(body: []const u8) usize {
    var pos: usize = 0;
    var n: usize = 0;
    while (pos + 20 <= body.len) : (pos += 16) {
        n += @popCount(idMask(body, pos));
    }
    while (pos + 5 <= body.len) : (pos += 1) {
        if (idAt(body, pos)) n += 1;
    }
    return n;
}
fn pickRank(body: []const u8, rank: usize) !u32 {
    var pos: usize = 0;
    var left = rank;
    var found: ?usize = null;
    while (pos + 20 <= body.len) : (pos += 16) {
        var mask = idMask(body, pos);
        const n = @popCount(mask);
        if (left >= n) {
            left -= n;
            continue;
        }
        while (left > 0) : (left -= 1) {
            mask &= mask - 1;
        }
        found = pos + @ctz(mask);
        break;
    }
    if (found == null) while (pos + 5 <= body.len) : (pos += 1) {
        if (idAt(body, pos)) {
            if (left == 0) {
                found = pos;
                break;
            }
            left -= 1;
        }
    };
    var offset = (found orelse return error.BadList) + 5;
    const start = offset;
    while (offset < body.len and body[offset] >= '0' and body[offset] <= '9') : (offset += 1) {}
    return std.fmt.parseInt(u32, body[start..offset], 10) catch error.BadList;
}
pub fn pickFull(body: []const u8, rng: std.Random) !u32 {
    const n = countIDs(body);
    if (n == 0) return error.EmptyList;
    return pickRank(body, rng.uintLessThan(usize, n));
}

fn sample(slot: *Slot, body: []const u8) !void {
    const b = std.mem.trim(u8, body, " \t\r\n");
    if (b.len < 2 or b[0] != '[' or b[b.len - 1] != ']') return error.BadList;
    slot.count = 0;
    const inner = std.mem.trim(u8, b[1 .. b.len - 1], " \t\r\n");
    if (inner.len == 0) return;
    var parts = std.mem.splitScalar(u8, inner, ',');
    while (parts.next()) |part| {
        if (slot.count >= 64) return error.BadList;
        slot.ids[slot.count] = try std.fmt.parseInt(u32, std.mem.trim(u8, part, " \t\r\n"), 10);
        slot.count += 1;
    }
}
fn mark(shared: *Shared, id: u32) !void {
    if (id == 0 or id > shared.bits.len * 64) return error.BadSeat;
    const i = id - 1;
    const mask = @as(u64, 1) << @as(u6, @intCast(i % 64));
    if ((shared.bits[i / 64].fetchOr(mask, .monotonic) & mask) != 0) _ = shared.duplicates.fetchAdd(1, .monotonic);
    _ = shared.success.fetchAdd(1, .monotonic);
}
fn received(lane: *Lane, m: x.Message, shared: *Shared, stats: *Stats) !void {
    const ended = x.now();
    const slot = &lane.slots[lane.received];
    const cfg = shared.cfg;
    stats.bytes += m.body.len;
    switch (lane.phase) {
        .page => {
            stats.status += 1;
            stats.response(0, slot.started, ended, cfg.latency);
            if (m.code != 200) return error.HTTP;
        },
        .list => {
            stats.list += 1;
            stats.response(1, slot.started, ended, cfg.latency);
            if (m.code != 200) return error.HTTP;
            slot.listed = ended;
            if (cfg.strict) {
                lane.strict_body.clearRetainingCapacity();
                try lane.strict_body.appendSlice(g, m.body);
                lane.strict_count = countIDs(m.body);
                if (lane.strict_count == 0) shared.exhausted.store(true, .monotonic);
            } else {
                try sample(slot, m.body);
                if (slot.count == 0) shared.exhausted.store(true, .monotonic);
            }
        },
        .lock => {
            stats.lock += 1;
            stats.response(2, slot.started, ended, cfg.latency);
            if (cfg.latency) stats.h[6].record(ended - slot.attempt);
            if (m.code == 200) {
                const parsed = try std.json.parseFromSlice(struct { result: []const u8 }, g, m.body, .{ .ignore_unknown_fields = true });
                defer parsed.deinit();
                if (!std.mem.eql(u8, parsed.value.result, "success")) return error.BadAck;
                try mark(shared, slot.chosen);
                stats.success += 1;
                if (cfg.latency) {
                    stats.h[3].record(ended - slot.started);
                    stats.h[7].record(ended - slot.admitted);
                    stats.h[8].record(ended - shared.start);
                }
                slot.user = 0;
            } else if (m.code == 409) {
                stats.conflicts += 1;
                if (cfg.latency) stats.h[4].record(ended - slot.started);
            } else return error.HTTP;
        },
        else => unreachable,
    }
    lane.received += 1;
}
fn advance(lane: *Lane, shared: *Shared, stats: *Stats, rng: std.Random) !void {
    if (lane.phase == .done) return;
    if (lane.phase == .waiting) {
        if (shared.exhausted.load(.monotonic)) {
            lane.phase = .done;
            return;
        }
        if (x.now() >= lane.due) try begin(lane, .lock, shared, rng);
        return;
    }
    while (lane.sent < lane.tx.items.len) {
        const n = c.write(lane.fd, lane.tx.items[lane.sent..].ptr, lane.tx.items.len - lane.sent);
        if (n < 0) {
            if (x.retryable()) return;
            return error.WriteFailed;
        }
        if (n == 0) return error.WriteFailed;
        lane.sent += @intCast(n);
        lane.last = x.now();
    }
    while (lane.received < lane.count) {
        const m = (try x.response(lane.rx.items)) orelse return;
        try received(lane, m, shared, stats);
        m.deinit();
        x.consume(&lane.rx, m.used);
    }
    // Drain all outstanding responses before acting on global exhaustion.
    if (shared.exhausted.load(.monotonic)) {
        lane.phase = .done;
        return;
    }
    switch (lane.phase) {
        .page => try begin(lane, .list, shared, rng),
        .list => {
            lane.due = lane.slots[lane.count - 1].listed + shared.cfg.delay;
            lane.phase = .waiting;
        },
        .lock => {
            var n: usize = 0;
            for (lane.slots[0..lane.count]) |slot| if (slot.user != 0) {
                lane.slots[n] = slot;
                n += 1;
            };
            lane.count = n;
            fill(lane, shared);
            try begin(lane, .page, shared, rng);
        },
        else => unreachable,
    }
}
fn runWorker(shared: *Shared, stats: *Stats, index: usize) void {
    work(shared, stats, index) catch |err| {
        std.debug.print("load worker {d}: {s}\n", .{ index, @errorName(err) });
        stats.errors += 1;
        shared.aborted.store(true, .monotonic);
    };
}
fn work(shared: *Shared, stats: *Stats, index: usize) !void {
    const cfg = shared.cfg;
    var lanes: std.ArrayList(Lane) = .empty;
    defer {
        for (lanes.items) |*lane| lane.deinit();
        lanes.deinit(g);
    }
    var rng = std.Random.DefaultPrng.init(x.now() + index);
    var i = index;
    while (i < cfg.connections) : (i += cfg.workers) {
        const fd = try x.connect(cfg.port);
        errdefer _ = c.close(fd);
        try x.nonblock(fd);
        var lane = Lane{ .fd = fd, .depth = (cfg.active + cfg.connections - 1 - i) / cfg.connections, .last = x.now() };
        fill(&lane, shared);
        try begin(&lane, .page, shared, rng.random());
        try lanes.append(g, lane);
    }
    var polls = try g.alloc(c.struct_pollfd, lanes.items.len);
    defer g.free(polls);
    while (!shared.aborted.load(.monotonic)) {
        const t = x.now();
        if (t - shared.start >= cfg.timeout) {
            shared.aborted.store(true, .monotonic);
            return error.Timeout;
        }
        var active: usize = 0;
        var nearest: u64 = t + 100_000_000;
        for (lanes.items, 0..) |*lane, j| {
            if (lane.phase != .done) try advance(lane, shared, stats, rng.random());
            polls[j] = .{ .fd = -1, .events = 0, .revents = 0 };
            if (lane.phase == .done) continue;
            active += 1;
            if (lane.phase == .waiting) {
                nearest = @min(nearest, lane.due);
                continue;
            }
            if (t > lane.last and t - lane.last > 30_000_000_000) return error.ConnectionTimeout;
            polls[j] = .{ .fd = lane.fd, .events = if (lane.sent < lane.tx.items.len) c.POLLOUT else c.POLLIN, .revents = 0 };
        }
        if (active == 0) return;
        const current = x.now();
        const timeout: c_int = @intCast(if (nearest <= current) 0 else @min(100, (nearest - current + 999999) / 1_000_000));
        const n = c.poll(polls.ptr, @intCast(polls.len), timeout);
        if (n < 0) {
            if (x.errno() == c.EINTR) continue;
            return error.Poll;
        }
        for (lanes.items, 0..) |*lane, j| {
            const events = polls[j].revents;
            if ((events & (c.POLLERR | c.POLLNVAL)) != 0) return error.Poll;
            if ((events & c.POLLIN) != 0) {
                _ = try x.recvMore(lane.fd, &lane.rx, 8 * 1024 * 1024 * 1024);
                lane.last = x.now();
            }
            if (events != 0) try advance(lane, shared, stats, rng.random());
            if ((events & c.POLLHUP) != 0 and lane.phase != .done) return error.EOF;
        }
    }
}
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const port = try x.num(args, "--port", 19302);
    const users = try x.num(args, "--users", 3000);
    const active = try x.num(args, "--concurrency", 128);
    const connections = @min(active, try x.num(args, "--connections", 256));
    const workers = try x.num(args, "--workers", 4);
    const delay = try x.num(args, "--delay-ms", 100);
    const sample_size = try x.num(args, "--sample-size", 4);
    const seconds = try x.num(args, "--timeout-seconds", 600);
    const mode = x.option(args, "--mode", "strict");
    const strict = std.mem.eql(u8, mode, "strict");
    const measure = std.mem.eql(u8, x.option(args, "--latency", "true"), "true");
    if (port == 0 or port > 65535 or users < 2 or active == 0 or connections == 0 or workers == 0 or workers > 64 or delay < 100 or delay > 60000 or sample_size < 1 or sample_size > 64 or seconds < 1 or seconds > 86400 or (!strict and !std.mem.eql(u8, mode, "sample")) or (strict and active > connections) or active > connections * 64) return error.BadArguments;
    _ = c.signal(c.SIGPIPE, x.ignoreSignal);
    const before = try x.get(@intCast(port), "/api/v1/audit");
    defer g.free(before);
    const initial = try std.json.parseFromSlice(Audit, g, before, .{});
    defer initial.deinit();
    if (initial.value.occupied != 0) return error.RequiresFreshSeats;
    const bits = try g.alloc(Atomic(u64), (initial.value.total + 63) / 64);
    defer g.free(bits);
    for (bits) |*b| b.* = .init(0);
    var shared = Shared{ .cfg = .{ .port = @intCast(port), .users = users, .active = @intCast(active), .connections = @intCast(connections), .workers = @intCast(workers), .sample_size = @intCast(sample_size), .strict = strict, .delay = delay * 1_000_000, .timeout = seconds * 1_000_000_000, .latency = measure }, .bits = bits, .start = x.now() };
    const stats = try g.alloc(Stats, @intCast(workers));
    defer g.free(stats);
    for (stats) |*s| s.* = .{};
    var threads: [64]std.Thread = undefined;
    var spawned: usize = 0;
    for (0..@intCast(workers)) |i| {
        threads[i] = std.Thread.spawn(.{}, runWorker, .{ &shared, &stats[i], i }) catch |err| {
            shared.aborted.store(true, .monotonic);
            for (threads[0..spawned]) |t| t.join();
            return err;
        };
        spawned += 1;
    }
    for (threads[0..spawned]) |t| t.join();
    const elapsed = x.now() - shared.start;
    var total: Stats = .{};
    for (stats) |*s| total.merge(s);
    const after = try x.get(@intCast(port), "/api/v1/audit");
    defer g.free(after);
    const final = try std.json.parseFromSlice(Audit, g, after, .{});
    defer final.deinit();
    const raw = try g.alloc(u8, (initial.value.total + 7) / 8);
    defer g.free(raw);
    @memset(raw, 0);
    for (bits, 0..) |*b, i| {
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes, b.load(.monotonic), .little);
        if (i * 8 < raw.len) @memcpy(raw[i * 8 ..][0..@min(8, raw.len - i * 8)], bytes[0..@min(8, raw.len - i * 8)]);
    }
    const hash = x.hexHash(raw);
    const expected = [_]u64{ total.status, total.list, total.lock, total.success, total.conflicts, total.status + total.list + total.lock, total.lock, total.success, total.success };
    var counts_valid = true;
    if (measure) for (total.h, expected) |h, n| {
        if (h.count != n) counts_valid = false;
    };
    const success = shared.success.load(.monotonic);
    const raw_minwait = shared.min_wait.load(.monotonic);
    const minwait = if (raw_minwait == std.math.maxInt(u64)) @as(u64, 0) else raw_minwait;
    const aborted = shared.aborted.load(.monotonic);
    const duplicates = shared.duplicates.load(.monotonic);
    const valid = !aborted and total.errors == 0 and duplicates == 0 and counts_valid and success == @min(users, initial.value.total) and success == final.value.occupied and std.mem.eql(u8, &hash, final.value.bitmap_sha256) and std.mem.eql(u8, final.value.journal_error, "<nil>") and minwait >= delay * 1_000_000;
    const duration = @as(f64, @floatFromInt(elapsed)) / 1e9;
    var out: x.Bytes = .empty;
    defer out.deinit(g);
    try x.appendFmt(&out, "{{\"mode\":\"{s}\",\"engine\":\"zig-poll\",\"users\":{d},\"seats\":{d},\"concurrency\":{d},\"connections\":{d},\"workers\":{d},\"sample_size\":{d},\"delay_ms\":{d},\"minimum_observed_wait_ms\":{d:.6},\"simulation_seconds\":{d:.9},\"http_qps\":{d:.3},\"success_per_second\":{d:.3},", .{ mode, users, initial.value.total, active, connections, workers, sample_size, delay, hist.ms(minwait), duration, @as(f64, @floatFromInt(total.status + total.list + total.lock)) / duration, @as(f64, @floatFromInt(success)) / duration });
    try x.appendFmt(&out, "\"success\":{d},\"done\":{d},\"conflicts\":{d},\"errors\":{d},\"duplicates\":{d},\"status_requests\":{d},\"list_requests\":{d},\"lock_requests\":{d},\"response_bytes\":{d},\"client_bitmap_sha256\":\"{s}\",\"valid\":{s},\"aborted\":{s},\"latency_enabled\":{s},\"latency_counts_valid\":{s},\"server_audit\":{s}", .{ success, if (valid) users else success, total.conflicts, total.errors, duplicates, total.status, total.list, total.lock, total.bytes, hash, if (valid) "true" else "false", if (aborted) "true" else "false", if (measure) "true" else "false", if (counts_valid) "true" else "false", after });
    if (measure) {
        try out.appendSlice(g, ",\"latencies\":{");
        for (hist.names, 0..) |name, i| {
            if (i > 0) try out.append(g, ',');
            try x.appendFmt(&out, "\"{s}\":", .{name});
            try total.h[i].json(&out);
        }
        try out.append(g, '}');
    }
    try out.appendSlice(g, "}\n");
    const output = x.option(args, "--output", "");
    if (output.len > 0) try x.fileWrite(output, out.items);
    std.debug.print("Zig {s}: users={d} success={d} seconds={d:.3} HTTP QPS={d:.0} valid={} wait_min_ms={d:.6}\n", .{ mode, users, success, duration, @as(f64, @floatFromInt(total.status + total.list + total.lock)) / duration, valid, hist.ms(minwait) });
    if (!valid) return error.InvalidBenchmark;
}
