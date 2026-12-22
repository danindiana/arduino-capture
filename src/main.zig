const std = @import("std");
const c = @cImport({
    @cInclude("termios.h");
    @cInclude("fcntl.h");
    @cInclude("unistd.h");
    @cInclude("errno.h");
});

const DEFAULT_DEVICE = "/dev/ttyACM0";
const MAX_LINE_LEN: usize = 1024;
const STACK_FMT_BUF_LEN: usize = 512;

const Config = struct {
    device: []const u8 = DEFAULT_DEVICE,
    log_path: ?[]const u8 = null,
    show_help: bool = false,
};

const ArgError = error{
    MissingDeviceValue,
    InvalidDevicePath,
    InvalidLogPath,
    UnknownFlag,
    TooManyArguments,
};

fn errnoVal() c_int {
    return std.c._errno().*;
}

/// Write all bytes to a POSIX file descriptor, retrying on EINTR and handling short writes.
fn writeAllFd(fd: c_int, data: []const u8) !void {
    var written: usize = 0;
    while (written < data.len) {
        const remaining = data[written..];
        const n = c.write(fd, remaining.ptr, remaining.len);
        if (n < 0) {
            if (errnoVal() == c.EINTR) continue;
            return error.WriteFailed;
        }
        if (n == 0) return error.WriteFailed;
        written += @intCast(n);
    }
}

/// Best-effort status/error message write to stderr (fd 2).
fn writeStderr(msg: []const u8) void {
    writeAllFd(2, msg) catch {};
}

fn isValidPath(path: []const u8) bool {
    if (path.len == 0) return false;
    for (path) |ch| {
        if (ch == 0 or ch < 0x20 or ch == 0x7f) return false;
    }
    return true;
}

/// Parse CLI arguments while preserving backwards compatibility:
///   arduino-capture [logfile]
///   arduino-capture [-d|--device <path>] [logfile]
///   arduino-capture [-h|--help]
fn parseArgs(args: []const []const u8, default_device: []const u8) ArgError!Config {
    if (!isValidPath(default_device)) return error.InvalidDevicePath;

    var cfg = Config{ .device = default_device };
    var i: usize = 1;
    var saw_double_dash = false;

    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!saw_double_dash) {
            if (std.mem.eql(u8, arg, "--")) {
                saw_double_dash = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
                cfg.show_help = true;
                return cfg;
            }
            if (std.mem.eql(u8, arg, "-d") or std.mem.eql(u8, arg, "--device")) {
                i += 1;
                if (i >= args.len) return error.MissingDeviceValue;
                if (!isValidPath(args[i])) return error.InvalidDevicePath;
                cfg.device = args[i];
                continue;
            }
            if (arg.len > 1 and arg[0] == '-') {
                return error.UnknownFlag;
            }
        }

        if (cfg.log_path != null) return error.TooManyArguments;
        if (!isValidPath(arg)) return error.InvalidLogPath;
        cfg.log_path = arg;
    }

    return cfg;
}

fn printUsage() void {
    writeStderr(
        "Usage: arduino-capture [-d|--device <path>] [logfile]\n" ++
            "  -d, --device <path>  Serial device path (default: $ARDUINO_DEVICE or /dev/ttyACM0)\n" ++
            "  -h, --help           Show this help message\n" ++
            "  logfile              Optional file to append timestamped lines to\n",
    );
}

fn configureSerial(fd: c_int) !void {
    var tty: c.struct_termios = std.mem.zeroes(c.struct_termios);

    if (c.tcgetattr(fd, &tty) < 0) {
        writeStderr("tcgetattr failed\n");
        return error.TcgetattrFailed;
    }

    if (c.cfsetispeed(&tty, c.B9600) < 0 or c.cfsetospeed(&tty, c.B9600) < 0) {
        writeStderr("cfsetispeed/cfsetospeed failed\n");
        return error.SetBaudFailed;
    }

    // 8N1
    tty.c_cflag = (tty.c_cflag & ~@as(c_uint, c.CSIZE)) | c.CS8;
    tty.c_cflag &= ~(@as(c_uint, c.PARENB) | @as(c_uint, c.CSTOPB) | @as(c_uint, c.CRTSCTS));
    tty.c_cflag |= @as(c_uint, c.CLOCAL | c.CREAD);

    // Raw input: no echo, no canonical, no signals
    tty.c_lflag &= ~@as(c_uint, c.ECHO | c.ECHONL | c.ICANON | c.ISIG | c.IEXTEN);

    // Raw output
    tty.c_oflag &= ~@as(c_uint, c.OPOST);

    // Raw input flags: disable break processing, 7-bit stripping, CR/NL translation, and software flow control
    tty.c_iflag &= ~@as(
        c_uint,
        c.IGNBRK | c.BRKINT | c.PARMRK | c.ISTRIP | c.ICRNL | c.INLCR | c.IGNCR | c.IXON | c.IXOFF | c.IXANY,
    );

    // Block until at least 1 byte arrives, no timeout
    tty.c_cc[c.VMIN] = 1;
    tty.c_cc[c.VTIME] = 0;

    if (c.tcsetattr(fd, c.TCSANOW, &tty) < 0) {
        writeStderr("tcsetattr failed\n");
        return error.TcsetattrFailed;
    }
}

