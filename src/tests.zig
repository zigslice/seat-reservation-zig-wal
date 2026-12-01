const std = @import("std");
const x = @import("common.zig");
const st = @import("store.zig");
const hist = @import("histogram.zig");
const load = @import("load.zig");
const t = std.testing;
const c = x.c;
fn tempPath(buf: *[80]u8) ![:0]u8 {
    const name = try std.fmt.bufPrintZ(buf, "/tmp/seat-zig-test-XXXXXX", .{});
    const fd = c.mkstemp(name.ptr);
    if (fd < 0) return error.TempFile;
    _ = c.close(fd);
    return name;
}
test "WAL round trip, idempotence, anonymous conflicts, partial tail recovery and exclusive lock" {
    var buf: [80]u8 = undefined;
    const path = try tempPath(&buf);
    defer _ = c.unlink(path.ptr);
    var store = try st.Store.init(10, path);
    const user = st.ownerFor("user1");
    try t.expectEqual(@as(u64, 2), user.value);
    try t.expectEqual(@as(u16, 200), store.lock(1, user.value, user.name));
    try t.expectEqual(@as(u16, 200), store.lock(1, user.value, user.name));
    try t.expectEqual(@as(u16, 409), store.lock(1, 3, ""));
    const named = st.ownerFor("student");
    try t.expectEqual(@as(u16, 200), store.lock(2, named.value, named.name));
    try t.expectEqual(@as(u16, 200), store.lock(2, named.value, named.name));
    try t.expectEqual(@as(u16, 409), store.lock(2, named.value, "other"));
    try t.expectEqual(@as(u16, 200), store.lock(3, st.anonymous_owner, ""));
    try t.expectEqual(@as(u16, 409), store.lock(3, st.anonymous_owner, ""));
    try t.expectError(error.JournalLocked, st.Store.init(10, path));
    const before = try store.audit();
    defer x.g.free(before);
    store.deinit();
    const fd = c.open(path.ptr, c.O_WRONLY | c.O_APPEND, @as(c_uint, 0));
    try t.expect(fd >= 0);
    try x.writeAll(fd, "partial");
    _ = c.close(fd);
    store = try st.Store.init(10, path);

    const after = try store.audit();
    defer x.g.free(after);
    try t.expectEqualStrings(before, after);
    try t.expectEqual(@as(u16, 200), store.lock(2, named.value, named.name));
    try t.expectEqual(@as(i64, 16 + 3 * 16 + 7), c.lseek(store.fd, 0, c.SEEK_END));
    store.deinit();
    try t.expectError(error.JournalHeader, st.Store.init(11, path));
}
test "complete corrupt record rejected rather than truncated" {
    var buf: [80]u8 = undefined;
    const path = try tempPath(&buf);
    defer _ = c.unlink(path.ptr);
    const store = try st.Store.init(2, path);
    store.deinit();
    const fd = c.open(path.ptr, c.O_WRONLY | c.O_APPEND, @as(c_uint, 0));
    try t.expect(fd >= 0);
    const invalid = [_]u8{0} ** 16;
    try x.writeAll(fd, &invalid);
    _ = c.close(fd);
    try t.expectError(error.CorruptJournal, st.Store.init(2, path));
}
test "seat numbers and canonical owners retain exact identity" {
    for ([_][]const u8{ "1", "00001", "+001", "-001", "100000000", "1e03" }) |s| try t.expectEqual(@as(u32, 0), st.seatNumber(s));
    try t.expectEqual(@as(u32, 1), st.seatNumber("0001"));
    try t.expectEqual(@as(u32, 12345), st.seatNumber("12345"));
    try t.expectEqual(st.named_owner, st.ownerFor("user01").value);
    try t.expectEqual(st.named_owner, st.ownerFor("user+1").value);
    try t.expectEqual(st.anonymous_owner, st.ownerFor(null).value);
    try t.expectEqual(st.named_owner, st.ownerFor("").value);
}
test "histogram merge counts and quantiles bound independent ordered samples" {
    var a: hist.Histogram = .{};
    var b: hist.Histogram = .{};
    for (1..10001) |n| {
        if (n <= 5000) a.record(n * 1000) else b.record(n * 1000);
    }
    a.merge(&b);
    try t.expectEqual(@as(u64, 10000), a.count);
    for ([_]f64{ 0.5, 0.95, 0.99 }) |p| {
        const exact: u64 = @intFromFloat(p * 10000 * 1000);
        try t.expect(a.quantile(p) >= exact);
        try t.expect(@as(f64, @floatFromInt(a.quantile(p))) <= @as(f64, @floatFromInt(exact)) * 1.016);
    }
    var sum: u64 = 0;
    for (a.bins) |n| {
        sum += n;
    }
    try t.expectEqual(a.count, sum);
}
test "HTTP framing handles fragmented and pipelined responses and rejects ambiguity" {
    const raw = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n[]";
    for (0..raw.len) |n| try t.expect((try x.response(raw[0..n])) == null);
    const message = (try x.response(raw ++ raw)).?;
    defer message.deinit();
    try t.expectEqual(raw.len, message.used);
    try t.expectEqualStrings("[]", message.body);
    const chunked = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1\r\n[\r\n1\r\n]\r\n0\r\n\r\n";
    for (0..chunked.len) |n| try t.expect((try x.response(chunked[0..n])) == null);
    const m = (try x.response(chunked)).?;
    defer m.deinit();
    try t.expectEqualStrings("[]", m.body);
    try t.expectError(error.BadHeader, x.head("GET / HTTP/1.1\r\nContent-Length: 2\r\nContent-Length: 2\r\n\r\n", 8192));
    try t.expectError(error.BadHeader, x.head("GET / HTTP/1.1\r\nContent-Length: 2\r\nTransfer-Encoding: chunked\r\n\r\n", 8192));
}
test "full-list random selection only returns IDs supplied in the full response" {
    var rng = std.Random.DefaultPrng.init(77);
    const body = "[{\"id\":9,\"number\":\"0009\",\"status\":1},{\"id\":123,\"number\":\"0123\",\"status\":1}]";
    var seen = std.AutoHashMap(u32, void).init(t.allocator);
    defer seen.deinit();
    for (0..200) |_| {
        const id = try load.pickFull(body, rng.random());
        try t.expect(id == 9 or id == 123);
        try seen.put(id, {});
    }
    try t.expectEqual(@as(u32, 2), seen.count());
}

test "SIMD full-list scan handles unaligned fields and every vector boundary" {
    const key = "\"id\":";
    for (0..80) |padding| {
        var body: x.Bytes = .empty;
        defer body.deinit(x.g);
        for (0..padding) |_| try body.append(x.g, ' ');
        try body.appendSlice(x.g, key ++ "7," ++ key ++ "99");
        try t.expectEqual(@as(usize, 2), load.countIDs(body.items));
        var rng = std.Random.DefaultPrng.init(@intCast(padding));
        for (0..20) |_| {
            const id = try load.pickFull(body.items, rng.random());
            try t.expect(id == 7 or id == 99);
        }
    }
    try t.expectEqual(@as(usize, 0), load.countIDs("[]"));
}
