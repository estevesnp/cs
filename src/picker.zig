const std = @import("std");
const v = @import("vaxis");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Stream = struct {
    queue: *Io.Queue([]const u8),
    future: *Io.Future(@import("main.zig").WalkError!?[]const u8),
};

const Match = struct {
    path: []const u8,
    score: usize,

    fn before(_: void, a: Match, b: Match) bool {
        return a.score < b.score;
    }
};

// Prefer compact matches in the project name over matches in parent directories.
fn score(path: []const u8, query: []const u8) ?usize {
    if (query.len == 0) return 0;
    const name = std.fs.path.basename(path);
    if (std.ascii.eqlIgnoreCase(name, query)) return 0;
    for ([_][]const u8{ name, path }, 0..) |part, tier| {
        var pos: usize = 0;
        var cost: usize = 1 + tier * Io.Dir.max_path_bytes * 4;
        for (query, 0..) |c, i| {
            const start = pos;
            while (pos < part.len and std.ascii.toLower(part[pos]) != std.ascii.toLower(c)) pos += 1;
            if (pos == part.len) break;
            cost += (pos - start) * (if (i == 0) @as(usize, 1) else 3);
            pos += 1;
        } else return cost + part.len;
    }
    return null;
}

fn resize(vx: *v.Vaxis, gpa: Allocator, tty: *v.Tty, size: v.Winsize, full: bool) !void {
    var ws = size;
    if (!full) ws.rows = @min(size.rows, @max(3, size.rows / 5 * 2));
    try vx.resize(gpa, tty.writer(), ws);
}

pub fn run(ctx: anytype, opts: anytype, command: []const u8, initial: []const []const u8, stream: ?Stream) !?[]const u8 {
    const io = ctx.io;
    const gpa = ctx.gpa;
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(gpa);
    try paths.appendSlice(gpa, initial);
    var matches: std.ArrayList(Match) = .empty;
    defer matches.deinit(gpa);
    var input = v.widgets.TextInput.init(gpa);
    defer input.deinit();
    try input.insertSliceAtCursor(opts.query);

    var buf: [4096]u8 = undefined;
    var tty = v.Tty.init(io, &buf) catch |err| switch (@as(@TypeOf(err) || error{ NoDevice, FileNotFound }, err)) {
        error.NoDevice, error.FileNotFound => {
            // Headless callers can still use exact matches. Release a blocked producer.
            if (stream) |source| {
                source.queue.close(io);
                if (try source.future.await(io)) |path| return path;
            }
            return error.NoTerminal;
        },
        else => return err,
    };
    defer tty.deinit();
    var vx = try v.init(io, gpa, ctx.environ_map, .{});
    defer vx.deinit(gpa, tty.writer());
    var loop: v.Loop(v.Event) = .init(io, &tty, &vx);
    try loop.installResizeHandler();
    defer loop.uninstallResizeHandler();
    try loop.start();
    defer loop.stop();
    if (opts.fullscreen) try vx.enterAltScreen(tty.writer());
    try resize(&vx, gpa, &tty, try tty.getWinsize(), opts.fullscreen);

    var preview: Preview = .{};
    defer preview.reset(io, gpa);
    var walking = stream != null;
    var selected: usize = 0;
    var offset: usize = 0;
    var filter = true;
    var dirty = true;
    while (true) {
        if (walking) {
            const source = stream.?;
            var batch: [1024][]const u8 = undefined;
            const count = source.queue.get(io, &batch, 0) catch |err| switch (err) {
                error.Closed => blk: {
                    if (try source.future.await(io)) |path| return path;
                    walking = false;
                    dirty = true;
                    break :blk 0;
                },
                else => return err,
            };
            try paths.appendSlice(gpa, batch[0..count]);
            filter = filter or count != 0;
        }
        if (filter) {
            const query = try input.toOwnedContents(gpa);
            defer gpa.free(query);
            matches.clearRetainingCapacity();
            for (paths.items) |path| {
                if (score(path, query)) |rank| try matches.append(gpa, .{ .path = path, .score = rank });
            }
            if (query.len != 0) std.mem.sort(Match, matches.items, {}, Match.before);
            filter = false;
            dirty = true;
        }
        const current = if (matches.items.len > 0) matches.items[selected].path else null;
        const win = vx.window();
        const show_preview = command.len != 0 and win.width >= 48;
        if (try preview.update(io, gpa, command, if (show_preview) current else null)) dirty = true;
        if (dirty and win.height >= 2 and win.width >= 6) {
            var frame = std.heap.ArenaAllocator.init(gpa);
            defer frame.deinit();
            win.clear();
            const accent: v.Style = .{ .bold = true, .fg = .{ .index = 6 } };
            _ = win.printSegment(.{ .text = "> ", .style = accent }, .{});
            input.draw(win.child(.{ .x_off = 2, .height = 1 }));
            var status: [96]u8 = undefined;
            const label = try std.fmt.bufPrint(&status, " {d}/{d}  {s}", .{ matches.items.len, paths.items.len, if (walking) "Searching..." else "Enter select  Esc cancel" });
            _ = win.printSegment(.{ .text = label, .style = .{ .dim = true } }, .{ .row_offset = win.height - 1, .wrap = .none });
            const rows = win.height -| 2;
            const width = if (show_preview) win.width / 2 else win.width;
            offset = @min(selected, @max(offset, selected + 1 -| rows));
            for (matches.items[offset..], 0..) |m, i| {
                if (i >= rows) break;
                const row = win.child(.{ .y_off = @intCast(i + 1), .width = width, .height = 1 });
                const active = offset + i == selected;
                _ = row.print(&.{ .{ .text = if (active) "> " else "  ", .style = accent }, .{ .text = try displayPath(frame.allocator(), m.path, width - 2), .style = if (active) accent else .{} } }, .{ .wrap = .none });
            }
            if (show_preview) _ = win.child(.{ .x_off = width + 1, .y_off = 1, .height = rows }).printSegment(.{ .text = if (preview.job == null) preview.text else "" }, .{});
            try vx.render(tty.writer());
            dirty = false;
        }
        const event = if (walking or preview.job != null) try loop.tryEvent() orelse {
            try io.sleep(.fromMilliseconds(12), .awake);
            continue;
        } else try loop.nextEvent();
        dirty = true;
        switch (event) {
            .winsize => |ws| try resize(&vx, gpa, &tty, ws, opts.fullscreen),
            .key_press => |key| {
                if (key.matches(v.Key.escape, .{}) or key.matches('c', .{ .ctrl = true })) return null;
                if (key.matches(v.Key.enter, .{})) return current;
                if (key.matches(v.Key.down, .{}) or key.matches('n', .{ .ctrl = true })) {
                    selected = @min(selected + 1, matches.items.len -| 1);
                } else if (key.matches(v.Key.up, .{}) or key.matches('p', .{ .ctrl = true })) {
                    selected -|= 1;
                } else {
                    try input.update(.{ .key_press = key });
                    selected = 0;
                    filter = true;
                }
            },
            else => {},
        }
    }
}

