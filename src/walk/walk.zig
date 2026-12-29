const std = @import("std");
const fs = std.fs;
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ArrayList = std.ArrayList;
const Writer = Io.Writer;
const assert = std.safety.assert;

const log = std.log.scoped(.cs);

/// hash set of null terminated slices (`[:0]const u8`)
/// based off of std.array_hash_map.String(void);
pub const StringSet = std.array_hash_map.Custom([:0]const u8, void, std.array_hash_map.StringContext, true);

pub const default_project_markers: []const []const u8 = &.{ ".git", ".jj" };
pub const default_max_depth = 5;
pub const default_continue_on_marker = false;

pub const SearchError = error{NoRootPaths} || Io.File.OpenError || Allocator.Error || Io.Cancelable;

pub const SearchOpts = struct {
    /// optional reporter to
    reporter: Reporter = .none,
    /// max depth for searching for projects
    max_depth: isize = default_max_depth,
    /// marker to identify if a project exists
    project_markers: []const []const u8 = default_project_markers,
    /// stop iterating a dir as soon as there is a marker is found
    continue_on_marker: bool = default_continue_on_marker,
};

/// reporter strategy
pub const Reporter = union(enum) {
    /// report to a writer
    writer: *Writer,
    /// report to stderr
    stderr,
    /// don't report
    none,

    pub fn fromWriter(w: *Writer) Reporter {
        return .{ .writer = w };
    }

    pub fn report(self: Reporter, comptime fmt: []const u8, args: anytype) void {
        switch (self) {
            .writer => |w| {
                const format = comptime "warning: " ++ std.mem.trimEnd(u8, fmt, "\n") ++ "\n";
                w.print(format, args) catch {};
                w.flush() catch {};
            },
            .stderr => log.warn(fmt, args),
            .none => {},
        }
    }
};

const Context = struct {
    io: Io,
    gpa: Allocator,

    projects: *StringSet,
    queue: ?*Io.Queue([]const u8),

    /// the path stack never owns the strings
    path_stack: ArrayList([]const u8) = .empty,
    to_check_stack: ArrayList([]const u8) = .empty,

    // config
    max_depth: usize,
    project_markers: []const []const u8,
    continue_on_marker: bool,
    reporter: Reporter,

    fn init(
        io: Io,
        gpa: Allocator,
        projects: *StringSet,
        queue: ?*Io.Queue([]const u8),
        opts: SearchOpts,
    ) Context {
        return .{
            .io = io,
            .gpa = gpa,
            .projects = projects,
            .queue = queue,
            .max_depth = if (opts.max_depth < 0) default_max_depth else @intCast(opts.max_depth),
            .project_markers = if (opts.project_markers.len == 0) default_project_markers else opts.project_markers,
            .continue_on_marker = opts.continue_on_marker,
            .reporter = opts.reporter,
        };
    }

    fn changeRoot(self: *Context, root_path: []const u8) !void {
        const gpa = self.gpa;

        // items in this stack are never owned
        self.path_stack.clearRetainingCapacity();

        for (self.to_check_stack.items) |field| {
            gpa.free(field);
        }
        self.to_check_stack.clearRetainingCapacity();

        try self.path_stack.append(gpa, root_path);
    }

    fn popToCheck(self: *Context, items_to_pop: usize) void {
        for (0..items_to_pop) |_| {
            const field = self.to_check_stack.pop() orelse return;
            self.gpa.free(field);
        }
    }

    fn deinit(self: *Context) void {
        const gpa = self.gpa;

        // items in this stack are never owned
        self.path_stack.deinit(gpa);

        for (self.to_check_stack.items) |field| {
            gpa.free(field);
        }
        self.to_check_stack.deinit(gpa);
    }
};

/// frees the projects by freeing the keys and de-initing the backing map
pub fn freeProjects(gpa: Allocator, projects: *StringSet) void {
    for (projects.keys()) |proj| {
        gpa.free(proj);
    }
    projects.deinit(gpa);
}

/// search for projects and return their full path as a set.
/// if no arena is used, caller must free the return object. check `freeProjects`
pub fn searchProjects(
    io: Io,
    gpa: Allocator,
    root_paths: []const []const u8,
    opts: SearchOpts,
) SearchError!StringSet {
    var projects: StringSet = .empty;
    errdefer freeProjects(gpa, &projects);

    try searchProjectsInto(io, gpa, root_paths, &projects, null, opts);

    return projects;
}

