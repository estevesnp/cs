const std = @import("std");
const builtin = @import("builtin");
const options = @import("options");
const cfg = @import("config.zig");
const tmux = @import("tmux.zig");
const walk = @import("walk/lib.zig");

const mem = std.mem;
const process = std.process;

const assert = std.safety.assert;

const Io = std.Io;
const Allocator = std.mem.Allocator;

const SearchStrategy = cfg.SearchStrategy;
const MatchMode = cfg.MatchMode;
const Action = cfg.Action;
const EditMode = cfg.EditMode;

const is_windows = builtin.target.os.tag == .windows;

pub fn main(init: process.Init) !void {
    var stdout_buf: [128]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(init.io, &stdout_buf);

    var stderr_buf: [128]u8 = undefined;
    var stderr = Io.File.stderr().writerStreaming(init.io, &stderr_buf);

    const ctx: Ctx = .init(init, &stdout, &stderr);

    const args = try init.minimal.args.toSlice(ctx.arena);

    const cmd = parseArgs(ctx.arena, ctx.stderrW(), args) catch |err| switch (err) {
        error.Help => try writeHelpAndExit(ctx.stdout),
        error.Usage => process.exit(1), // assumes usage error has already been printed
        error.OutOfMemory => |e| return e,
    };

    switch (cmd) {
        .version => try printVersion(ctx),
        .search => |opts| try search(ctx, opts),
        .env => |opts| try printEnv(ctx, opts),
        .edit => |opts| try editConfig(ctx, opts),
        .roots => |opts| try updateRoots(ctx, opts),
        .shell => |opts| try handleShell(ctx, opts),
    }

    return process.cleanExit(ctx.io);
}

const Ctx = struct {
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    environ_map: *process.Environ.Map,

    stdout: *Io.File.Writer,
    stderr: *Io.File.Writer,

    fn init(proc_init: process.Init, stdout: *Io.File.Writer, stderr: *Io.File.Writer) Ctx {
        return .{
            .io = proc_init.io,
            .gpa = proc_init.gpa,
            .arena = proc_init.arena.allocator(),
            .environ_map = proc_init.environ_map,
            .stdout = stdout,
            .stderr = stderr,
        };
    }

    fn stdoutW(ctx: Ctx) *Io.Writer {
        return &ctx.stdout.interface;
    }

    fn stderrW(ctx: Ctx) *Io.Writer {
        return &ctx.stderr.interface;
    }

    fn stdoutErr(ctx: Ctx) Io.File.Writer.Error {
        return ctx.stdout.err.?;
    }

    fn stderrErr(ctx: Ctx) Io.File.Writer.Error {
        return ctx.stderr.err.?;
    }

    fn report(ctx: Ctx, data: []const u8) !void {
        if (data.len == 0) return;
        ctx.stderr.interface.writeAll(data) catch return ctx.stderr.err.?;
        try ctx.stderr.flush();
    }

    fn reportf(ctx: Ctx, comptime fmt: []const u8, args: anytype) !void {
        const format = comptime mem.trimEnd(u8, fmt, "\n") ++ "\n";
        ctx.stderr.interface.print(format, args) catch
            return ctx.stderr.err.?;
        try ctx.stderr.flush();
    }

    fn exit(ctx: Ctx, comptime fmt: []const u8, args: anytype) !noreturn {
        try ctx.reportf(fmt, args);
        process.exit(1);
    }
};

fn writeHelpAndExit(writer: *Io.File.Writer) !noreturn {
    writer.interface.writeAll(usage) catch return writer.err.?;
    try writer.flush();
    process.exit(0);
}