const Preview = struct {
    path: ?[]const u8 = null,
    text: []const u8 = "",
    job: ?Io.Future(void) = null,
    done: std.atomic.Value(bool) = .init(false),
    arena: std.heap.ArenaAllocator.State = .{},

    fn reset(self: *Preview, io: Io, gpa: Allocator) void {
        if (self.job) |*job| job.cancel(io);
        self.arena.promote(gpa).deinit();
        self.* = .{};
    }

    fn update(self: *Preview, io: Io, gpa: Allocator, command: []const u8, path: ?[]const u8) !bool {
        const changed = if (path) |p| self.path == null or !std.mem.eql(u8, self.path.?, p) else self.path != null;
        if (changed) {
            self.reset(io, gpa);
            self.path = path;
            if (path) |p| self.job = try io.concurrent(load, .{ self, io, gpa, command, p });
        }
        if (self.job) |*job| {
            if (self.done.load(.acquire)) {
                job.await(io);
                self.job = null;
                return true;
            }
        }
        return false;
    }

    fn load(self: *Preview, io: Io, gpa: Allocator, command: []const u8, path: []const u8) void {
        defer self.done.store(true, .release);
        var arena = self.arena.promote(gpa);
        defer self.arena = arena.state;
        self.text = execute(io, arena.allocator(), command, path) catch "Preview unavailable";
    }

    fn execute(io: Io, alloc: Allocator, command: []const u8, path: []const u8) ![]const u8 {
        const windows = @import("builtin").os.tag == .windows;
        const script = try std.mem.replaceOwned(u8, alloc, command, "{}", if (windows) "\"!CS_PROJECT!\"" else "\"$1\"");
        var env: std.process.Environ.Map = .init(alloc);
        if (windows) try env.put("CS_PROJECT", path);
        const result = try std.process.run(alloc, io, .{
            .argv = if (windows) &.{ "cmd.exe", "/d", "/v:on", "/c", script } else &.{ "/bin/sh", "-c", script, "cs", path },
            .environ_map = if (windows) &env else null,
            .stdout_limit = .limited(256 * 1024),
            .stderr_limit = .limited(16 * 1024),
        });
        const output = if (result.stdout.len > 0) result.stdout else result.stderr;
        return plainText(output);
    }
};

fn displayPath(alloc: Allocator, path: []const u8, width: usize) ![]const u8 {
    if (!std.unicode.utf8ValidateSlice(path)) return "<invalid UTF-8>";
    var start = path.len -| width;
    while (start < path.len and path[start] & 0xc0 == 0x80) start += 1;
    const text = try alloc.dupe(u8, path[start..]);
    for (text) |*c| {
        if (c.* < 32 or c.* == 127) c.* = '?';
    }
    return text;
}

// Never forward terminal control sequences emitted by preview commands.
fn plainText(output: []u8) []const u8 {
    if (!std.unicode.utf8ValidateSlice(output)) return "Binary preview";
    var n: usize = 0;
    var i: usize = 0;
    while (i < output.len) : (i += 1) {
        if (std.mem.startsWith(u8, output[i..], "\x1b[")) {
            i += 2;
            while (i < output.len and output[i] >= 0x20 and output[i] <= 0x3f) i += 1;
            if (i == output.len) break;
            if (output[i] >= 0x40 and output[i] <= 0x7e) continue;
        }
        const c = output[i];
        output[n] = if ((c < 32 and c != '\n') or c == 127) ' ' else c;
        n += 1;
    }
    return output[0..n];
}

test "preview strips terminal escapes" {
    var text = "\x1b[34mfile\x1b[0m\n".*;
    try std.testing.expectEqualStrings("file\n", plainText(&text));
}

test "preview passes project paths as one literal argument" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const path = "/tmp/a b'$HOME";
    try std.testing.expectEqualStrings(path, try Preview.execute(std.testing.io, arena.allocator(), "printf %s {}", path));
}

test "rank exact names, compact names, then parent paths" {
    try std.testing.expect(score("/a/CS", "cs").? < score("/a/cats", "cs").?);
    try std.testing.expect(score("/a/cats", "cs").? < score("/cs/foo", "cs").?);
    try std.testing.expect(score("/a/cats", "sc") == null);
    try std.testing.expectEqual(0, score("/a/cats", "").?);
}
