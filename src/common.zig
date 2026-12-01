const std = @import("std");
pub const g = std.heap.smp_allocator;
pub const c = @cImport({
    @cInclude("sys/types.h");
    @cInclude("sys/socket.h");
    @cInclude("sys/uio.h");
    @cInclude("sys/file.h");
    @cInclude("netinet/in.h");
    @cInclude("netinet/tcp.h");
    @cInclude("arpa/inet.h");
    @cInclude("unistd.h");
    @cInclude("fcntl.h");
    @cInclude("poll.h");
    @cInclude("pthread.h");
    @cInclude("time.h");
    @cInclude("errno.h");
    @cInclude("signal.h");
    @cInclude("stdlib.h");
});
pub const Bytes = std.ArrayList(u8);
pub const Mutex = struct {
    raw: c.pthread_mutex_t = undefined,
    pub fn init(self: *Mutex) void {
        if (c.pthread_mutex_init(&self.raw, null) != 0) @panic("mutex init");
    }
    pub fn deinit(self: *Mutex) void {
        _ = c.pthread_mutex_destroy(&self.raw);
    }
    pub fn lock(self: *Mutex) void {
        _ = c.pthread_mutex_lock(&self.raw);
    }
    pub fn unlock(self: *Mutex) void {
        _ = c.pthread_mutex_unlock(&self.raw);
    }
};
pub fn errno() c_int {
    return if (@import("builtin").os.tag == .macos) c.__error().* else c.__errno_location().*;
}
pub fn retryable() bool {
    return errno() == c.EAGAIN or errno() == c.EWOULDBLOCK or errno() == c.EINTR;
}
pub fn now() u64 {
    var t: c.struct_timespec = undefined;
    if (c.clock_gettime(c.CLOCK_MONOTONIC, &t) != 0) @panic("clock_gettime");
    return @as(u64, @intCast(t.tv_sec)) * 1_000_000_000 + @as(u64, @intCast(t.tv_nsec));
}
pub fn sleep(ns: u64) void {
    var ts = c.struct_timespec{ .tv_sec = @intCast(ns / 1_000_000_000), .tv_nsec = @intCast(ns % 1_000_000_000) };
    while (c.nanosleep(&ts, &ts) != 0 and errno() == c.EINTR) {}
}
pub fn appendFmt(b: *Bytes, comptime fmt: []const u8, args: anytype) !void {
    var buf: [4096]u8 = undefined;
    try b.appendSlice(g, try std.fmt.bufPrint(&buf, fmt, args));
}
pub fn writeAll(fd: c_int, b: []const u8) !void {
    var offset: usize = 0;
    while (offset < b.len) {
        const n = c.write(fd, b[offset..].ptr, b.len - offset);
        if (n < 0) {
            if (errno() == c.EINTR) continue;
            return error.WriteFailed;
        }
        if (n == 0) return error.WriteFailed;
        offset += @intCast(n);
    }
}
pub fn readExact(fd: c_int, b: []u8) !usize {
    var offset: usize = 0;
    while (offset < b.len) {
        const n = c.read(fd, b[offset..].ptr, b.len - offset);
        if (n < 0) {
            if (errno() == c.EINTR) continue;
            return error.ReadFailed;
        }
        if (n == 0) return offset;
        offset += @intCast(n);
    }
    return offset;
}
pub fn fileWrite(path: []const u8, bytes: []const u8) !void {
    const z = try g.dupeZ(u8, path);
    defer g.free(z);
    const fd = c.open(z.ptr, c.O_WRONLY | c.O_CREAT | c.O_TRUNC, @as(c_uint, 0o600));
    if (fd < 0) return error.OpenFailed;
    defer _ = c.close(fd);
    try writeAll(fd, bytes);
}
pub fn nonblock(fd: c_int) !void {
    if (c.fcntl(fd, c.F_SETFL, c.fcntl(fd, c.F_GETFL, @as(c_int, 0)) | c.O_NONBLOCK) < 0) return error.Fcntl;
}
pub fn tune(fd: c_int) void {
    var one: c_int = 1;
    _ = c.setsockopt(fd, c.IPPROTO_TCP, c.TCP_NODELAY, &one, @sizeOf(c_int));
    if (@import("builtin").os.tag == .macos) _ = c.setsockopt(fd, c.SOL_SOCKET, c.SO_NOSIGPIPE, &one, @sizeOf(c_int));
}
pub fn addr(port: u16) c.struct_sockaddr_in {
    var a = std.mem.zeroes(c.struct_sockaddr_in);
    a.sin_family = c.AF_INET;
    a.sin_port = std.mem.nativeToBig(u16, port);
    a.sin_addr.s_addr = std.mem.nativeToBig(u32, 0x7f000001);
    return a;
}
pub fn connect(port: u16) !c_int {
    const fd = c.socket(c.AF_INET, c.SOCK_STREAM, 0);
    if (fd < 0) return error.Socket;
    errdefer _ = c.close(fd);
    var a = addr(port);
    if (c.connect(fd, @ptrCast(&a), @sizeOf(@TypeOf(a))) != 0) return error.Connect;
    tune(fd);
    return fd;
}
pub fn listen(port: u16) !c_int {
    const fd = c.socket(c.AF_INET, c.SOCK_STREAM, 0);
    if (fd < 0) return error.Socket;
    errdefer _ = c.close(fd);
    var one: c_int = 1;
    _ = c.setsockopt(fd, c.SOL_SOCKET, c.SO_REUSEADDR, &one, @sizeOf(c_int));
    var a = addr(port);
    if (c.bind(fd, @ptrCast(&a), @sizeOf(@TypeOf(a))) != 0 or c.listen(fd, 1024) != 0) return error.Bind;
    try nonblock(fd);
    return fd;
}
pub fn option(args: []const [:0]const u8, name: []const u8, default: []const u8) []const u8 {
    for (args, 0..) |a, i| if (std.mem.eql(u8, a, name) and i + 1 < args.len) return args[i + 1];
    return default;
}
pub fn num(args: []const [:0]const u8, name: []const u8, default: u64) !u64 {
    const raw = option(args, name, "");
    return if (raw.len == 0) default else try std.fmt.parseInt(u64, raw, 10);
}
pub fn consume(b: *Bytes, n: usize) void {
    std.mem.copyForwards(u8, b.items[0 .. b.items.len - n], b.items[n..]);
    b.items.len -= n;
}
pub fn recvMore(fd: c_int, b: *Bytes, limit: usize) !bool {
    if (b.items.len >= limit) return error.TooLarge;
    try b.ensureUnusedCapacity(g, @min(65536, limit - b.items.len));
    const space = b.unusedCapacitySlice();
    const n = c.read(fd, space.ptr, @min(space.len, limit - b.items.len));
    if (n < 0) {
        if (retryable()) return false;
        return error.ReadFailed;
    }
    if (n == 0) return error.EOF;
    b.items.len += @intCast(n);
    return true;
}
pub const Head = struct { size: usize, length: usize, chunked: bool, first: []const u8 };
pub fn head(bytes: []const u8, max_header: usize) !?Head {
    const i = std.mem.indexOf(u8, bytes, "\r\n\r\n") orelse {
        if (bytes.len > max_header) return error.BadHeader;
        return null;
    };
    if (i + 4 > max_header) return error.BadHeader;
    var lines = std.mem.splitSequence(u8, bytes[0..i], "\r\n");
    const first = lines.next() orelse return error.BadHeader;
    var length: ?usize = null;
    var chunked = false;
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.BadHeader;
        const key = line[0..colon];
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(key, "content-length")) {
            if (length != null) return error.BadHeader;
            length = std.fmt.parseInt(usize, value, 10) catch return error.BadHeader;
        } else if (std.ascii.eqlIgnoreCase(key, "transfer-encoding")) {
            if (!std.ascii.eqlIgnoreCase(value, "chunked")) return error.BadHeader;
            chunked = true;
        }
    }
    if (chunked and length != null) return error.BadHeader;
    return .{ .size = i + 4, .length = length orelse 0, .chunked = chunked, .first = first };
}
pub const Message = struct {
    used: usize,
    code: u16,
    body: []const u8,
    allocated: bool = false,
    pub fn deinit(self: Message) void {
        if (self.allocated) g.free(self.body);
    }
};
pub fn response(bytes: []const u8) !?Message {
    const h = (try head(bytes, 8192)) orelse return null;
    if (h.first.len < 12 or !std.mem.startsWith(u8, h.first, "HTTP/1.1 ")) return error.BadHeader;
    const code = try std.fmt.parseInt(u16, h.first[9..12], 10);
    if (!h.chunked) {
        if (h.length > 8 * 1024 * 1024 * 1024) return error.TooLarge;
        if (bytes.len - h.size < h.length) return null;
        return .{ .used = h.size + h.length, .code = code, .body = bytes[h.size..][0..h.length] };
    }
    // Validate the complete chunk framing first, then copy exactly once.
    var pos = h.size;
    var total: usize = 0;
    while (true) {
        const end = std.mem.indexOfPos(u8, bytes, pos, "\r\n") orelse return null;
        const raw = bytes[pos..end];
        const semi = std.mem.indexOfScalar(u8, raw, ';') orelse raw.len;
        const n = std.fmt.parseInt(usize, raw[0..semi], 16) catch return error.BadChunk;
        if (n > 8 * 1024 * 1024 * 1024 - total) return error.TooLarge;
        pos = end + 2;
        if (n == 0) {
            if (bytes.len - pos < 2) return null;
            if (!std.mem.eql(u8, bytes[pos..][0..2], "\r\n")) return error.BadChunk;
            pos += 2;
            break;
        }
        if (bytes.len - pos < n + 2) return null;
        if (!std.mem.eql(u8, bytes[pos + n ..][0..2], "\r\n")) return error.BadChunk;
        total += n;
        pos += n + 2;
    }
    const body = try g.alloc(u8, total);
    var source = h.size;
    var dest: usize = 0;
    while (dest < total) {
        const end = std.mem.indexOfPos(u8, bytes, source, "\r\n").?;
        const raw = bytes[source..end];
        const semi = std.mem.indexOfScalar(u8, raw, ';') orelse raw.len;
        const n = try std.fmt.parseInt(usize, raw[0..semi], 16);
        @memcpy(body[dest..][0..n], bytes[end + 2 ..][0..n]);
        dest += n;
        source = end + 2 + n + 2;
    }
    return .{ .used = pos, .code = code, .body = body, .allocated = true };
}
pub fn get(port: u16, path: []const u8) ![]u8 {
    const fd = try connect(port);
    defer _ = c.close(fd);
    var tx: Bytes = .empty;
    defer tx.deinit(g);
    try appendFmt(&tx, "GET {s} HTTP/1.1\r\nHost: localhost\r\n\r\n", .{path});
    try writeAll(fd, tx.items);
    var rx: Bytes = .empty;
    defer rx.deinit(g);
    while (true) {
        if (try response(rx.items)) |m| {
            defer m.deinit();
            if (m.code != 200) return error.HTTP;
            return g.dupe(u8, m.body);
        }
        _ = try recvMore(fd, &rx, 8 * 1024 * 1024 * 1024);
    }
}
pub fn hexHash(bytes: []const u8) [64]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    return std.fmt.bytesToHex(hash, .lower);
}

pub fn ignoreSignal(_: c_int) callconv(.c) void {}