/// search for projects and insert their full paths into `projects`.
/// the caller owns all inserted paths, including on error.
/// if provided, `queue` receives borrowed paths as they are discovered
/// and is closed when the search returns.
/// for a simpler api, check `searchProjects`
pub fn searchProjectsInto(
    io: Io,
    gpa: Allocator,
    root_paths: []const []const u8,
    projects: *StringSet,
    queue: ?*Io.Queue([]const u8),
    opts: SearchOpts,
) SearchError!void {
    defer if (queue) |q| q.close(io);

    if (root_paths.len == 0) return SearchError.NoRootPaths;

    var ctx: Context = .init(io, gpa, projects, queue, opts);
    defer ctx.deinit();

    for (root_paths) |root_path| {
        var root_dir = Io.Dir.openDirAbsolute(io, root_path, .{ .iterate = true }) catch |err| switch (err) {
            error.Canceled => |e| return e,
            error.FileNotFound => {
                ctx.reporter.report("root {s} not found, skipping", .{root_path});
                continue;
            },
            else => |e| {
                ctx.reporter.report("error opening root {s} ({t}), skipping", .{ root_path, e });
                continue;
            },
        };
        defer root_dir.close(io);

        try ctx.changeRoot(root_path);
        try searchDir(&ctx, root_dir, 0);
    }
}

fn safeDirIterNext(io: Io, iter: *Io.Dir.Iterator) !?Io.Dir.Entry {
    return iter.next(io) catch |err| switch (err) {
        error.Canceled => |e| e,
        else => null,
    };
}

fn searchDir(ctx: *Context, dir: Io.Dir, depth: usize) SearchError!void {
    const gpa = ctx.gpa;
    const io = ctx.io;

    try io.checkCancel();

    if (depth > ctx.max_depth) return;

    const to_check_start_idx = ctx.to_check_stack.items.len;

    var iter = dir.iterate();
    while (try safeDirIterNext(io, &iter)) |inner| {
        if (anyEql(ctx.project_markers, inner.name)) {
            const path_name = try Io.Dir.path.joinZ(gpa, ctx.path_stack.items);

            const gop = ctx.projects.getOrPut(gpa, path_name) catch |err| {
                gpa.free(path_name);
                return err;
            };

            if (gop.found_existing) {
                // a key was already allocated, this one needs to be freed
                gpa.free(path_name);
            } else {
                if (ctx.queue) |queue| queue.putOne(io, path_name) catch |err| switch (err) {
                    error.Canceled => |e| return e,
                    error.Closed => {},
                };
            }

            if (!ctx.continue_on_marker) {
                ctx.popToCheck(ctx.to_check_stack.items.len - to_check_start_idx);
                return;
            }
        }

        if (inner.kind != .directory) continue;

        const dir_name = try gpa.dupe(u8, inner.name);
        errdefer gpa.free(dir_name);

        try ctx.to_check_stack.append(gpa, dir_name);
    }

    const end_idx = ctx.to_check_stack.items.len;
    defer ctx.popToCheck(end_idx - to_check_start_idx);

    for (to_check_start_idx..end_idx) |idx| {
        const to_check = ctx.to_check_stack.items[idx];

        try ctx.path_stack.append(gpa, to_check);
        defer _ = ctx.path_stack.pop();

        var dir_to_check = dir.openDir(io, to_check, .{ .iterate = true }) catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => {
                ctx.reporter.report(
                    "error opening {f} ({t}), skipping",
                    .{ Io.Dir.path.fmtJoin(ctx.path_stack.items), err },
                );
                continue;
            },
        };
        defer dir_to_check.close(io);

        try searchDir(ctx, dir_to_check, depth + 1);
    }
}

fn anyEql(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |str| {
        if (std.mem.eql(u8, str, needle)) return true;
    }
    return false;
}

