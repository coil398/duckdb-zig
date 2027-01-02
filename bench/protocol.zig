const std = @import("std");
const dataset = @import("dataset.zig");

const Io = std.Io;
const VerificationSummary = dataset.VerificationSummary;

pub const Mode = enum {
    driver,
    chunk,
    row,
};

pub const ProcMem = struct {
    vm_rss_kib: u64 = 0,
    vm_hwm_kib: u64 = 0,
};

pub const WorkerResult = struct {
    mode: Mode,
    elapsed_ns: u64,
    rss_before_kib: u64,
    rss_after_kib: u64,
    vm_hwm_kib: u64,
    verify: VerificationSummary,
};

pub fn readProcSelfMemory(io: Io) !ProcMem {
    const file = try Io.Dir.openFileAbsolute(io, "/proc/self/status", .{});
    defer file.close(io);

    var buf: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buf);
    var mem: ProcMem = .{};
    while (try reader.interface.takeDelimiter('\n')) |line| {
        if (std.mem.startsWith(u8, line, "VmRSS:")) {
            mem.vm_rss_kib = try parseStatusKiB(line["VmRSS:".len..]);
        } else if (std.mem.startsWith(u8, line, "VmHWM:")) {
            mem.vm_hwm_kib = try parseStatusKiB(line["VmHWM:".len..]);
        }
    }
    return mem;
}

fn parseStatusKiB(raw: []const u8) !u64 {
    const trimmed = std.mem.trim(u8, raw, " \t\r");
    var it = std.mem.tokenizeAny(u8, trimmed, " \t");
    const num = it.next() orelse return error.InvalidProcStatus;
    return std.fmt.parseInt(u64, num, 10);
}

pub fn writeResultLine(w: *Io.Writer, res: WorkerResult) !void {
    try w.print(
        "RESULT mode={t} elapsed_ns={d} rss_before_kib={d} rss_after_kib={d} vm_hwm_kib={d} " ++
            "rows={d} nn_entity={d} nn_short={d} nn_detail={d} nn_active={d} " ++
            "nn_m000={d} nn_m346={d} nn_m692={d} " ++
            "sum_m000_bits=0x{x:0>16} sum_m346_bits=0x{x:0>16} sum_m692_bits=0x{x:0>16} " ++
            "empty_detail={d} short_jp={d} long_jp={d} long_str={d} checksum=0x{x:0>16}\n",
        .{
            res.mode,
            res.elapsed_ns,
            res.rss_before_kib,
            res.rss_after_kib,
            res.vm_hwm_kib,
            res.verify.rows,
            res.verify.nn_entity,
            res.verify.nn_short,
            res.verify.nn_detail,
            res.verify.nn_active,
            res.verify.nn_m000,
            res.verify.nn_m346,
            res.verify.nn_m692,
            res.verify.sum_m000_bits,
            res.verify.sum_m346_bits,
            res.verify.sum_m692_bits,
            res.verify.empty_detail,
            res.verify.short_jp,
            res.verify.long_jp,
            res.verify.long_str,
            res.verify.checksum,
        },
    );
}