const usage =
    \\usage: cs [action] [flags]
    \\
    \\subcommands:
    \\
    \\  search                      search for project
    \\  env                         print config and environment information
    \\  edit                        edit config
    \\  roots                       add or remove paths to roots. accepts alias 'root'
    \\  shell                       print shell integrations
    \\  version                     print version. also accepts --version and -v
    \\  help                        print this message. also accepts --help and -h
    \\
    \\search:
    \\
    \\  description: search for projects from configured roots
    \\
    \\  usage: cs [search] [flags] [project]
    \\
    \\  arguments:
    \\    project                   query to pre-fill picker. if it has an exact match
    \\                              to any project, instantly selects it
    \\
    \\  flags:
    \\    -s, --strategy <strat>    strategy for how to search for projects.
    \\                              concurrent: search for projects and attempt to
    \\                                          match while also displaying paths
    \\                                          inside fzf
    \\                              blocking:   first search for projects and then
    \\                                          spawn fzf if no match is found
    \\                              the option can be chosen directly, e.g. --blocking
    \\                              options: concurrent (default), blocking
    \\
    \\    -a, --action <action>     select action to perform on project selection.
    \\                              'list' prints all matches, skipping selection.
    \\                              the option can be chosen directly, e.g. --print
    \\                              options: session, window, print, list
    \\
    \\    --match <mode>            how to handle an exact project match for a query.
    \\                              a match is when the query is the same as a project
    \\                              name and it is unique between all found projects.
    \\                              auto:   skip the fzf picker on an exact match
    \\                              ignore: never skip the fzf picker, only pre-fill
    \\                                      its query
    \\                              force:  never spawn fzf. errors if there is no
    \\                                      exact match
    \\                              options: auto (default), ignore, force
    \\
    \\    -r, --root <root> ...     set which roots to search from.
    \\                              can pass multiple roots by repeating the flag.
    \\                              e.g.: cs search -r . -r ../dir
    \\
    \\    -m, --marker <mark> ...   set markers to determine when a project was found.
    \\                              can pass multiple markers by repeating the flag.
    \\                              e.g.: cs search -m .git -m build.zig
    \\
    \\    -d, --max-depth <depth>   how many directories deep to search for in each
    \\                              root. defaults to 5
    \\
    \\    -c, --continue            continue iterating a directory when a marker is
    \\                              found
    \\
    \\    --no-continue             stop iterating a directory when a marker is found.
    \\                              opposite of --continue
    \\
    \\    -f, --fullscreen          fullscreen the fzf picker window.
    \\
    \\    --no-fullscreen           don't fullscreen the fzf picker window.
    \\                              opposite of --fullscreen.
    \\
    \\    -p, --preview <preview>   preview to use on fzf. e.g.: 'ls {}'
    \\
    \\    --no-preview              equivalent to --preview=''. disables fzf preview
    \\
    \\
    \\env:
    \\  description: display environment information about the program, such as the
    \\               config path, the config itself and what roots are configured
    \\               when searching
    \\
    \\  usage: cs env [flags]
    \\    -c, --config <display>    select how to display the config. either display
    \\                              all possible options (full), or only the ones that
    \\                              are configured (partial).
    \\                              the option can be chosen directly, e.g. --full
    \\                              options: partial (default), full
    \\
    \\
    \\edit:
    \\  description: open the config inside your editor
    \\
    \\  usage: cs edit [flags]
    \\
    \\  flags:
    \\    -m, --mode                select what to open in the editor.
    \\                              options: config (default), roots, dir (config dir)
    \\
    \\    -e, --editor              select what editor to open the config with.
    \\                              if none is provided, defaults to the environment:
    \\                              CS_EDITOR -> VISUAL -> EDITOR
    \\
    \\
    \\roots:
    \\  description: add or remove the paths that are configured as roots
    \\
    \\  usage: cs root[s] [flags] [paths]
    \\
    \\  arguments:
    \\    paths                     paths to perform the action on.
    \\                              when adding, paths must always be provided.
    \\                              when removing, paths must be provided unless the
    \\                              --clear flag is provided.
    \\
    \\  flags:
    \\    -a, --add                 add the selected paths from roots. default option
    \\
    \\    -r, --remove              remove the selected paths from roots
    \\
    \\    -c, --clear               remove all paths before performing an action.
    \\                              can be used with 'remove' to clear out all roots
    \\
    \\    --no-clear                opposite of --clear
    \\
    \\
    \\shell:
    \\  description: print shell integrations using cs to embed in scripts
    \\
    \\  usage:  cs shell [shell] [flags]
    \\
    \\  arguments:
    \\    shell                     shell to print integrations for. if no shell is
    \\                              provided, tries using SHELL from the environment.
    \\                              currently provides the 'csd' function, for
    \\                              changing directories using 'cs'.
    \\                              supported shells: bash, zsh, fish, nu
    \\
    \\  flags:
    \\    --csd <name>              rename 'csd' function
    \\
    \\    --csd-flags <flags>       flags passed alongside 'cs search --print' on the
    \\                              'csd' function
    \\
;

const CmdError = error{ Help, Usage, OutOfMemory };

const Cmd = union(enum) {
    search: SearchOpts,
    env: EnvOpts,
    edit: EditOpts,
    shell: ShellOpts,
    roots: RootOpts,
    version,
};

const SearchOpts = struct {
    query: ?[]const u8,
    preview: ?[]const u8,
    max_depth: ?usize,
    strategy: ?SearchStrategy,
    action: ?Action,
    match: ?MatchMode,
    roots: ?[]const []const u8,
    markers: ?[]const []const u8,
    continue_on_marker: ?bool,
    fullscreen: ?bool,
};

const ConfigDisplay = enum { full, partial };

const EnvOpts = struct {
    config_display: ?ConfigDisplay,
};

const EditOpts = struct {
    mode: ?EditMode,
    editor: ?[]const u8,
};

const RootAction = enum {
    add,
    remove,
};

const RootOpts = struct {
    action: ?RootAction,
    paths: ?[]const []const u8,
    clear: ?bool,
};

const Shell = enum {
    bash,
    zsh,
    fish,
    nu,
};

const ShellOpts = struct {
    shell: ?Shell,
    csd_name: ?[]const u8,
    csd_flags: ?[]const u8,
};

fn parseArgs(arena: Allocator, w: *Io.Writer, args: []const []const u8) CmdError!Cmd {
    var it: Iter = .init(args[1..]);

    while (it.next()) |arg| {
        if (eqlAny(arg, &.{ "help", "--help", "-h" })) return CmdError.Help;
        if (eqlAny(arg, &.{ "version", "--version", "-v" })) return .version;
        if (mem.eql(u8, arg, "env")) return .{ .env = try parseEnv(&it, w) };
        if (mem.eql(u8, arg, "edit")) return .{ .edit = try parseEdit(&it, w) };
        if (eqlAny(arg, &.{ "roots", "root" })) return .{ .roots = try parseRoots(&it, w) };
        if (mem.eql(u8, arg, "shell")) return .{ .shell = try parseShell(&it, w) };

        if (mem.eql(u8, arg, "search")) return .{ .search = try parseSearch(&it, w, arena) };

        // defaulting to search, so we need to un-consume the arg
        it.prev();
        return .{ .search = try parseSearch(&it, w, arena) };
    }

    // default to search when no args are passed
    return .{ .search = try parseSearch(&it, w, arena) };
}