test "searchProjects returns correct projects" {
    const gpa = testing.allocator;

    var tmp_dir_state = testing.tmpDir(.{});
    defer tmp_dir_state.cleanup();

    const tmp_dir = tmp_dir_state.dir;

    const base_path = try tmp_dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(base_path);

    try test_mountNestedTree(tmp_dir);

    try test_assertProjects(
        gpa,
        gpa,
        false,
        &.{
            &.{base_path},
        },
        &.{
            &.{ base_path, "root-1", "nest-1-1", "proj-1-1-1" },
            &.{ base_path, "root-1", "proj-1-1" },
            &.{ base_path, "root-1", "proj-1-2" },
            &.{ base_path, "root-2", "proj-2-1" },
            &.{ base_path, "root-3" },
        },
    );

    try test_assertProjects(
        gpa,
        gpa,
        true,
        &.{
            &.{base_path},
        },
        &.{
            &.{ base_path, "root-1", "nest-1-1", "proj-1-1-1" },
            &.{ base_path, "root-1", "proj-1-1" },
            &.{ base_path, "root-1", "proj-1-2" },
            &.{ base_path, "root-2", "proj-2-1" },
            &.{ base_path, "root-3" },
            &.{ base_path, "root-3", "ziglab" },
        },
    );

    try test_assertProjects(
        gpa,
        gpa,
        false,
        &.{
            &.{base_path},
            &.{ base_path, "root-1" },
            &.{ base_path, "root-2" },
            &.{ base_path, "root-3" },
        },
        &.{
            &.{ base_path, "root-1", "nest-1-1", "proj-1-1-1" },
            &.{ base_path, "root-1", "proj-1-1" },
            &.{ base_path, "root-1", "proj-1-2" },
            &.{ base_path, "root-2", "proj-2-1" },
            &.{ base_path, "root-3" },
        },
    );

    try test_assertProjects(
        gpa,
        gpa,
        false,
        &.{
            &.{ base_path, "root-1" },
        },
        &.{
            &.{ base_path, "root-1", "nest-1-1", "proj-1-1-1" },
            &.{ base_path, "root-1", "proj-1-1" },
            &.{ base_path, "root-1", "proj-1-2" },
        },
    );

    try test_assertProjects(
        gpa,
        gpa,
        false,
        &.{
            &.{ base_path, "root-2" },
            &.{ base_path, "root-3" },
            &.{ base_path, "root-4" },
        },
        &.{
            &.{ base_path, "root-2", "proj-2-1" },
            &.{ base_path, "root-3" },
        },
    );

    try test_assertProjects(
        gpa,
        gpa,
        false,
        &.{
            &.{ base_path, "root-4" },
        },
        &.{},
    );

    try test_assertProjects(
        gpa,
        gpa,
        false,
        &.{
            &.{ base_path, "root-2" },
            &.{ base_path, "root-2" },
        },
        &.{
            &.{ base_path, "root-2", "proj-2-1" },
        },
    );
}

test "searchProjects works with stop_on_marker == false" {
    const gpa = testing.allocator;

    var tmp_dir_state = testing.tmpDir(.{});
    defer tmp_dir_state.cleanup();

    const tmp_dir = tmp_dir_state.dir;

    const base_path = try tmp_dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(base_path);

    try test_mountTreeNestedMarkers(tmp_dir);

    try test_assertProjects(
        gpa,
        gpa,
        true,
        &.{
            &.{base_path},
        },
        &.{
            &.{ base_path, "root-1" },
            &.{ base_path, "root-2" },
            &.{ base_path, "root-2", "root-2-1" },
            &.{ base_path, "root-2", ".git" },
            &.{ base_path, "root-3" },
        },
    );
}

test "searchProjects doesn't leak memory on nested tree" {
    var debug_allocator: std.heap.DebugAllocator(.{}) = .init;
    defer _ = debug_allocator.deinit();

    const gpa = debug_allocator.allocator();

    var tmp_dir_state = testing.tmpDir(.{});
    defer tmp_dir_state.cleanup();

    const tmp_dir = tmp_dir_state.dir;

    const base_path = try tmp_dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(base_path);

    try test_mountNestedTree(tmp_dir);

    try testing.checkAllAllocationFailures(
        testing.allocator,
        test_assertProjects,
        .{
            gpa,
            false,
            &.{
                &.{base_path},
            },
            &.{
                &.{ base_path, "root-1", "nest-1-1", "proj-1-1-1" },
                &.{ base_path, "root-1", "proj-1-1" },
                &.{ base_path, "root-1", "proj-1-2" },
                &.{ base_path, "root-2", "proj-2-1" },
                &.{ base_path, "root-3" },
            },
        },
    );
}

