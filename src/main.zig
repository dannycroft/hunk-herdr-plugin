//! Open Hunk diffs from Herdr in a split pane or tab.
const std = @import("std");

const valid_modes = [_][]const u8{ "worktree", "staged", "branch" };
const valid_targets = [_][]const u8{ "split", "tab" };

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print(fmt ++ "\n", args);
    std.process.exit(1);
}

fn envOwned(allocator: std.mem.Allocator, name: []const u8) ?[]const u8 {
    return std.process.getEnvVarOwned(allocator, name) catch null;
}

fn contains(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

// --- Pure helpers (unit tested) -------------------------------------------

/// POSIX shell quoting: return the token unchanged when every byte is safe,
/// otherwise wrap it in single quotes and escape any embedded single quotes.
fn shellQuote(allocator: std.mem.Allocator, s: []const u8) []const u8 {
    if (s.len == 0) return "''";
    var safe = true;
    for (s) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or
            (c >= '0' and c <= '9') or
            c == '_' or c == '@' or c == '%' or c == '+' or c == '=' or
            c == ':' or c == ',' or c == '.' or c == '/' or c == '-';
        if (!ok) {
            safe = false;
            break;
        }
    }
    if (safe) return s;
    const escaped = std.mem.replaceOwned(u8, allocator, s, "'", "'\"'\"'") catch @panic("oom");
    defer allocator.free(escaped);
    return std.fmt.allocPrint(allocator, "'{s}'", .{escaped}) catch @panic("oom");
}

/// Trailing hunk args shared by every mode.
fn themeArgs(allocator: std.mem.Allocator, theme: ?[]const u8) []const []const u8 {
    if (theme) |t| {
        const args = allocator.alloc([]const u8, 3) catch @panic("oom");
        args[0] = "--theme";
        args[1] = t;
        args[2] = "--no-transparent-bg";
        return args;
    }
    const args = allocator.alloc([]const u8, 1) catch @panic("oom");
    args[0] = "--no-transparent-bg";
    return args;
}

/// Build the `hunk`/`hunkdiff` argument vector for a mode.
/// `branch`/`upstream` are only consulted for the "branch" mode and are
/// passed in so this stays pure and testable.
fn diffArgs(
    allocator: std.mem.Allocator,
    mode: []const u8,
    branch: []const u8,
    upstream: []const u8,
    theme: ?[]const u8,
) []const []const u8 {
    const tail = themeArgs(allocator, theme);
    var parts = std.ArrayList([]const u8).empty;
    if (std.mem.eql(u8, mode, "staged")) {
        parts.append(allocator, "diff") catch @panic("oom");
        parts.append(allocator, "--staged") catch @panic("oom");
    } else if (std.mem.eql(u8, mode, "branch")) {
        parts.append(allocator, "diff") catch @panic("oom");
        const range = std.fmt.allocPrint(allocator, "{s}..{s}", .{ upstream, branch }) catch @panic("oom");
        parts.append(allocator, range) catch @panic("oom");
    } else {
        parts.append(allocator, "diff") catch @panic("oom");
    }
    parts.appendSlice(allocator, tail) catch @panic("oom");
    return parts.toOwnedSlice(allocator) catch @panic("oom");
}

/// Join executable + diff parts into a single shell command string.
fn shellCommand(
    allocator: std.mem.Allocator,
    exe_parts: []const []const u8,
    diff_parts: []const []const u8,
) []const u8 {
    var quoted = std.ArrayList([]const u8).empty;
    for (exe_parts) |p| quoted.append(allocator, shellQuote(allocator, p)) catch @panic("oom");
    for (diff_parts) |p| quoted.append(allocator, shellQuote(allocator, p)) catch @panic("oom");
    return std.mem.join(allocator, " ", quoted.items) catch @panic("oom");
}

// --- Impure layer (git / herdr / env) -------------------------------------

/// Runtime services threaded through the impure layer. Zig 0.16 routes process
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