fn parseSearch(it: *Iter, w: *Io.Writer, arena: Allocator) CmdError!SearchOpts {
    var opts: SearchOpts = .{
        .query = null,
        .preview = null,
        .max_depth = null,
        .strategy = null,
        .action = null,
        .match = null,
        .roots = null,
        .markers = null,
        .continue_on_marker = null,
        .fullscreen = null,
    };

    var roots: std.ArrayList([]const u8) = .empty;
    var markers: std.ArrayList([]const u8) = .empty;

    var parsing_args = true;
    while (it.next()) |arg| {
        if (parsing_args) {
            if (mem.eql(u8, arg, "--")) {
                parsing_args = false;
                continue;
            }
            if (eqlAny(arg, &.{ "help", "--help", "-h" })) return CmdError.Help;

            if (try getNamedArg(w, it, arg, &.{ "--max-depth", "-d" })) |named| {
                opts.max_depth = std.fmt.parseInt(usize, named, 0) catch
                    return usageError(w, "invalid max-depth value: {q}", .{named});
                continue;
            }

            if (try getNamedArg(w, it, arg, &.{ "--preview", "-p" })) |named| {
                opts.preview = named;
                continue;
            }

            if (mem.eql(u8, arg, "--no-preview")) {
                opts.preview = "";
                continue;
            }

            if (eqlAny(arg, &.{ "--continue", "-c" })) {
                opts.continue_on_marker = true;
                continue;
            }

            if (mem.eql(u8, arg, "--no-continue")) {
                opts.continue_on_marker = false;
                continue;
            }

            if (eqlAny(arg, &.{ "--fullscreen", "-f" })) {
                opts.fullscreen = true;
                continue;
            }

            if (mem.eql(u8, arg, "--no-fullscreen")) {
                opts.fullscreen = false;
                continue;
            }

            if (try getNamedArg(w, it, arg, &.{ "--root", "-r" })) |named| {
                try roots.append(arena, named);
                continue;
            }

            if (try getNamedArg(w, it, arg, &.{ "--marker", "-m" })) |named| {
                try markers.append(arena, named);
                continue;
            }

            if (try getNamedArg(w, it, arg, &.{ "--strategy", "-s" })) |named| {
                opts.strategy = std.meta.stringToEnum(SearchStrategy, named) orelse
                    return usageError(w, "invalid strategy value: {q}", .{named});
                continue;
            }

            if (try getNamedArg(w, it, arg, &.{ "--action", "-a" })) |named| {
                opts.action = std.meta.stringToEnum(Action, named) orelse
                    return usageError(w, "invalid action value: {q}", .{named});
                continue;
            }

            if (try getNamedArg(w, it, arg, &.{"--match"})) |named| {
                opts.match = std.meta.stringToEnum(MatchMode, named) orelse
                    return usageError(w, "invalid match value: {q}", .{named});
                continue;
            }

            if (mem.startsWith(u8, arg, "-")) {
                if (mem.startsWith(u8, arg, "--")) {
                    if (std.meta.stringToEnum(SearchStrategy, arg[2..])) |strategy| {
                        opts.strategy = strategy;
                        continue;
                    }
                    if (std.meta.stringToEnum(Action, arg[2..])) |action| {
                        opts.action = action;
                        continue;
                    }
                }
                return usageError(w, "invalid flag: {q}", .{arg});
            }
        }
        opts.query = arg;
    }

    if (roots.items.len > 0) opts.roots = roots.items;
    if (markers.items.len > 0) opts.markers = markers.items;

    return opts;
}

fn parseEnv(it: *Iter, w: *Io.Writer) CmdError!EnvOpts {
    var opts: EnvOpts = .{
        .config_display = null,
    };

    while (it.next()) |arg| {
        if (eqlAny(arg, &.{ "help", "--help", "-h" })) return CmdError.Help;

        if (try getNamedArg(w, it, arg, &.{ "--config", "-c" })) |named| {
            opts.config_display = std.meta.stringToEnum(ConfigDisplay, named) orelse
                return usageError(w, "invalid config display: {q}", .{named});
            continue;
        }

        if (mem.startsWith(u8, arg, "--")) {
            if (std.meta.stringToEnum(ConfigDisplay, arg[2..])) |display| {
                opts.config_display = display;
                continue;
            }
        }

        return usageError(w, "invalid option: {q}", .{arg});
    }

    return opts;
}

fn parseEdit(it: *Iter, w: *Io.Writer) CmdError!EditOpts {
    var opts: EditOpts = .{
        .mode = null,
        .editor = null,
    };

    while (it.next()) |arg| {
        if (eqlAny(arg, &.{ "help", "--help", "-h" })) return CmdError.Help;

        if (try getNamedArg(w, it, arg, &.{ "--mode", "-m" })) |named| {
            opts.mode = std.meta.stringToEnum(EditMode, named) orelse
                return usageError(w, "invalid edit mode: {q}", .{named});
            continue;
        }

        if (try getNamedArg(w, it, arg, &.{ "--editor", "-e" })) |named| {
            opts.editor = named;
            continue;
        }

        if (mem.startsWith(u8, arg, "--")) {
            if (std.meta.stringToEnum(EditMode, arg[2..])) |mode| {
                opts.mode = mode;
                continue;
            }
        }

        return usageError(w, "invalid option: {q}", .{arg});
    }

    return opts;
}