const FormattedLine = struct {
    slice: []const u8,
    heap_owned: bool,

    fn deinit(self: FormattedLine, alloc: std.mem.Allocator) void {
        if (self.heap_owned) alloc.free(self.slice);
    }
};

/// Format "{ts} {line}\n" into stack_buf when it fits, or fall back to heap allocation.
/// Never fails with error.NoSpaceLeft regardless of line length.
fn formatLine(
    alloc: std.mem.Allocator,
    stack_buf: []u8,
    ts: i64,
    line: []const u8,
) !FormattedLine {
    if (std.fmt.bufPrint(stack_buf, "{d} {s}\n", .{ ts, line })) |msg| {
        return .{ .slice = msg, .heap_owned = false };
    } else |err| switch (err) {
        error.NoSpaceLeft => {
            const msg = try std.fmt.allocPrint(alloc, "{d} {s}\n", .{ ts, line });
            return .{ .slice = msg, .heap_owned = true };
        },
    }
}

/// Write a formatted line to out_fd (stdout in production) and optionally to a log file.
fn writeLineToFd(
    alloc: std.mem.Allocator,
    out_fd: c_int,
    log_file: ?std.fs.File,
    ts: i64,
    line: []const u8,
) !void {
    var buf: [STACK_FMT_BUF_LEN]u8 = undefined;
    const formatted = try formatLine(alloc, &buf, ts, line);
    defer formatted.deinit(alloc);

    try writeAllFd(out_fd, formatted.slice);
    if (log_file) |f| try f.writeAll(formatted.slice);
}

/// Bounded line framer that splits on '\r' or '\n', skips empty lines
/// (handling '\r\n', '\n', and '\r' cleanly without double-flushing), and
/// caps memory usage at max_len bytes per line.
const LineFramer = struct {
    buf: std.ArrayList(u8) = .empty,
    max_len: usize = MAX_LINE_LEN,
    truncated: bool = false,

    fn deinit(self: *LineFramer, alloc: std.mem.Allocator) void {
        self.buf.deinit(alloc);
    }

    fn feed(
        self: *LineFramer,
        alloc: std.mem.Allocator,
        chunk: []const u8,
        context: anytype,
        comptime onLine: fn (@TypeOf(context), []const u8, bool) anyerror!void,
    ) !void {
        for (chunk) |byte| {
            if (byte == '\r' or byte == '\n') {
                if (self.buf.items.len > 0) {
                    const was_truncated = self.truncated;
                    self.truncated = false;
                    defer self.buf.clearRetainingCapacity();
                    try onLine(context, self.buf.items, was_truncated);
                } else {
                    self.truncated = false;
                }
            } else if (self.buf.items.len < self.max_len) {
                try self.buf.append(alloc, byte);
            } else {
                self.truncated = true;
            }
        }
    }
};

const EmitContext = struct {
    alloc: std.mem.Allocator,
    out_fd: c_int,
    log_file: ?std.fs.File,

    fn emit(self: EmitContext, line: []const u8, was_truncated: bool) !void {
        if (was_truncated) {
            writeStderr("Warning: line exceeded maximum length and was truncated\n");
        }
        try writeLineToFd(self.alloc, self.out_fd, self.log_file, std.time.timestamp(), line);
    }
};