pub fn parseResultLine(stdout: []const u8) !WorkerResult {
    var it = std.mem.splitScalar(u8, stdout, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (!std.mem.startsWith(u8, line, "RESULT ")) continue;

        var sample: WorkerResult = .{
            .mode = .driver,
            .elapsed_ns = 0,
            .rss_before_kib = 0,
            .rss_after_kib = 0,
            .vm_hwm_kib = 0,
            .verify = .{},
        };
        var saw_mode = false;
        var saw_elapsed = false;
        var saw_checksum = false;

        var toks = std.mem.tokenizeScalar(u8, line["RESULT ".len..], ' ');
        while (toks.next()) |tok| {
            const eq = std.mem.findScalar(u8, tok, '=') orelse return error.MalformedResultToken;
            const key = tok[0..eq];
            const val = tok[eq + 1 ..];

            if (std.mem.eql(u8, key, "mode")) {
                if (std.mem.eql(u8, val, "chunk")) {
                    sample.mode = .chunk;
                } else if (std.mem.eql(u8, val, "row")) {
                    sample.mode = .row;
                } else {
                    return error.InvalidResultMode;
                }
                saw_mode = true;
            } else if (std.mem.eql(u8, key, "elapsed_ns")) {
                sample.elapsed_ns = try std.fmt.parseInt(u64, val, 10);
                saw_elapsed = true;
            } else if (std.mem.eql(u8, key, "rss_before_kib")) {
                sample.rss_before_kib = try std.fmt.parseInt(u64, val, 10);
            } else if (std.mem.eql(u8, key, "rss_after_kib")) {
                sample.rss_after_kib = try std.fmt.parseInt(u64, val, 10);
            } else if (std.mem.eql(u8, key, "vm_hwm_kib")) {
                sample.vm_hwm_kib = try std.fmt.parseInt(u64, val, 10);
            } else if (std.mem.eql(u8, key, "rows")) {
                sample.verify.rows = try std.fmt.parseInt(i64, val, 10);
            } else if (std.mem.eql(u8, key, "nn_entity")) {
                sample.verify.nn_entity = try std.fmt.parseInt(i64, val, 10);
            } else if (std.mem.eql(u8, key, "nn_short")) {
                sample.verify.nn_short = try std.fmt.parseInt(i64, val, 10);
            } else if (std.mem.eql(u8, key, "nn_detail")) {
                sample.verify.nn_detail = try std.fmt.parseInt(i64, val, 10);
            } else if (std.mem.eql(u8, key, "nn_active")) {
                sample.verify.nn_active = try std.fmt.parseInt(i64, val, 10);
            } else if (std.mem.eql(u8, key, "nn_m000")) {
                sample.verify.nn_m000 = try std.fmt.parseInt(i64, val, 10);
            } else if (std.mem.eql(u8, key, "nn_m346")) {
                sample.verify.nn_m346 = try std.fmt.parseInt(i64, val, 10);
            } else if (std.mem.eql(u8, key, "nn_m692")) {
                sample.verify.nn_m692 = try std.fmt.parseInt(i64, val, 10);
            } else if (std.mem.eql(u8, key, "sum_m000_bits")) {
                sample.verify.sum_m000_bits = try parseHexU64(val);
            } else if (std.mem.eql(u8, key, "sum_m346_bits")) {
                sample.verify.sum_m346_bits = try parseHexU64(val);
            } else if (std.mem.eql(u8, key, "sum_m692_bits")) {
                sample.verify.sum_m692_bits = try parseHexU64(val);
            } else if (std.mem.eql(u8, key, "empty_detail")) {
                sample.verify.empty_detail = try std.fmt.parseInt(i64, val, 10);
            } else if (std.mem.eql(u8, key, "short_jp")) {
                sample.verify.short_jp = try std.fmt.parseInt(i64, val, 10);
            } else if (std.mem.eql(u8, key, "long_jp")) {
                sample.verify.long_jp = try std.fmt.parseInt(i64, val, 10);
            } else if (std.mem.eql(u8, key, "long_str")) {
                sample.verify.long_str = try std.fmt.parseInt(i64, val, 10);
            } else if (std.mem.eql(u8, key, "checksum")) {
                sample.verify.checksum = try parseHexU64(val);
                saw_checksum = true;
            } else {
                return error.UnknownResultKey;
            }
        }

        if (!saw_mode or !saw_elapsed or !saw_checksum) return error.IncompleteResultLine;
        return sample;
    }
    return error.MissingResultLine;
}

fn parseHexU64(val: []const u8) !u64 {
    if (!std.mem.startsWith(u8, val, "0x")) return error.InvalidHexPrefix;
    return std.fmt.parseInt(u64, val[2..], 16);
}