fn parseRoots(it: *Iter, w: *Io.Writer) CmdError!RootOpts {
    var opts: RootOpts = .{
        .action = null,
        .paths = null,
        .clear = null,
    };

    var parsing_flags = true;
    while (it.next()) |arg| {
        if (parsing_flags) {
            if (mem.eql(u8, arg, "--")) {
                parsing_flags = false;
                continue;
            }
            if (eqlAny(arg, &.{ "help", "--help", "-h" })) return CmdError.Help;

            if (eqlAny(arg, &.{ "--add", "-a" })) {
                opts.action = .add;
                continue;
            }
            if (eqlAny(arg, &.{ "--remove", "-r" })) {
                opts.action = .remove;
                continue;
            }
            if (eqlAny(arg, &.{ "--clear", "-c" })) {
                opts.clear = true;
                continue;
            }
            if (mem.eql(u8, arg, "--no-clear")) {
                opts.clear = false;
                continue;
            }
            if (mem.startsWith(u8, arg, "-")) return usageError(w, "invalid flag: {q}", .{arg});
        }

        // get the index of the argument and slice until the end
        it.prev();
        opts.paths = it.slice[it.idx..];
        break;
    }

    return opts;
}

fn parseShell(it: *Iter, w: *Io.Writer) CmdError!ShellOpts {
    var opts: ShellOpts = .{
        .shell = null,
        .csd_name = null,
        .csd_flags = null,
    };

    while (it.next()) |arg| {
        if (eqlAny(arg, &.{ "help", "--help", "-h" })) return CmdError.Help;

        if (try getNamedArg(w, it, arg, &.{"--csd"})) |named| {
            opts.csd_name = named;
            continue;
        }

        if (try getNamedArg(w, it, arg, &.{"--csd-flags"})) |named| {
            opts.csd_flags = named;
            continue;
        }

        if (mem.startsWith(u8, arg, "-")) return usageError(w, "invalid flag: {q}", .{arg});

        opts.shell = std.meta.stringToEnum(Shell, arg) orelse
            return usageError(w, "unsupported shell: {q}", .{arg});
    }

    return opts;
}

fn eqlAny(needle: []const u8, haystack: []const []const u8) bool {
    for (haystack) |elem| if (mem.eql(u8, needle, elem)) return true;
    return false;
}

fn usageError(w: *Io.Writer, comptime fmt: []const u8, args: anytype) CmdError {
    w.print("error: " ++ fmt ++ "\n", args) catch {};
    w.flush() catch {};
    return CmdError.Usage;
}

/// if `arg` matches any of the `flags`, gets a named arg, either from the
/// argument itself (`--foo=bar`) or from the iterator (`--foo bar`)
///
/// if no flag matches, `null` is returned
///
/// if any flag matches and no argument is provided, prints explanation and
/// returns `error.UsageError` and reports it to `w`
fn getNamedArg(w: *Io.Writer, it: *Iter, arg: []const u8, flags: []const []const u8) CmdError!?[]const u8 {
    assert(flags.len > 0);

    for (flags) |flag| {
        if (!mem.startsWith(u8, arg, flag)) continue;

        // exact flag, requires arg
        if (arg.len == flag.len) return it.next() orelse
            return usageError(w, "flag {q} requires an argument", .{flag});

        // no match
        if (arg[flag.len] != '=') continue;

        const named_arg = arg[flag.len + 1 ..];

        // no arg after =
        if (named_arg.len == 0)
            return usageError(w, "flag {q} requires an argument", .{flag});

        return named_arg;
    }

    // no flag match
    return null;
}

const Iter = struct {
    slice: []const []const u8,
    idx: usize,

    fn init(slice: []const []const u8) Iter {
        return .{ .idx = 0, .slice = slice };
    }

    fn next(self: *Iter) ?[]const u8 {
        if (self.idx >= self.slice.len) return null;
        const elem = self.slice[self.idx];
        self.idx += 1;
        return elem;
    }

    fn prev(self: *Iter) void {
        if (self.idx > 0) self.idx -= 1;
    }
};

fn printVersion(ctx: Ctx) !void {
    options.cs_version.format(ctx.stdoutW()) catch return ctx.stdoutErr();
    if (try ctx.stdout.file.isTty(ctx.io))
        ctx.stdoutW().writeByte('\n') catch return ctx.stdoutErr();
    try ctx.stdout.flush();
}