fn openSerialDevice(alloc: std.mem.Allocator, device: []const u8) !c_int {
    const dev_z = try alloc.dupeZ(u8, device);
    defer alloc.free(dev_z);

    const fd = c.open(dev_z.ptr, c.O_RDWR | c.O_NOCTTY | c.O_CLOEXEC, @as(c_int, 0));
    if (fd < 0) {
        var msg_buf: [256]u8 = undefined;
        if (std.fmt.bufPrint(&msg_buf, "Failed to open {s}\n", .{device})) |msg| {
            writeStderr(msg);
        } else |_| {
            writeStderr("Failed to open serial device\n");
        }
        return error.OpenFailed;
    }
    return fd;
}

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    const args = try std.process.argsAlloc(alloc);
    defer std.process.argsFree(alloc, args);

    const env_device = std.posix.getenv("ARDUINO_DEVICE") orelse DEFAULT_DEVICE;
    const cfg = parseArgs(args, env_device) catch |err| {
        switch (err) {
            error.MissingDeviceValue => writeStderr("Error: --device requires a path argument\n"),
            error.InvalidDevicePath => writeStderr("Error: invalid device path\n"),
            error.InvalidLogPath => writeStderr("Error: invalid log file path\n"),
            error.UnknownFlag => writeStderr("Error: unknown option\n"),
            error.TooManyArguments => writeStderr("Error: too many arguments\n"),
        }
        printUsage();
        return err;
    };

    if (cfg.show_help) {
        printUsage();
        return;
    }

    // Open and configure the serial device BEFORE creating any log file so
    // failed device opens do not leave stray 0-byte log files on disk.
    const fd = try openSerialDevice(alloc, cfg.device);
    defer _ = c.close(fd);

    try configureSerial(fd);

    var log_file: ?std.fs.File = null;
    defer if (log_file) |f| f.close();

    if (cfg.log_path) |path| {
        log_file = try std.fs.cwd().createFile(path, .{ .truncate = false });
        if (log_file) |f| try f.seekFromEnd(0);
        writeStderr("Logging to file\n");
    }

    // Flush accumulated bytes from the kernel rx buffer before reading
    if (c.tcflush(fd, c.TCIFLUSH) < 0) {
        writeStderr("Warning: tcflush failed\n");
    }

    var banner_buf: [320]u8 = undefined;
    if (std.fmt.bufPrint(
        &banner_buf,
        "Capturing from {s} at 9600 baud. Ctrl+C to stop.\n",
        .{cfg.device},
    )) |banner| {
        writeStderr(banner);
    } else |_| {
        writeStderr("Capturing at 9600 baud. Ctrl+C to stop.\n");
    }

    var raw_buf: [256]u8 = undefined;
    var framer = LineFramer{};
    defer framer.deinit(alloc);

    const emit_ctx = EmitContext{
        .alloc = alloc,
        .out_fd = 1,
        .log_file = log_file,
    };

    while (true) {
        const n = c.read(fd, &raw_buf, raw_buf.len);
        if (n < 0) {
            if (errnoVal() == c.EINTR) continue;
            writeStderr("read error\n");
            return error.ReadFailed;
        }
        if (n == 0) {
            // With VMIN=1, VTIME=0, read() == 0 indicates EOF / USB disconnect.
            // Exiting cleanly prevents a 100% CPU busy-spin on unplug.
            writeStderr("Device disconnected (EOF)\n");
            return;
        }

        try framer.feed(alloc, raw_buf[0..@intCast(n)], emit_ctx, EmitContext.emit);
    }
}

// ── Unit Tests ────────────────────────────────────────────────────────────────

test "parseArgs defaults and positional logfile" {
    const argv0 = [_][]const u8{"arduino-capture"};
    const c0 = try parseArgs(&argv0, DEFAULT_DEVICE);
    try std.testing.expectEqualStrings(DEFAULT_DEVICE, c0.device);
    try std.testing.expect(c0.log_path == null);
    try std.testing.expect(!c0.show_help);

    const argv1 = [_][]const u8{ "arduino-capture", "entropy.log" };
    const c1 = try parseArgs(&argv1, DEFAULT_DEVICE);
    try std.testing.expectEqualStrings(DEFAULT_DEVICE, c1.device);
    try std.testing.expectEqualStrings("entropy.log", c1.log_path.?);
}

test "parseArgs device override and help" {
    const argv = [_][]const u8{ "arduino-capture", "--device", "/dev/ttyACM1", "out.log" };
    const cfg = try parseArgs(&argv, DEFAULT_DEVICE);
    try std.testing.expectEqualStrings("/dev/ttyACM1", cfg.device);
    try std.testing.expectEqualStrings("out.log", cfg.log_path.?);

    const argv_short = [_][]const u8{ "arduino-capture", "-d", "/dev/ttyUSB0" };
    const cfg_short = try parseArgs(&argv_short, DEFAULT_DEVICE);
    try std.testing.expectEqualStrings("/dev/ttyUSB0", cfg_short.device);
    try std.testing.expect(cfg_short.log_path == null);

    const argv_help = [_][]const u8{ "arduino-capture", "--help" };
    const cfg_help = try parseArgs(&argv_help, DEFAULT_DEVICE);
    try std.testing.expect(cfg_help.show_help);
}

