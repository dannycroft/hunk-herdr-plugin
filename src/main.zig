//! Open Hunk diffs from Herdr in a split pane or tab.
const std = @import("std");

const valid_modes = [_][]const u8{ "worktree", "staged", "branch" };
const valid_targets = [_][]const u8{ "split", "tab" };

/// Print a message to stderr and exit non-zero. Reserved for invalid input and
/// external (git/herdr) failures; allocation errors propagate as `error` values.
fn fatal(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print(fmt ++ "\n", args);
    std.process.exit(1);
}

fn contains(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

/// Prepend `head` to `rest` in a caller-owned buffer, avoiding a heap
/// allocation for the small, bounded argv vectors we build.
fn buildArgv(buf: [][]const u8, head: []const u8, rest: []const []const u8) [][]const u8 {
    buf[0] = head;
    for (rest, 0..) |arg, i| buf[1 + i] = arg;
    return buf[0 .. 1 + rest.len];
}

// --- Pure helpers (unit tested) -------------------------------------------

/// POSIX shell quoting: return the token unchanged when every byte is safe,
/// otherwise wrap it in single quotes and escape any embedded single quotes.
fn shellQuote(allocator: std.mem.Allocator, s: []const u8) ![]const u8 {
    if (s.len == 0) return "''";
    for (s) |c| {
        const safe = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or
            (c >= '0' and c <= '9') or
            c == '_' or c == '@' or c == '%' or c == '+' or c == '=' or
            c == ':' or c == ',' or c == '.' or c == '/' or c == '-';
        if (!safe) break;
    } else return s;

    const escaped = try std.mem.replaceOwned(u8, allocator, s, "'", "'\"'\"'");
    defer allocator.free(escaped);
    return std.fmt.allocPrint(allocator, "'{s}'", .{escaped});
}

/// Build the `hunk`/`hunkdiff` argument vector for a mode. `branch`/`upstream`
/// are only consulted for the "branch" mode and are passed in so this stays
/// pure and testable.
fn diffArgs(
    allocator: std.mem.Allocator,
    mode: []const u8,
    branch: []const u8,
    upstream: []const u8,
    theme: ?[]const u8,
) ![]const []const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    try parts.append(allocator, "diff");
    if (std.mem.eql(u8, mode, "staged")) {
        try parts.append(allocator, "--staged");
    } else if (std.mem.eql(u8, mode, "branch")) {
        try parts.append(allocator, try std.fmt.allocPrint(allocator, "{s}..{s}", .{ upstream, branch }));
    }
    if (theme) |t| {
        try parts.append(allocator, "--theme");
        try parts.append(allocator, t);
    }
    try parts.append(allocator, "--no-transparent-bg");
    return parts.toOwnedSlice(allocator);
}

/// Join executable + diff parts into a single shell command string.
fn shellCommand(
    allocator: std.mem.Allocator,
    exe_parts: []const []const u8,
    diff_parts: []const []const u8,
) ![]const u8 {
    var quoted: std.ArrayList([]const u8) = .empty;
    for (exe_parts) |p| try quoted.append(allocator, try shellQuote(allocator, p));
    for (diff_parts) |p| try quoted.append(allocator, try shellQuote(allocator, p));
    return std.mem.join(allocator, " ", quoted.items);
}

// --- Impure layer (git / herdr / env) -------------------------------------

/// Runtime services threaded through the impure layer. Zig routes process
/// spawning, environment access, and cwd lookups through an `Io` handle plus a
/// parsed environment map, both supplied to `main` via `std.process.Init`.
const App = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,

    fn getEnv(self: App, name: []const u8) ?[]const u8 {
        return self.env.get(name);
    }
};

fn exitedZero(term: std.process.Child.Term) bool {
    return switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
}

/// Run git in `cwd` and return trimmed stdout, or null on any failure.
fn gitOutput(app: App, cwd: []const u8, args: []const []const u8) ?[]const u8 {
    var buf: [8][]const u8 = undefined;
    const result = std.process.run(app.gpa, app.io, .{
        .argv = buildArgv(&buf, "git", args),
        .cwd = .{ .path = cwd },
    }) catch return null;
    if (!exitedZero(result.term)) return null;
    const trimmed = std.mem.trim(u8, result.stdout, " \t\r\n");
    return if (trimmed.len == 0) null else trimmed;
}

fn defaultBaseRef(app: App, cwd: []const u8) []const u8 {
    const candidates = [_][]const u8{ "origin/main", "origin/master", "main", "master" };
    for (candidates) |candidate| {
        if (gitOutput(app, cwd, &.{ "rev-parse", "--verify", candidate }) != null) {
            return candidate;
        }
    }
    return "origin/main";
}

fn whichExists(app: App, name: []const u8) bool {
    const path = app.getEnv("PATH") orelse return false;
    var it = std.mem.tokenizeScalar(u8, path, ':');
    while (it.next()) |dir| {
        if (!std.fs.path.isAbsolute(dir)) continue;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const full = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, name }) catch continue;
        std.Io.Dir.accessAbsolute(app.io, full, .{ .execute = true }) catch continue;
        return true;
    }
    return false;
}