fn search(ctx: Ctx, opts: SearchOpts) !void {
    const arena = ctx.arena;
    const io = ctx.io;

    const config_with_roots = try cfg.readConfigWithRoots(io, arena, ctx.environ_map, ctx.stderrW());
    const config = cfg.normalizeConfig(config_with_roots.config);

    const action = opts.action orelse config.action;
    const roots = if (opts.roots) |cli_roots| try resolveRoots(ctx, cli_roots) else config_with_roots.roots;
    const markers = opts.markers orelse config.markers;
    const preview = opts.preview orelse config.preview;
    const query = opts.query orelse "";
    const max_depth = opts.max_depth orelse config.max_depth;
    const continue_on_marker = opts.continue_on_marker orelse config.continue_on_marker;
    const match_mode = opts.match orelse config.match;
    const fullscreen = opts.fullscreen orelse config.fullscreen;

    const walk_opts: WalkOpts = .{
        .query = query,
        .roots = roots,
        .markers = markers,
        .continue_on_marker = continue_on_marker,
        .max_depth = max_depth,
        .match = match_mode,
        .fullscreen = fullscreen,
    };

    if (action == .list) {
        const projects = searchProjects(io, arena, walk_opts, .stderr, null) catch |err| switch (err) {
            error.NoProjectsFound => try ctx.exit("no projects found", .{}),
            else => |e| return e,
        };
        for (projects) |project| {
            ctx.stdoutW().writeAll(project) catch return ctx.stdoutErr();
            ctx.stdoutW().writeByte('\n') catch return ctx.stdoutErr();
        }
        try ctx.stdout.flush();
        return;
    }

    // needed for concurrent so that we don't print to screen while fzf is running
    var walk_reporter: Io.Writer.Allocating = .init(arena);

    const strategy = opts.strategy orelse config.strategy;
    const force_match = match_mode == .force and query.len > 0;

    const selection_err_union = if (force_match)
        searchForceMatch(ctx, walk_opts) catch |err| switch (err) {
            error.NoMatch => try ctx.exit("no exact match found for query {q}", .{walk_opts.query}),
            error.NoProjectsFound => try ctx.exit("no projects found", .{}),
            else => |e| return e,
        }
    else switch (strategy) {
        .concurrent => searchConcurrent(ctx, walk_opts, preview, &walk_reporter.writer),
        .blocking => searchBlocking(ctx, walk_opts, preview),
    };

    try ctx.report(walk_reporter.written());

    const selection = (selection_err_union catch |err|
        switch (err) {
            error.NoProjectsFound => try ctx.exit("no projects found", .{}),
            error.FzfNotFound => try ctx.exit("fzf binary not found in path", .{}),
            else => |e| return e,
        }) orelse return;

    switch (action) {
        .list => unreachable, // handled manually above
        .print => {
            ctx.stdoutW().writeAll(selection) catch return ctx.stdoutErr();
            if (try ctx.stdout.file.isTty(io))
                ctx.stdoutW().writeByte('\n') catch return ctx.stdoutErr();
            try ctx.stdout.flush();
        },
        inline .session, .window => |a| {
            if (is_windows) try ctx.exit("tmux is not supported on windows", .{});

            const tmux_action = @field(tmux.Action, @tagName(a));
            const err = tmux.handleTmux(
                arena,
                io,
                ctx.environ_map,
                ctx.stderrW(),
                tmux_action,
                selection,
            );
            switch (err) {
                error.TmuxNotFound => try ctx.exit("tmux binary not found in path", .{}),
                else => return err,
            }
        },
    }
}

fn resolveRoots(ctx: Ctx, cli_roots: []const []const u8) ![]const []const u8 {
    const io = ctx.io;
    const arena = ctx.arena;

    if (cli_roots.len == 0) return &.{};

    const roots = try arena.alloc([]const u8, cli_roots.len);
    const cwd = try process.currentPathAlloc(io, arena);

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(arena);
    for (cli_roots, roots) |c, *r| {
        defer buf.clearRetainingCapacity();
        try Io.Dir.path.resolveAppend(arena, &buf, &.{ cwd, c });
        r.* = try arena.dupe(u8, buf.items);
    }

    return roots;
}

const SearchMatchError = WalkError || error{NoMatch};

fn searchForceMatch(ctx: Ctx, opts: WalkOpts) SearchMatchError![]const u8 {
    const arena = ctx.arena;
    const io = ctx.io;

    assert(opts.query.len > 0);

    const projects = try searchProjects(io, arena, opts, .stderr, null);
    return matchProject(opts.query, projects) orelse error.NoMatch;
}

fn searchBlocking(ctx: Ctx, opts: WalkOpts, preview: []const u8) !?[]const u8 {
    const arena = ctx.arena;
    const io = ctx.io;

    const projects = try searchProjects(io, arena, opts, .stderr, null);

    if (opts.match != .ignore) {
        if (matchProject(opts.query, projects)) |match| return match;
    }

    var fzf_proc: FzfProc = undefined;
    try fzf_proc.init(io, preview, opts.query, opts.fullscreen);
    defer fzf_proc.deinit(io);

    for (projects) |project| {
        fzf_proc.stdin.interface.writeAll(project) catch return fzf_proc.stdin.err.?;
        fzf_proc.stdin.interface.writeByte('\n') catch return fzf_proc.stdin.err.?;
    }
    try fzf_proc.stdin.flush();
    fzf_proc.stdin.file.close(io);

    return extractFzfSelection(io, arena, &fzf_proc.proc, &fzf_proc.stdout);
}

const SearchError = WalkError || FzfSpawnError || FzfExtractError || Io.ConcurrentError;

fn ReturnType(comptime function: anytype) type {
    return @typeInfo(@TypeOf(function)).@"fn".return_type.?;
}