test "parseArgs rejects invalid arguments" {
    const missing_dev = [_][]const u8{ "arduino-capture", "--device" };
    try std.testing.expectError(error.MissingDeviceValue, parseArgs(&missing_dev, DEFAULT_DEVICE));

    const bad_dev = [_][]const u8{ "arduino-capture", "--device", "/dev/tty\nACM0" };
    try std.testing.expectError(error.InvalidDevicePath, parseArgs(&bad_dev, DEFAULT_DEVICE));

    const empty_dev = [_][]const u8{ "arduino-capture", "-d", "" };
    try std.testing.expectError(error.InvalidDevicePath, parseArgs(&empty_dev, DEFAULT_DEVICE));

    const unknown_flag = [_][]const u8{ "arduino-capture", "--bogus" };
    try std.testing.expectError(error.UnknownFlag, parseArgs(&unknown_flag, DEFAULT_DEVICE));

    const extra_arg = [_][]const u8{ "arduino-capture", "a.log", "b.log" };
    try std.testing.expectError(error.TooManyArguments, parseArgs(&extra_arg, DEFAULT_DEVICE));

    const dash_log = [_][]const u8{ "arduino-capture", "--", "-weird.log" };
    const cfg_dash = try parseArgs(&dash_log, DEFAULT_DEVICE);
    try std.testing.expectEqualStrings("-weird.log", cfg_dash.log_path.?);
}

test "formatLine handles short and arbitrarily long lines without NoSpaceLeft" {
    const alloc = std.testing.allocator;
    var small_buf: [32]u8 = undefined;

    const short = try formatLine(alloc, &small_buf, 1773445080, "8hyspSLHGb8F7AdE");
    defer short.deinit(alloc);
    try std.testing.expect(!short.heap_owned);
    try std.testing.expectEqualStrings("1773445080 8hyspSLHGb8F7AdE\n", short.slice);

    const long_payload = "A" ** 400;
    const long_res = try formatLine(alloc, &small_buf, 1773445080, long_payload);
    defer long_res.deinit(alloc);
    try std.testing.expect(long_res.heap_owned);
    try std.testing.expect(std.mem.startsWith(u8, long_res.slice, "1773445080 "));
    try std.testing.expect(std.mem.endsWith(u8, long_res.slice, "\n"));
    try std.testing.expectEqual(@as(usize, 10 + 1 + 400 + 1), long_res.slice.len);
}

test "LineFramer handles CRLF, LF, CR, split endings, empty lines, and truncation" {
    const alloc = std.testing.allocator;

    const Collector = struct {
        alloc: std.mem.Allocator,
        lines: std.ArrayList([]u8) = .empty,
        trunc_count: usize = 0,

        fn deinit(self: *@This()) void {
            for (self.lines.items) |item| self.alloc.free(item);
            self.lines.deinit(self.alloc);
        }

        fn onLine(self: *@This(), line: []const u8, was_truncated: bool) !void {
            if (was_truncated) self.trunc_count += 1;
            const copy = try self.alloc.dupe(u8, line);
            try self.lines.append(self.alloc, copy);
        }
    };

    var col = Collector{ .alloc = alloc };
    defer col.deinit();

    var framer = LineFramer{ .max_len = 8 };
    defer framer.deinit(alloc);

    // Mix of \r\n, split \r + \n across chunks, \n, \r, empty lines, and overlong line
    try framer.feed(alloc, "\r\n\nabc\r", &col, Collector.onLine);
    try framer.feed(alloc, "\ndef\n\rghi\r1234567890EXTRA\r\njkl\n", &col, Collector.onLine);

    try std.testing.expectEqual(@as(usize, 5), col.lines.items.len);
    try std.testing.expectEqualStrings("abc", col.lines.items[0]);
    try std.testing.expectEqualStrings("def", col.lines.items[1]);
    try std.testing.expectEqualStrings("ghi", col.lines.items[2]);
    try std.testing.expectEqualStrings("12345678", col.lines.items[3]);
    try std.testing.expectEqualStrings("jkl", col.lines.items[4]);
    try std.testing.expectEqual(@as(usize, 1), col.trunc_count);
}

test "writeLineToFd writes to both output fd and append-mode log file" {
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out_file = try tmp.dir.createFile("stdout.txt", .{ .read = true });
    defer out_file.close();

    const log_file = try tmp.dir.createFile("capture.log", .{ .read = true, .truncate = false });
    defer log_file.close();
    try log_file.writeAll("PREEXISTING\n");
    try log_file.seekFromEnd(0);

    try writeLineToFd(alloc, out_file.handle, log_file, 1773445080, "8hyspSLHGb8F7AdE");

    try out_file.seekTo(0);
    var out_buf: [128]u8 = undefined;
    const out_n = try out_file.readAll(&out_buf);
    try std.testing.expectEqualStrings("1773445080 8hyspSLHGb8F7AdE\n", out_buf[0..out_n]);

    try log_file.seekTo(0);
    var log_buf: [128]u8 = undefined;
    const log_n = try log_file.readAll(&log_buf);
    try std.testing.expectEqualStrings("PREEXISTING\n1773445080 8hyspSLHGb8F7AdE\n", log_buf[0..log_n]);
}