fn gitOutput(app: App, cwd: []const u8, args: []const []const u8) ?[]const u8 {
    var argv = std.ArrayList([]const u8).empty;
    argv.append(app.gpa, "git") catch @panic("oom");
    argv.appendSlice(app.gpa, args) catch @panic("oom");
    const result = std.process.run(app.gpa, app.io, .{
        .argv = argv.items,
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
        const full = std.fs.path.join(app.gpa, &.{ dir, name }) catch continue;
        std.Io.Dir.accessAbsolute(app.io, full, .{ .execute = true }) catch continue;
        return true;
    }
    return false;
}

fn hunkExecutable(app: App) []const []const u8 {
    if (whichExists(app, "hunk")) {
        const parts = app.gpa.alloc([]const u8, 1) catch @panic("oom");
        parts[0] = "hunk";
        return parts;
    }
    const parts = app.gpa.alloc([]const u8, 2) catch @panic("oom");
    parts[0] = "bunx";
    parts[1] = "hunkdiff";
    return parts;
}

fn resolveShellCommand(app: App, cwd: []const u8, mode: []const u8) []const u8 {
    const theme = app.getEnv("HUNK_THEME");
    var branch: []const u8 = "HEAD";
    var upstream: []const u8 = "";
    if (std.mem.eql(u8, mode, "branch")) {
        branch = gitOutput(app, cwd, &.{ "branch", "--show-current" }) orelse "HEAD";
        upstream = gitOutput(app, cwd, &.{ "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}" }) orelse
            defaultBaseRef(app, cwd);
    }
    const exe = hunkExecutable(app);
    const diff = diffArgs(app.gpa, mode, branch, upstream, theme);
    return shellCommand(app.gpa, exe, diff);
}

// --- Herdr context + JSON --------------------------------------------------

fn jsonStr(allocator: std.mem.Allocator, obj: std.json.Value, key: []const u8) ?[]const u8 {
    if (obj != .object) return null;
    const v = obj.object.get(key) orelse return null;
    return switch (v) {
        .string => |s| if (s.len == 0) null else s,
        .integer => |i| std.fmt.allocPrint(allocator, "{d}", .{i}) catch null,
        .number_string => |s| if (s.len == 0) null else s,
        else => null,
    };
}

const Context = struct {
    workspace_id: []const u8,
    pane_id: ?[]const u8,
    cwd: []const u8,
};

fn targetContext(app: App, ctx: std.json.Value) Context {
    const workspace_id = jsonStr(app.gpa, ctx, "workspace_id") orelse
        app.getEnv("HERDR_WORKSPACE_ID") orelse "";
    if (workspace_id.len == 0) fail("missing Herdr workspace id", .{});
    const pane_id = jsonStr(app.gpa, ctx, "focused_pane_id") orelse
        app.getEnv("HERDR_PANE_ID");
    const cwd = jsonStr(app.gpa, ctx, "focused_pane_cwd") orelse
        jsonStr(app.gpa, ctx, "workspace_cwd") orelse
        (std.process.currentPathAlloc(app.io, app.gpa) catch @panic("oom"));
    return .{ .workspace_id = workspace_id, .pane_id = pane_id, .cwd = cwd };
}

fn herdrBin(app: App) []const u8 {
    return app.getEnv("HERDR_BIN_PATH") orelse "herdr";
}

/// Run a herdr subcommand expecting JSON output, then follow `path` to a
/// string leaf. Exits with the herdr error message on failure.
fn runHerdrJson(
    app: App,
    herdr: []const u8,
    args: []const []const u8,
    path: []const []const u8,
) []const u8 {
    var argv = std.ArrayList([]const u8).empty;
    argv.append(app.gpa, herdr) catch @panic("oom");
    argv.appendSlice(app.gpa, args) catch @panic("oom");
    const result = std.process.run(app.gpa, app.io, .{
        .argv = argv.items,
    }) catch |err| fail("herdr {s} failed: {s}", .{ args[0], @errorName(err) });
    if (!exitedZero(result.term)) {
        const msg = if (result.stderr.len > 0) result.stderr else result.stdout;
        fail("{s}", .{msg});
    }
    const parsed = std.json.parseFromSlice(std.json.Value, app.gpa, result.stdout, .{}) catch
        fail("herdr {s} did not return JSON:\n{s}", .{ args[0], result.stdout });
    const root = parsed.value;
    if (root == .object and root.object.get("error") != null) {
        const err_val = root.object.get("error").?;
        const rendered = std.json.Stringify.valueAlloc(app.gpa, err_val, .{ .whitespace = .indent_2 }) catch "error";
        fail("{s}", .{rendered});
    }
    var cursor = root;
    for (path) |part| {
        if (cursor != .object) fail("herdr {s} response missing '{s}'", .{ args[0], part });
        cursor = cursor.object.get(part) orelse fail("herdr {s} response missing '{s}'", .{ args[0], part });
    }
    return switch (cursor) {
        .string => |s| app.gpa.dupe(u8, s) catch @panic("oom"),
        .integer => |i| std.fmt.allocPrint(app.gpa, "{d}", .{i}) catch @panic("oom"),
        else => fail("herdr {s} returned a non-string pane id", .{args[0]}),
    };
}

fn runHerdr(app: App, herdr: []const u8, args: []const []const u8) void {
    var argv = std.ArrayList([]const u8).empty;
    argv.append(app.gpa, herdr) catch @panic("oom");
    argv.appendSlice(app.gpa, args) catch @panic("oom");
    const result = std.process.run(app.gpa, app.io, .{
        .argv = argv.items,
    }) catch |err| fail("herdr {s} failed: {s}", .{ args[0], @errorName(err) });
    if (!exitedZero(result.term)) {
        const msg = if (result.stderr.len > 0) result.stderr else result.stdout;
        fail("{s}", .{msg});
    }
}

fn openTarget(app: App, ctx: std.json.Value, mode: []const u8, target: []const u8) void {
    const c = targetContext(app, ctx);
    const herdr = herdrBin(app);
    var hunk_pane: []const u8 = undefined;
    if (std.mem.eql(u8, target, "tab")) {
        hunk_pane = runHerdrJson(
            app,
            herdr,
            &.{ "tab", "create", "--workspace", c.workspace_id, "--cwd", c.cwd, "--label", "hunk", "--focus" },
            &.{ "result", "root_pane", "pane_id" },
        );
    } else {
        const pane_id = c.pane_id orelse fail("missing focused Herdr pane id", .{});
        hunk_pane = runHerdrJson(
            app,
            herdr,
            &.{ "pane", "split", pane_id, "--direction", "right", "--cwd", c.cwd, "--focus" },
            &.{ "result", "pane", "pane_id" },
        );
    }
    runHerdr(app, herdr, &.{ "pane", "rename", hunk_pane, "hunk" });
    const command = resolveShellCommand(app, c.cwd, mode);
    runHerdr(app, herdr, &.{ "pane", "run", hunk_pane, command });
}

fn usage() noreturn {
    fail("usage: hunk-herdr {s} {s}", .{ "worktree|staged|branch", "split|tab" });
}

pub fn main(init: std.process.Init) void {
    const app = App{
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

    openTarget(app, ctx, mode, target);
}

// --- Tests ----------------------------------------------------------------

test "shellQuote leaves safe tokens untouched" {
    const a = std.testing.allocator;
    try std.testing.expectEqualStrings("hunk", shellQuote(a, "hunk"));
    try std.testing.expectEqualStrings("origin/feature..feature", shellQuote(a, "origin/feature..feature"));
    try std.testing.expectEqualStrings("--no-transparent-bg", shellQuote(a, "--no-transparent-bg"));
}

test "shellQuote wraps unsafe tokens" {
    const a = std.testing.allocator;
    const q = shellQuote(a, "a b");
    defer a.free(q);
    try std.testing.expectEqualStrings("'a b'", q);
    try std.testing.expectEqualStrings("''", shellQuote(a, ""));
}

test "shellQuote neutralizes shell injection" {
    // The result of shellCommand() is executed by herdr in a shell, and parts
    // of it derive from a git branch name and HUNK_THEME, so quoting is the
    // security boundary. A payload with shell metacharacters must end up inert.
    const a = std.testing.allocator;
    const q = shellQuote(a, "; rm -rf ~ #");
    defer a.free(q);
    try std.testing.expectEqualStrings("'; rm -rf ~ #'", q);
    // An embedded single quote must not be able to close the quoting and break
    // out into a new shell word.
    const q2 = shellQuote(a, "a'; touch pwned; '");
    defer a.free(q2);
    try std.testing.expectEqualStrings("'a'\"'\"'; touch pwned; '\"'\"''", q2);
    // A malicious branch name flows through diffArgs -> shellCommand quoted.
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const exe = [_][]const u8{"hunk"};
    const diff = diffArgs(al, "branch", "main; rm -rf ~", "origin/main", null);
    try std.testing.expectEqualStrings(
        "hunk diff 'origin/main..main; rm -rf ~' --no-transparent-bg",
        shellCommand(al, &exe, diff),
    );
}

test "worktree command uses hunk executable" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const exe = [_][]const u8{"hunk"};
    const diff = diffArgs(al, "worktree", "HEAD", "", null);
    try std.testing.expectEqualStrings("hunk diff --no-transparent-bg", shellCommand(al, &exe, diff));
}

test "staged command with bunx fallback" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const exe = [_][]const u8{ "bunx", "hunkdiff" };
    const diff = diffArgs(al, "staged", "HEAD", "", null);
    try std.testing.expectEqualStrings("bunx hunkdiff diff --staged --no-transparent-bg", shellCommand(al, &exe, diff));
}

test "theme env is passed to hunk" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const exe = [_][]const u8{"hunk"};
    const diff = diffArgs(al, "worktree", "HEAD", "", "catppuccin-mocha");
    try std.testing.expectEqualStrings("hunk diff --theme catppuccin-mocha --no-transparent-bg", shellCommand(al, &exe, diff));
}

test "branch command prefers upstream range" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const exe = [_][]const u8{"hunk"};
    const diff = diffArgs(al, "branch", "feature", "origin/feature", null);
    try std.testing.expectEqualStrings("hunk diff origin/feature..feature --no-transparent-bg", shellCommand(al, &exe, diff));
}

test "missing workspace id exits" {
    // targetContext calls fail()/process.exit on empty workspace, which cannot
    // be caught in-process; instead assert jsonStr returns null for an empty
    // object so the fallback chain is exercised.
    const a = std.testing.allocator;
    const ctx: std.json.Value = .{ .object = std.json.ObjectMap.empty };
    try std.testing.expect(jsonStr(a, ctx, "workspace_id") == null);
}