fn searchConcurrent(ctx: Ctx, opts: WalkOpts, preview: []const u8, reporter: *Io.Writer) SearchError!?[]const u8 {
    const arena = ctx.arena;
    const io = ctx.io;

    var fzf_proc: FzfProc = undefined;
    try fzf_proc.init(io, preview, opts.query, opts.fullscreen);
    defer fzf_proc.deinit(io);

    var queue_buf: [10][]const u8 = undefined;
    var project_queue: Io.Queue([]const u8) = .init(&queue_buf);

    const U = union(enum) {
        walk: ReturnType(walkAndMatch),
        extract: ReturnType(extractFzfSelection),
    };

    var select_buf: [std.meta.fieldNames(U).len]U = undefined;
    var select: Io.Select(U) = .init(io, &select_buf);
    defer select.cancelDiscard();

    var feed_future = try io.concurrent(feedToFzf, .{ io, &project_queue, &fzf_proc.stdin });
    defer feed_future.cancel(io);

    try select.concurrent(.walk, walkAndMatch, .{ io, arena, opts, reporter, &project_queue });
    try select.concurrent(.extract, extractFzfSelection, .{ io, arena, &fzf_proc.proc, &fzf_proc.stdout });

    switch (try select.await()) {
        .walk => |walk_match| {
            const match = try walk_match;
            if (match) |m| return m;
            // fallback to fzf selection if no project matches exactly
            const fzf_selection = try select.await();
            return fzf_selection.extract;
        },
        .extract => |extracted| return try extracted,
    }
}

const WalkOpts = struct {
    query: []const u8,
    roots: []const []const u8,
    markers: []const []const u8,
    continue_on_marker: bool,
    max_depth: usize,
    match: MatchMode,
    fullscreen: bool,
};

const WalkError = error{NoProjectsFound} || walk.SearchError;

fn walkAndMatch(
    io: Io,
    arena: Allocator,
    opts: WalkOpts,
    reporter: *Io.Writer,
    project_queue: ?*Io.Queue([]const u8),
) WalkError!?[]const u8 {
    const projects = try searchProjects(io, arena, opts, .fromWriter(reporter), project_queue);
    if (opts.match == .ignore) return null;
    return matchProject(opts.query, projects);
}

fn searchProjects(
    io: Io,
    arena: Allocator,
    opts: WalkOpts,
    reporter: walk.Reporter,
    project_queue: ?*Io.Queue([]const u8),
) WalkError![]const []const u8 {
    const project_set = try walk.searchProjects(arena, io, opts.roots, .{
        .reporter = reporter,
        .queue = project_queue,
        .project_markers = opts.markers,
        .continue_on_marker = opts.continue_on_marker,
        .max_depth = @intCast(opts.max_depth),
    });
    if (project_set.count() == 0) return error.NoProjectsFound;
    return project_set.keys();
}

fn matchProject(query: []const u8, project_paths: []const []const u8) ?[]const u8 {
    if (query.len == 0) return null;

    var match: ?[]const u8 = null;

    for (project_paths) |path| {
        if (std.mem.eql(u8, Io.Dir.path.basename(path), query)) {
            if (match != null) return null;
            match = path;
        }
    }

    return match;
}

test matchProject {
    try std.testing.expectEqualStrings("/foo/bar/abc", matchProject("abc", &.{
        "/foo/bar/123",
        "/foo/bar/abc",
        "/bar/bar/bar",
    }).?);

    try std.testing.expectEqualStrings("/foo/bar/abc", matchProject("abc", &.{"/foo/bar/abc"}).?);

    try std.testing.expectEqual(null, matchProject("abc", &.{
        "/foo/bar/123",
        "/foo/bar/baz",
        "/bar/bar/bar",
    }));

    try std.testing.expectEqual(null, matchProject("abc", &.{
        "/foo/bar/123",
        "/foo/bar/abc",
        "/bar/bar/bar",
        "/foo/baz/abc",
    }));

    try std.testing.expectEqual(null, matchProject("bar", &.{"/foo-bar"}));

    try std.testing.expectEqual(null, matchProject("", &.{"/foo/bar/123"}));
}

const FzfProc = struct {
    proc: process.Child,

    stdin: Io.File.Writer,
    stdout: Io.File.Reader,

    stdin_buf: [64]u8 = undefined,
    stdout_buf: [Io.Dir.max_path_bytes + 1]u8 = undefined,

    fn init(self: *FzfProc, io: Io, preview: []const u8, query: []const u8, fullscreen: bool) FzfSpawnError!void {
        const proc = try spawnFzf(io, preview, query, fullscreen);

        self.* = .{
            .proc = proc,
            .stdin = proc.stdin.?.writerStreaming(io, &self.stdin_buf),
            .stdout = proc.stdout.?.readerStreaming(io, &self.stdout_buf),
        };

        self.proc.stdin = null;
    }

    fn deinit(self: *FzfProc, io: Io) void {
        const pid = self.proc.id orelse return;
        defer self.proc.kill(io);
        if (is_windows) return;

        // let fzf restore the terminal state via graceful shutdown
        std.posix.kill(pid, .TERM) catch return;
        _ = self.proc.wait(io) catch return;
    }
};

const FzfSpawnError = error{FzfNotFound} || process.SpawnError;

fn spawnFzf(io: Io, preview: []const u8, query: []const u8, fullscreen: bool) !process.Child {
    const height = if (fullscreen) "100%" else "40%";
    return process.spawn(io, .{
        .argv = &.{
            "fzf",
            "--header=choose a project",
            "--reverse",
            "--scheme=path",
            "--height",
            height,
            "--preview-label=[ project files ]",
            "--preview",
            preview,
            "--query",
            query,
        },
        .stdin = .pipe,
        .stdout = .pipe,
    }) catch |err| switch (err) {
        error.FileNotFound => return error.FzfNotFound,
        else => |e| return e,
    };
}