test "searchProjects doesn't leak memory on file only filetree" {
    var debug_allocator: std.heap.DebugAllocator(.{}) = .init;
    defer _ = debug_allocator.deinit();

    const gpa = debug_allocator.allocator();

    var tmp_dir_state = testing.tmpDir(.{});
    defer tmp_dir_state.cleanup();

    const tmp_dir = tmp_dir_state.dir;

    const base_path = try tmp_dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(base_path);

    try test_mountFilesOnlyTree(tmp_dir);

    try testing.checkAllAllocationFailures(
        testing.allocator,
        test_assertProjects,
        .{
            gpa,
            false,
            &.{
                &.{base_path},
            },
            &.{},
        },
    );
}

test "searchProjects reports properly on non-existing roots" {
    const gpa = testing.allocator;

    var tmp_dir_state = testing.tmpDir(.{});
    defer tmp_dir_state.cleanup();

    const tmp_dir = tmp_dir_state.dir;

    const base_path = try tmp_dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(base_path);

    try test_mountNestedTree(tmp_dir);

    const root_paths: []const []const u8 = &.{
        try Io.Dir.path.join(gpa, &.{ base_path, "root-2" }),
        try Io.Dir.path.join(gpa, &.{ base_path, "root-4" }),
        try Io.Dir.path.join(gpa, &.{ base_path, "non-existing-dir" }),
    };
    defer for (root_paths) |p| gpa.free(p);

    const expected_repo = try Io.Dir.path.join(gpa, &.{ base_path, "root-2", "proj-2-1" });
    defer gpa.free(expected_repo);

    const expected_reported_message = try gpa.print(
        "warning: root {s} not found, skipping\n",
        .{root_paths[2]},
    );
    defer gpa.free(expected_reported_message);

    var allocating_writer: Writer.Allocating = .init(gpa);
    defer allocating_writer.deinit();

    var projects = try searchProjects(testing.io, gpa, root_paths, .{ .reporter = .fromWriter(&allocating_writer.writer) });
    defer freeProjects(gpa, &projects);

    try testing.expectEqual(1, projects.count());
    try testing.expectEqualStrings(expected_repo, projects.keys()[0]);
    try testing.expectEqualStrings(expected_reported_message, allocating_writer.written());
}

