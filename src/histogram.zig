const std = @import("std");
const x = @import("common.zig");
pub const names = [_][]const u8{ "status", "list", "lock_all", "lock_200", "lock_409", "http_all", "attempt_to_lock_response", "successful_user", "success_completion_since_run_start" };
pub const Histogram = struct {
    bins: [4096]u64 = @splat(0),
    count: u64 = 0,
    min: u64 = std.math.maxInt(u64),
    max: u64 = 0,
    sum: f64 = 0,
    pub fn index(v: u64) usize {
        if (v < 64) return @intCast(v);
        const e: usize = 63 - @clz(v);
        return 64 + (e - 6) * 64 + @as(usize, @intCast((v - (@as(u64, 1) << @as(u6, @intCast(e)))) >> @as(u6, @intCast(e - 6))));
    }
    pub fn upper(i: usize) u64 {
        if (i < 64) return @intCast(i);
        const e = (i - 64) / 64 + 6;
        const sub = (i - 64) % 64;
        if (e == 63 and sub == 63) return std.math.maxInt(u64);
        return (@as(u64, 1) << @as(u6, @intCast(e))) + ((@as(u64, @intCast(sub)) + 1) << @as(u6, @intCast(e - 6))) - 1;
    }
    pub fn record(self: *Histogram, ns: u64) void {
        self.bins[index(ns)] += 1;
        self.count += 1;
        self.min = @min(self.min, ns);
        self.max = @max(self.max, ns);
        self.sum += @floatFromInt(ns);
    }
    pub fn merge(self: *Histogram, other: *const Histogram) void {
        if (other.count == 0) return;
        for (&self.bins, other.bins) |*a, b| a.* += b;
        self.count += other.count;
        self.min = @min(self.min, other.min);
        self.max = @max(self.max, other.max);
        self.sum += other.sum;
    }
    pub fn quantile(self: *const Histogram, p: f64) u64 {
        if (self.count == 0) return 0;
        const rank: u64 = @intFromFloat(@ceil(@as(f64, @floatFromInt(self.count)) * p));
        var n: u64 = 0;
        for (self.bins, 0..) |v, i| {
            n += v;
            if (n >= rank) return upper(i);
        }
        return self.max;
    }
    pub fn json(self: *const Histogram, out: *x.Bytes) !void {
        try x.appendFmt(out, "{{\"count\":{d},\"min_ms\":{d:.6},\"max_ms\":{d:.6},\"mean_ms\":{d:.6},\"p50_ms\":{d:.6},\"p95_ms\":{d:.6},\"p99_ms\":{d:.6},\"buckets_upper_ns_count\":[", .{ self.count, ms(if (self.count == 0) 0 else self.min), ms(self.max), if (self.count == 0) @as(f64, 0) else self.sum / @as(f64, @floatFromInt(self.count)) / 1e6, ms(self.quantile(0.5)), ms(self.quantile(0.95)), ms(self.quantile(0.99)) });
        var first = true;
        for (self.bins, 0..) |v, i| {
            if (v == 0) continue;
            if (!first) try out.append(x.g, ',');
            first = false;
            try x.appendFmt(out, "[{d},{d}]", .{ upper(i), v });
        }
        try out.appendSlice(x.g, "]}");
    }
};
pub fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e6;
}