fn feedToFzf(io: Io, project_queue: *Io.Queue([]const u8), fzf_stdin: *Io.File.Writer) void {
    defer fzf_stdin.file.close(io);
    while (true) {
        const project = project_queue.getOne(io) catch return;
        // if write fails, it's likely due to fzf exiting early
        fzf_stdin.interface.writeAll(project) catch return;
        fzf_stdin.interface.writeByte('\n') catch return;
        fzf_stdin.flush() catch return;
    }
}

const fzf_no_match_sc: u8 = 1;
const fzf_interrupt_sc: u8 = 130;

const FzfExtractError = error{FzfBadTermination} ||
    Allocator.Error || Io.File.Reader.Error || Io.Reader.DelimiterError || process.Child.WaitError;

fn extractFzfSelection(
    io: Io,
    gpa: Allocator,
    fzf_proc: *process.Child,
    fzf_stdout: *Io.File.Reader,
) FzfExtractError!?[]const u8 {
    const selection = fzf_stdout.interface.takeDelimiterExclusive('\n') catch |err| switch (err) {
        error.EndOfStream => null,
        error.ReadFailed => return fzf_stdout.err.?,
        else => |e| return e,
    };

    return switch (try fzf_proc.wait(io)) {
        .exited => |code| switch (code) {
            0 => try gpa.dupe(u8, selection orelse return null),
            fzf_no_match_sc, fzf_interrupt_sc => null,
            else => error.FzfBadTermination,
        },
        else => error.FzfBadTermination,
    };
}

fn printEnv(ctx: Ctx, opts: EnvOpts) !void {
    const io = ctx.io;
    const arena = ctx.arena;

    const config_with_roots = try cfg.readConfigWithRoots(io, arena, ctx.environ_map, ctx.stderrW());

    const json_opts: std.json.Stringify.Options = .{
        .emit_null_optional_fields = false,
        .whitespace = .indent_2,
    };

    const config_display = opts.config_display orelse .partial;

    switch (config_display) {
        inline else => |display| {
            const env: Env(display) = .init(config_with_roots, ctx.environ_map);
            std.json.Stringify.value(env, json_opts, ctx.stdoutW()) catch return ctx.stdoutErr();
        },
    }
    ctx.stdoutW().writeByte('\n') catch return ctx.stdoutErr();

    try ctx.stdout.flush();
}

fn Env(comptime config_display: ConfigDisplay) type {
    const ConfigType = switch (config_display) {
        .partial => cfg.PartialConfig,
        .full => cfg.Config,
    };

    return struct {
        env: std.enums.EnumFieldStruct(cfg.Env, []const u8, null),
        config: ConfigType,
        roots: []const []const u8,

        fn init(config_with_roots: cfg.ConfigWithRoots, environ_map: *const process.Environ.Map) @This() {
            const config = switch (config_display) {
                .partial => config_with_roots.config,
                .full => cfg.normalizeConfig(config_with_roots.config),
            };
            return .{
                .env = .{
                    .CS_CONFIG_PATH = config_with_roots.path,
                    .CS_EDITOR = getCsEditor(environ_map) orelse "",
                },
                .config = config,
                .roots = config_with_roots.roots,
            };
        }
    };
}

fn getEnv(environ_map: *const process.Environ.Map, key: []const u8) ?[]const u8 {
    if (environ_map.get(key)) |value| {
        if (value.len == 0) return null;
        return value;
    }
    return null;
}

fn getCsEditor(environ_map: *const process.Environ.Map) ?[]const u8 {
    return cfg.Env.CS_EDITOR.get(environ_map) orelse
        getEnv(environ_map, "VISUAL") orelse
        getEnv(environ_map, "EDITOR");
}

fn editConfig(ctx: Ctx, opts: EditOpts) !void {
    const io = ctx.io;
    const arena = ctx.arena;

    const config_dir_path = try cfg.configDirPath(arena, ctx.environ_map);
    var config_dir = try Io.Dir.cwd().createDirPathOpen(io, config_dir_path, .{});
    defer config_dir.close(io);

    try writeFileIfNotExists(io, config_dir, cfg.config_filename, "{}");
    try writeFileIfNotExists(io, config_dir, cfg.roots_filename, "[]");

    const config = try cfg.readConfigFromDir(io, arena, config_dir, ctx.stderrW());

    const editor = opts.editor orelse
        getCsEditor(ctx.environ_map) orelse
        try ctx.exit(
            "no editor found. either configure the CS_EDITOR, EDITOR or VISUAL environment variables, or use the --editor flag",
            .{},
        );

    const mode = opts.mode orelse config.edit_mode;

    const filepath = switch (mode) {
        .config => try Io.Dir.path.join(arena, &.{ config_dir_path, cfg.config_filename }),
        .roots => try Io.Dir.path.join(arena, &.{ config_dir_path, cfg.roots_filename }),
        .dir => config_dir_path,
    };

    var proc = process.spawn(io, .{
        .argv = &.{ editor, filepath },
    }) catch |err| switch (err) {
        error.FileNotFound => try ctx.exit("editor {q} not found in path", .{editor}),
        else => |e| return e,
    };
    defer proc.kill(io);

    const term = try proc.wait(io);
    if (term.eql(.success)) return;

    const stderr = ctx.stderrW();
    stderr.print("bad termination while editing: {s} ", .{editor}) catch
        return ctx.stderrErr();
    term.format(stderr) catch return ctx.stderrErr();
    stderr.writeByte('\n') catch return ctx.stderrErr();
    try ctx.stderr.flush();
}