fn test_assertProjects(
    testing_allocator: Allocator,
    util_allocator: Allocator,
    continue_on_marker: bool,
    root_paths: []const []const []const u8,
    expected_projects_paths: []const []const []const u8,
) !void {
    var arena_state: std.heap.ArenaAllocator = .init(util_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const roots = try arena.alloc([]const u8, root_paths.len);
    for (root_paths, roots) |path, *root| {
        root.* = try Io.Dir.path.joinZ(arena, path);
    }

    const expected_projects = try arena.alloc([]const u8, expected_projects_paths.len);

    for (expected_projects_paths, expected_projects) |path, *proj| {
        proj.* = try Io.Dir.path.join(arena, path);
    }

    var queue_buf: [100][]const u8 = undefined;
    var queue: Io.Queue([]const u8) = .init(&queue_buf);
    defer queue.close(testing.io);

    var project_set: StringSet = .empty;
    defer freeProjects(testing_allocator, &project_set);

    try searchProjectsInto(testing.io, testing_allocator, roots, &project_set, &queue, .{
        .continue_on_marker = continue_on_marker,
    });

    const returned_projects = project_set.keys();
    try testing.expectEqual(expected_projects.len, returned_projects.len);

    var written_projects: [][]const u8 = try arena.alloc([]const u8, expected_projects.len);

    for (0..written_projects.len) |idx| {
        written_projects[idx] = try queue.getOne(testing.io);
    }

    try testing.expectError(error.Closed, queue.getOne(testing.io));

    var returned_not_found = false;
    var written_not_found = false;
    for (expected_projects) |expected| {
        if (!anyEql(returned_projects, expected)) {
            returned_not_found = true;
            std.debug.print("expected returned '{s}' not found\n", .{expected});
        }
        if (!anyEql(written_projects, expected)) {
            written_not_found = true;
            std.debug.print("expected written '{s}' not found\n", .{expected});
        }
    }

    if (returned_not_found) {
        std.debug.print("actual returned projects:\n", .{});
        for (returned_projects) |p| std.debug.print("  '{s}'\n", .{p});
    }

    if (written_not_found) {
        std.debug.print("actual written projects:\n", .{});
        for (written_projects) |p| std.debug.print("  '{s}'\n", .{p});
    }

    if (returned_not_found or written_not_found) {
        std.debug.print("expected projects:\n", .{});
        for (expected_projects) |p| std.debug.print("  '{s}'\n", .{p});
        return error.NoMatch;
    }
}

const walk_test = struct {
    const Node = struct {
        name: []const u8,
        type: enum { file, directory },
        children: ?[]const Node = null,
    };

    fn file(name: []const u8) Node {
        return .{ .name = name, .type = .file };
    }

    fn dir(name: []const u8, children: []const Node) Node {
        return .{
            .name = name,
            .type = .directory,
            .children = children,
        };
    }
};

fn test_mountNestedTree(root: Io.Dir) !void {
    const w = walk_test;
    const tree: []const walk_test.Node = &.{
        w.dir("root-1", &.{
            w.file("a-file.txt"),
            w.dir("nest-1-1", &.{
                w.dir("not-proj-1-1-1", &.{
                    w.file("documents.csv"),
                }),
                w.dir("proj-1-1-1", &.{ // proj
                    w.dir(".git", &.{}),
                }),
            }),
            w.dir("not-proj-1-1", &.{
                w.dir("empty", &.{
                    w.dir("emptier", &.{
                        w.file("foo.txt"),
                    }),
                }),
            }),
            w.dir("proj-1-1", &.{ // proj
                w.file(".abc"),
                w.dir(".git", &.{}),
                w.file("text.txt"),
            }),
            w.dir("proj-1-2", &.{ // proj
                w.file(".jj"),
                w.file("README.md"),
            }),
        }),
        w.dir("root-2", &.{
            w.dir("proj-2-1", &.{ // proj
                w.file(".jj"),
                w.dir("src", &.{
                    w.file("main.c"),
                }),
            }),
        }),
        w.dir("root-3", &.{ // proj
            w.dir(".git", &.{}),
            w.dir("ziglab", &.{ // inner proj
                w.dir(".git", &.{}),
            }),
        }),
        w.dir("root-4", &.{
            w.dir("bar", &.{
                w.dir("baz", &.{
                    w.file("b.txt"),
                }),
            }),
            w.dir("foo", &.{
                w.file("a.txt"),
            }),
        }),
    };

    try test_mountFilesystem(root, tree);
}

fn test_mountTreeNestedMarkers(root: Io.Dir) !void {
    const w = walk_test;

    const tree: []const walk_test.Node = &.{
        w.dir("root-1", &.{ // proj
            w.file(".git"),
        }),
        w.dir("root-2", &.{ // proj
            w.file(".jj"),
            w.dir("root-2-1", &.{ // inner proj
                w.file(".git"),
            }),
            w.dir(".git", &.{ // inner proj
                w.dir(".jj", &.{}),
            }),
        }),
        w.dir("root-3", &.{
            w.file(".jj"), // root
        }),
    };

    try test_mountFilesystem(root, tree);
}

fn test_mountFilesOnlyTree(root: Io.Dir) !void {
    const w = walk_test;
    const tree: []const walk_test.Node = &.{
        w.file("foo"),
        w.file("bar"),
        w.file("bar"),
    };

    try test_mountFilesystem(root, tree);
}

fn test_mountFilesystem(root: Io.Dir, tree: []const walk_test.Node) !void {
    for (tree) |node| {
        try test_createFilesystem(root, node);
    }
}

fn test_createFilesystem(parent: Io.Dir, node: walk_test.Node) !void {
    if (node.type == .file) {
        var f = try parent.createFile(testing.io, node.name, .{});
        f.close(testing.io);
        return;
    }

    var next = try parent.createDirPathOpen(testing.io, node.name, .{});
    defer next.close(testing.io);

    if (node.children) |children| {
        for (children) |dir| try test_createFilesystem(next, dir);
    }
}

test "ref all decls" {
    testing.refAllDecls(@This());
}