fn hunkExecutable(app: App) []const []const u8 {
    return if (whichExists(app, "hunk")) &.{"hunk"} else &.{ "bunx", "hunkdiff" };
}

fn resolveShellCommand(app: App, cwd: []const u8, mode: []const u8) ![]const u8 {
    const theme = app.getEnv("HUNK_THEME");
    var branch: []const u8 = "HEAD";
    var upstream: []const u8 = "";
    if (std.mem.eql(u8, mode, "branch")) {
        branch = gitOutput(app, cwd, &.{ "branch", "--show-current" }) orelse "HEAD";
        upstream = gitOutput(app, cwd, &.{ "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}" }) orelse
            defaultBaseRef(app, cwd);
    }
    const diff = try diffArgs(app.gpa, mode, branch, upstream, theme);
    return shellCommand(app.gpa, hunkExecutable(app), diff);
}

// --- Herdr context + JSON --------------------------------------------------

fn jsonStr(allocator: std.mem.Allocator, obj: std.json.Value, key: []const u8) !?[]const u8 {
    if (obj != .object) return null;
    const v = obj.object.get(key) orelse return null;
    return switch (v) {
        .string, .number_string => |s| if (s.len == 0) null else s,
        .integer => |i| try std.fmt.allocPrint(allocator, "{d}", .{i}),
        else => null,
    };
}

const Context = struct {
    workspace_id: []const u8,
    pane_id: ?[]const u8,
    cwd: []const u8,
};

fn targetContext(app: App, ctx: std.json.Value) !Context {
    const workspace_id = (try jsonStr(app.gpa, ctx, "workspace_id")) orelse
        app.getEnv("HERDR_WORKSPACE_ID") orelse "";
    if (workspace_id.len == 0) fatal("missing Herdr workspace id", .{});
    const pane_id = (try jsonStr(app.gpa, ctx, "focused_pane_id")) orelse
        app.getEnv("HERDR_PANE_ID");
    const cwd = (try jsonStr(app.gpa, ctx, "focused_pane_cwd")) orelse
        (try jsonStr(app.gpa, ctx, "workspace_cwd")) orelse
        try std.process.currentPathAlloc(app.io, app.gpa);
    return .{ .workspace_id = workspace_id, .pane_id = pane_id, .cwd = cwd };
}

fn herdrBin(app: App) []const u8 {
    return app.getEnv("HERDR_BIN_PATH") orelse "herdr";
}

/// Run a herdr subcommand expecting JSON output, then follow `path` to a
/// string leaf. Exits with the herdr error message on external failure.
fn runHerdrJson(
    app: App,
    herdr: []const u8,
    args: []const []const u8,
    path: []const []const u8,
) ![]const u8 {
    var buf: [12][]const u8 = undefined;
    const result = std.process.run(app.gpa, app.io, .{
        .argv = buildArgv(&buf, herdr, args),
    }) catch |err| fatal("herdr {s} failed: {s}", .{ args[0], @errorName(err) });
    if (!exitedZero(result.term)) {
        fatal("{s}", .{if (result.stderr.len > 0) result.stderr else result.stdout});
    }
    const parsed = std.json.parseFromSlice(std.json.Value, app.gpa, result.stdout, .{}) catch
        fatal("herdr {s} did not return JSON:\n{s}", .{ args[0], result.stdout });
    const root = parsed.value;
    if (root == .object) {
        if (root.object.get("error")) |err_val| {
            const rendered = std.json.Stringify.valueAlloc(app.gpa, err_val, .{ .whitespace = .indent_2 }) catch "error";
            fatal("{s}", .{rendered});
        }
    }
    var cursor = root;
    for (path) |part| {
        if (cursor != .object) fatal("herdr {s} response missing '{s}'", .{ args[0], part });
        cursor = cursor.object.get(part) orelse fatal("herdr {s} response missing '{s}'", .{ args[0], part });
    }
    return switch (cursor) {
        .string => |s| try app.gpa.dupe(u8, s),
        .integer => |i| try std.fmt.allocPrint(app.gpa, "{d}", .{i}),
        else => fatal("herdr {s} returned a non-string pane id", .{args[0]}),
    };
}

fn runHerdr(app: App, herdr: []const u8, args: []const []const u8) void {
    var buf: [12][]const u8 = undefined;
    const result = std.process.run(app.gpa, app.io, .{
        .argv = buildArgv(&buf, herdr, args),
    }) catch |err| fatal("herdr {s} failed: {s}", .{ args[0], @errorName(err) });
    if (!exitedZero(result.term)) {
        fatal("{s}", .{if (result.stderr.len > 0) result.stderr else result.stdout});
    }
}