fn writeFileIfNotExists(
    io: Io,
    dir: Io.Dir,
    filename: []const u8,
    default_data: []const u8,
) !void {
    dir.writeFile(io, .{
        .sub_path = filename,
        .data = default_data,
        .flags = .{
            .truncate = false,
            .exclusive = true,
        },
    }) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => |e| return e,
    };
}

const StringSet = std.array_hash_map.String(void);

fn updateRoots(ctx: Ctx, opts: RootOpts) !void {
    const io = ctx.io;
    const arena = ctx.arena;

    const action = opts.action orelse .add;
    const paths = opts.paths orelse &.{};
    const clear = opts.clear orelse false;

    const config_dir_path = try cfg.configDirPath(arena, ctx.environ_map);
    var config_dir = try Io.Dir.cwd().createDirPathOpen(io, config_dir_path, .{});
    defer config_dir.close(io);

    switch (action) {
        .add => try addRoots(ctx, config_dir, paths, clear),
        .remove => try removeRoots(ctx, config_dir, paths, clear),
    }
}

fn addRoots(ctx: Ctx, config_dir: Io.Dir, paths: []const []const u8, clear: bool) !void {
    const io = ctx.io;
    const arena = ctx.arena;

    if (paths.len == 0) try ctx.exit("must provide paths to add", .{});

    const roots = switch (clear) {
        true => &.{},
        false => try cfg.readRootsFromDir(io, arena, config_dir, ctx.stderrW()),
    };

    const cwd = try process.currentPathAlloc(io, arena);
    var roots_set: StringSet = try .init(arena, roots, &.{});

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(arena);
    for (paths) |path| {
        defer buf.clearRetainingCapacity();
        try Io.Dir.path.resolveAppend(arena, &buf, &.{ cwd, path });
        const resolved = try arena.dupe(u8, buf.items);

        const gop = try roots_set.getOrPut(arena, resolved);
        if (gop.found_existing) try ctx.reportf("path {s} already exists", .{resolved});
    }

    try writeRoots(io, config_dir, roots_set.keys());
}

fn removeRoots(ctx: Ctx, config_dir: Io.Dir, paths: []const []const u8, clear: bool) !void {
    const io = ctx.io;
    const arena = ctx.arena;

    if (clear) {
        if (paths.len != 0) try ctx.exit("when using the --clear flag, no paths must be provided", .{});

        try config_dir.writeFile(io, .{
            .sub_path = cfg.roots_filename,
            .data = "[]",
            .flags = .{},
        });
        return;
    }

    if (paths.len == 0) try ctx.exit("must provide paths to remove", .{});

    const roots = try cfg.readRootsFromDir(io, arena, config_dir, ctx.stderrW());

    const cwd = try process.currentPathAlloc(io, arena);
    var roots_set: StringSet = try .init(arena, roots, &.{});

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(arena);
    for (paths) |path| {
        defer buf.clearRetainingCapacity();
        try Io.Dir.path.resolveAppend(arena, &buf, &.{ cwd, path });
        const resolved = try arena.dupe(u8, buf.items);

        const existed = roots_set.orderedRemove(resolved);
        if (!existed) try ctx.reportf("path {s} didn't exist", .{resolved});
    }

    try writeRoots(io, config_dir, roots_set.keys());
}

fn writeRoots(io: Io, config_dir: Io.Dir, roots: []const []const u8) !void {
    var root_file = try config_dir.createFile(io, cfg.roots_filename, .{});
    defer root_file.close(io);

    var root_buf: [512]u8 = undefined;
    var root_writer = root_file.writer(io, &root_buf);
    std.json.Stringify.value(roots, .{ .whitespace = .indent_2 }, &root_writer.interface) catch
        return root_writer.err.?;
    try root_writer.flush();
}

fn handleShell(ctx: Ctx, opts: ShellOpts) !void {
    const shell = opts.shell orelse
        determineShell(ctx.environ_map) orelse
        try ctx.exit("could not determine shell. provide one after the 'shell' subcommand", .{});

    const csd_name = opts.csd_name orelse "csd";
    const search_flags = opts.csd_flags orelse "";

    switch (shell) {
        inline else => |s| {
            const template = switch (s) {
                .bash, .zsh => @embedFile("templates/csd-bash-zsh.template"),
                .fish => @embedFile("templates/csd-fish.template"),
                .nu => @embedFile("templates/csd-nu.template"),
            };

            ctx.stdoutW().print(template, .{ csd_name, search_flags }) catch return ctx.stdoutErr();
        },
    }

    try ctx.stdout.flush();
}

fn determineShell(environ_map: *const process.Environ.Map) ?Shell {
    if (environ_map.get("SHELL")) |shell_path| {
        const env_shell = Io.Dir.path.basename(shell_path);
        return std.meta.stringToEnum(Shell, env_shell);
    }
    return null;
}

test {
    std.testing.refAllDecls(@This());
}