fn openTarget(app: App, ctx: std.json.Value, mode: []const u8, target: []const u8) !void {
    const c = try targetContext(app, ctx);
    const herdr = herdrBin(app);
    const hunk_pane = if (std.mem.eql(u8, target, "tab"))
        try runHerdrJson(
            app,
            herdr,
            &.{ "tab", "create", "--workspace", c.workspace_id, "--cwd", c.cwd, "--label", "hunk", "--focus" },
            &.{ "result", "root_pane", "pane_id" },
        )
    else
        try runHerdrJson(
            app,
            herdr,
            &.{ "pane", "split", c.pane_id orelse fatal("missing focused Herdr pane id", .{}), "--direction", "right", "--cwd", c.cwd, "--focus" },
            &.{ "result", "pane", "pane_id" },
        );
    runHerdr(app, herdr, &.{ "pane", "rename", hunk_pane, "hunk" });
    runHerdr(app, herdr, &.{ "pane", "run", hunk_pane, try resolveShellCommand(app, c.cwd, mode) });
}

fn usage() noreturn {
    fatal("usage: hunk-herdr worktree|staged|branch split|tab", .{});
}

pub fn main(init: std.process.Init) !void {
    const app: App = .{
        .gpa = init.arena.allocator(),
        .io = init.io,
        .env = init.environ_map,
    };

    var arg_it = init.minimal.args.iterate();
    _ = arg_it.next(); // program name
    const mode = arg_it.next() orelse usage();
    const target = arg_it.next() orelse usage();
    if (arg_it.next() != null) usage(); // too many args
    if (!contains(&valid_modes, mode) or !contains(&valid_targets, target)) usage();

    var ctx: std.json.Value = .{ .object = std.json.ObjectMap.empty };
    if (app.getEnv("HERDR_PLUGIN_CONTEXT_JSON")) |raw| {
        if (std.json.parseFromSlice(std.json.Value, app.gpa, raw, .{})) |parsed| {
            ctx = parsed.value;
        } else |_| {}
    }

    try openTarget(app, ctx, mode, target);
}

// --- Tests ----------------------------------------------------------------

test "shellQuote leaves safe tokens untouched" {
    const a = std.testing.allocator;
    try std.testing.expectEqualStrings("hunk", try shellQuote(a, "hunk"));
    try std.testing.expectEqualStrings("origin/feature..feature", try shellQuote(a, "origin/feature..feature"));
    try std.testing.expectEqualStrings("--no-transparent-bg", try shellQuote(a, "--no-transparent-bg"));
}

test "shellQuote wraps unsafe tokens" {
    const a = std.testing.allocator;
    const q = try shellQuote(a, "a b");
    defer a.free(q);
    try std.testing.expectEqualStrings("'a b'", q);
    try std.testing.expectEqualStrings("''", try shellQuote(a, ""));
}

test "shellQuote neutralizes shell injection" {
    // shellCommand()'s result is executed by herdr in a shell, and parts of it
    // derive from a git branch name and HUNK_THEME, so quoting is the security
    // boundary. A payload with shell metacharacters must end up inert.
    const a = std.testing.allocator;
    const q = try shellQuote(a, "; rm -rf ~ #");
    defer a.free(q);
    try std.testing.expectEqualStrings("'; rm -rf ~ #'", q);
    // An embedded single quote must not be able to close the quoting.
    const q2 = try shellQuote(a, "a'; touch pwned; '");
    defer a.free(q2);
    try std.testing.expectEqualStrings("'a'\"'\"'; touch pwned; '\"'\"''", q2);
    // A malicious branch name flows through diffArgs -> shellCommand quoted.
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const exe = [_][]const u8{"hunk"};
    const diff = try diffArgs(al, "branch", "main; rm -rf ~", "origin/main", null);
    try std.testing.expectEqualStrings(
        "hunk diff 'origin/main..main; rm -rf ~' --no-transparent-bg",
        try shellCommand(al, &exe, diff),
    );
}

test "worktree command uses hunk executable" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    const exe = [_][]const u8{"hunk"};
    const diff = try diffArgs(al, "worktree", "HEAD", "", null);
    try std.testing.expectEqualStrings("hunk diff --no-transparent-bg", try shellCommand(al, &exe, diff));
}

test "staged command with bunx fallback" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    const exe = [_][]const u8{ "bunx", "hunkdiff" };
    const diff = try diffArgs(al, "staged", "HEAD", "", null);
    try std.testing.expectEqualStrings("bunx hunkdiff diff --staged --no-transparent-bg", try shellCommand(al, &exe, diff));
}

test "theme env is passed to hunk" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    const exe = [_][]const u8{"hunk"};
    const diff = try diffArgs(al, "worktree", "HEAD", "", "catppuccin-mocha");
    try std.testing.expectEqualStrings("hunk diff --theme catppuccin-mocha --no-transparent-bg", try shellCommand(al, &exe, diff));
}

test "branch command prefers upstream range" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    const exe = [_][]const u8{"hunk"};
    const diff = try diffArgs(al, "branch", "feature", "origin/feature", null);
    try std.testing.expectEqualStrings("hunk diff origin/feature..feature --no-transparent-bg", try shellCommand(al, &exe, diff));
}

test "empty context yields no workspace id" {
    const a = std.testing.allocator;
    const ctx: std.json.Value = .{ .object = std.json.ObjectMap.empty };
    try std.testing.expect((try jsonStr(a, ctx, "workspace_id")) == null);
}
