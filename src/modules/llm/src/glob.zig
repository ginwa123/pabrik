const std = @import("std");
const schemas = @import("tool.zig");
const path_validate = @import("path_validate.zig");
const shell_tool = @import("shell_core.zig");
const invalidPathReason = path_validate.invalidPathReason;
const AgentTool = schemas.AgentTool;
const pabrikcore = @import("pabrikcore");
const helpers = @import("portable.zig");

/// Cross-platform `/`-separator path concat.
fn joinPath(allocator: std.mem.Allocator, dir: []const u8, name: []const u8) ![]u8 {
    if (dir.len == 0) return allocator.dupe(u8, name);
    const out = try allocator.alloc(u8, dir.len + 1 + name.len);
    @memcpy(out[0..dir.len], dir);
    out[dir.len] = '/';
    @memcpy(out[dir.len + 1 ..][0..name.len], name);
    return out;
}

// Gitignore Types

pub const GitignoreEntry = struct {
    negated: bool,
    directory_only: bool,
    anchor_to_root: bool,
    pattern: []const u8,
};

const Gitignore = struct {
    entries: []GitignoreEntry,
    cwd: []const u8,

    fn deinit(self: *Gitignore, allocator: std.mem.Allocator) void {
        for (self.entries) |e| allocator.free(e.pattern);
        allocator.free(self.entries);
        allocator.free(self.cwd);
    }
};

/// Check if pattern starts with ! (gitignore negation)
fn isGitignoreNegation(pattern: []const u8) bool {
    return pattern.len > 0 and pattern[0] == '!';
}

/// Get content after gitignore negation prefix
fn getGitignoreNegationContent(pattern: []const u8) []const u8 {
    std.debug.assert(isGitignoreNegation(pattern));
    return pattern[1..];
}

/// Parse a single .gitignore line into a GitignoreEntry
pub fn parseGitignoreLine(line: []const u8) ?GitignoreEntry {
    const trimmed = std.mem.trim(u8, line, &std.ascii.whitespace);
    if (trimmed.len == 0 or trimmed[0] == '#') return null;

    var negated = false;
    var pattern = trimmed;

    if (pattern[0] == '!') {
        negated = true;
        pattern = pattern[1..];
    }

    // Strip trailing / (directory-only marker)
    var directory_only = false;
    if (pattern.len > 0 and pattern[pattern.len - 1] == '/') {
        directory_only = true;
        pattern = pattern[0 .. pattern.len - 1];
    }

    // Trim again after stripping negation/trailing
    pattern = std.mem.trim(u8, pattern, &std.ascii.whitespace);
    if (pattern.len == 0) return null;

    // Leading / means anchor to root of this .gitignore's directory
    var anchor_to_root = false;
    if (pattern[0] == '/') {
        anchor_to_root = true;
        pattern = pattern[1..];
    }

    return GitignoreEntry{
        .negated = negated,
        .directory_only = directory_only,
        .anchor_to_root = anchor_to_root,
        .pattern = pattern,
    };
}

/// Load and parse a .gitignore file from a directory
fn loadGitignore(allocator: std.mem.Allocator, dir_path: []const u8) !?Gitignore {
    const gitignore_path = std.fs.path.join(allocator, &.{ dir_path, ".gitignore" }) catch return error.OutOfMemory;
    defer allocator.free(gitignore_path);

    // `std.fs.openFileAbsolute` was removed in Zig 0.16.
    const content = helpers.readFile(allocator, gitignore_path) catch return null;
    defer allocator.free(content);

    var entries = std.ArrayList(GitignoreEntry).empty;
    errdefer entries.deinit(allocator);

    var line_start: usize = 0;
    while (line_start < content.len) {
        const line_end = std.mem.indexOfScalarPos(u8, content, line_start, '\n') orelse content.len;
        const line = content[line_start..line_end];

        if (parseGitignoreLine(line)) |entry| {
            entries.append(allocator, entry) catch continue;
        }

        line_start = line_end + 1;
    }

    if (entries.items.len == 0) return null;

    const cwd = try allocator.dupe(u8, dir_path);
    return Gitignore{
        .entries = try entries.toOwnedSlice(allocator),
        .cwd = cwd,
    };
}

/// Check if a path is ignored by gitignore rules
fn isIgnoredByGitignore(gitignore: *const Gitignore, path: []const u8, is_dir: bool) bool {
    // Get path relative to gitignore cwd
    const rel_path = if (std.mem.startsWith(u8, path, gitignore.cwd)) {
        const rest = path[gitignore.cwd.len..];
        if (rest.len > 0 and rest[0] == '/') rest[1..] else rest;
    } else path;

    for (gitignore.entries) |entry| {
        // Directory-only patterns don't match files
        if (entry.directory_only and !is_dir) continue;

        // Anchor to root: pattern only matches at root level
        const effective_pattern = if (entry.anchor_to_root) entry.pattern else entry.pattern;

        if (matchGitignorePattern(effective_pattern, rel_path, is_dir)) {
            // Negated entries (whitelist) return false (not ignored) Regular entries return true (ignored)
            return !entry.negated;
        }
    }

    return false;
}

/// Match a single gitignore pattern against a relative path
fn matchGitignorePattern(pattern: []const u8, rel_path: []const u8) bool {
    // Get basename for patterns that don't contain /
    const basename = std.fs.path.basename(rel_path);

    // Check both full path and basename
    return gitignoreGlobMatch(pattern, basename, false) or
        gitignoreGlobMatch(pattern, rel_path, false);
}

/// Gitignore glob matching (supports *, **, ?, [abc])
pub fn gitignoreGlobMatch(glob: []const u8, text: []const u8, nocase: bool) bool {
    var gi: usize = 0;
    var ti: usize = 0;

    while (gi < glob.len) {
        const g = glob[gi];

        if (g == '*') {
            gi += 1;
            if (gi >= glob.len) return true;

            if (gi < glob.len and glob[gi] == '*') {
                gi += 1;
                if (gi < glob.len and glob[gi] == '/') gi += 1;

                var t = ti;
                while (t <= text.len) {
                    if (gitignoreGlobMatch(glob[gi..], text[t..], nocase)) return true;
                    t += 1;
                }
                return false;
            }

            while (ti < text.len and text[ti] != '/') {
                if (gitignoreGlobMatch(glob[gi..], text[ti..], nocase)) return true;
                ti += 1;
            }
            if (gitignoreGlobMatch(glob[gi..], text[ti..], nocase)) return true;
            return false;
        }

        if (g == '?') {
            if (ti >= text.len or text[ti] == '/') return false;
            gi += 1;
            ti += 1;
            continue;
        }

        if (g == '[') {
            gi += 1;
            if (ti >= text.len) return false;

            var matched = false;
            var negated = false;
            if (gi < glob.len and (glob[gi] == '!' or glob[gi] == '^')) {
                negated = true;
                gi += 1;
            }

            while (gi < glob.len and glob[gi] != ']') {
                if (gi + 2 < glob.len and glob[gi + 1] == '-') {
                    const start = glob[gi];
                    const end = glob[gi + 2];
                    if (text[ti] >= start and text[ti] <= end) matched = true;
                    gi += 3;
                } else {
                    const pc = glob[gi];
                    const tc = text[ti];
                    const match = if (nocase)
                        std.ascii.toLower(pc) == std.ascii.toLower(tc)
                    else
                        pc == tc;
                    if (match) matched = true;
                    gi += 1;
                }
            }
            if (gi < glob.len) gi += 1;

            if (negated) matched = !matched;
            if (matched) {
                ti += 1;
            } else {
                return false;
            }
            continue;
        }

        if (ti >= text.len) return false;
        const tc = text[ti];
        if (g != '/') {
            _ = if (nocase)
                std.ascii.toLower(g) == std.ascii.toLower(tc)
            else
                g == tc;
            if (g != tc) return false;
        }
        gi += 1;
        ti += 1;
    }

    return ti == text.len;
}

// Glob Constants

pub const DEFAULT_MAX_RESULTS: usize = 100;
pub const DEFAULT_MAX_OUTPUT_BYTES: usize = 50 * 1024;
pub const MAX_RECOMMENDED_RESULTS: usize = 500;

/// Default maximum recursion depth for `walkDir`.
pub const DEFAULT_MAX_DEPTH: usize = 64;

// Glob Errors

pub const GlobError = error{
    /// `pattern` was an empty string.
    EmptyPattern,
    /// `pattern` contained only whitespace characters.
    WhitespaceOnlyPattern,
    /// `pattern` contained a NUL byte. expandBraces would silently corrupt it; we reject up-front.
    PatternContainsNulByte,
    /// `path` does not exist (or is not accessible).
    PathDoesNotExist,
    /// `file_type` was not in {null, "f", "file", "d", "directory"}.
    InvalidFileType,
    /// `max_results` was 0.
    InvalidMaxResults,
    /// `pattern` contains an unmatched `{` (depth never returned to 0).
    InvalidBraceExpansion,
};

// Glob Constants

// Glob Types

pub const GlobInput = struct {
    pattern: []const u8 = "*",
    path: []const u8 = ".",
    /// REQUIRED on the wire.
    cwd: []const u8 = "",
    max_results: ?usize = null,
    offset: ?usize = null,
    hidden: bool = false,
    ignore_case: bool = false,
    file_type: ?[]const u8 = null,
    follow: bool = false,
    /// When true (default), the tool respects .gitignore / .ignore /.rgignore (using glob's own custom parser — supports `!` negation, `/` anchors).
    respect_ignore_files: bool = true,
};

pub const GlobMatch = struct {
    path: []const u8,
};

pub const GlobResult = struct {
    matches: std.ArrayList(GlobMatch),
    truncated_count: usize = 0,
    total_found: usize = 0,
    offset_applied: usize = 0,
    truncated_by_size: bool = false,

    pub fn deinit(self: *GlobResult, allocator: std.mem.Allocator) void {
        for (self.matches.items) |m| allocator.free(m.path);
        self.matches.deinit(allocator);
    }
};

// Simple Glob Pattern Matching (Iterative)

/// Check if pattern is a negation pattern like !(*.zig) or !*.zig
fn isNegationPattern(pattern: []const u8) bool {
    return pattern.len > 2 and pattern[0] == '!' and pattern[1] == '(';
}

/// Extract the inner content of a negation pattern like !(*.zig) -> *.zig
fn getNegationContent(pattern: []const u8) []const u8 {
    std.debug.assert(isNegationPattern(pattern));
    return pattern[2 .. pattern.len - 1]; // Skip !(
}

/// Match glob pattern against text - simple iterative approach
fn globMatch(glob: []const u8, text: []const u8, nocase: bool) bool {
    var gi: usize = 0;
    var ti: usize = 0;

    while (gi < glob.len) {
        const g = glob[gi];

        if (g == '*') {
            gi += 1;
            if (gi >= glob.len) return true; // * at end matches everything

            // Check for **
            if (gi < glob.len and glob[gi] == '*') {
                gi += 1;
                // Skip / after **
                if (gi < glob.len and glob[gi] == '/') gi += 1;
                // Try matching at each position
                var t = ti;
                while (t <= text.len) {
                    if (globMatch(glob[gi..], text[t..], nocase)) return true;
                    t += 1;
                }
                return false;
            }

            // Single * - match until next glob char or /
            while (ti < text.len and text[ti] != '/') {
                if (globMatch(glob[gi..], text[ti..], nocase)) return true;
                ti += 1;
            }
            if (globMatch(glob[gi..], text[ti..], nocase)) return true;
            return false;
        }

        if (g == '?') {
            if (ti >= text.len or text[ti] == '/') return false;
            gi += 1;
            ti += 1;
            continue;
        }

        if (g == '[') {
            gi += 1;
            if (ti >= text.len) return false;

            var matched = false;
            var negated = false;

            if (gi < glob.len and (glob[gi] == '!' or glob[gi] == '^')) {
                negated = true;
                gi += 1;
            }

            while (gi < glob.len and glob[gi] != ']') {
                if (gi + 2 < glob.len and glob[gi + 1] == '-') {
                    const start = glob[gi];
                    const end = glob[gi + 2];
                    if (text[ti] >= start and text[ti] <= end) matched = true;
                    gi += 3;
                } else {
                    const pc = glob[gi];
                    const tc = text[ti];
                    const match = if (nocase)
                        std.ascii.toLower(pc) == std.ascii.toLower(tc)
                    else
                        pc == tc;
                    if (match) matched = true;
                    gi += 1;
                }
            }
            if (gi < glob.len) gi += 1; // Skip ]

            if (negated) matched = !matched;
            if (matched) {
                ti += 1;
            } else {
                return false;
            }
            continue;
        }

        // Literal character
        if (ti >= text.len) return false;
        const tc = text[ti];
        // Path separator handling
        const sep_match = (g == '/' and tc == '/') or (g == '/' and tc == '\\');
        const char_match = if (nocase)
            std.ascii.toLower(g) == std.ascii.toLower(tc)
        else
            g == tc;
        if (!sep_match and !char_match) return false;
        gi += 1;
        ti += 1;
    }

    return ti == text.len;
}

/// Check if a glob pattern segment contains wildcard metacharacters.
fn isWildcardPattern(pat: []const u8) bool {
    for (pat) |c| {
        switch (c) {
            '*', '?', '[' => return true,
            else => {},
        }
    }
    return false;
}

// Brace Expansion

fn isNumeric(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (c < '0' or c > '9') return false;
    return true;
}

fn expandBraces(pattern: []const u8, allocator: std.mem.Allocator) ![]const []const u8 {
    // Find outermost brace
    var start: usize = 0;
    var depth: usize = 0;
    var i: usize = 0;

    // First pass: detect unmatched `{` or `}` up-front and report a clear error to the caller.
    {
        var scan_depth: usize = 0;
        for (pattern) |c| {
            switch (c) {
                '{' => scan_depth += 1,
                '}' => {
                    if (scan_depth == 0) return error.InvalidBraceExpansion;
                    scan_depth -= 1;
                },
                else => {},
            }
        }
        if (scan_depth != 0) return error.InvalidBraceExpansion;
    }

    while (i < pattern.len) {
        switch (pattern[i]) {
            '{' => {
                if (depth == 0) start = i;
                depth += 1;
            },
            '}' => {
                depth -= 1;
                if (depth == 0) {
                    const prefix = if (start > 0) pattern[0..start] else "";
                    const suffix = if (i + 1 < pattern.len) pattern[i + 1 ..] else "";
                    const inner = pattern[start + 1 .. i];

                    // Check for negation pattern {![pattern]}
                    if (inner.len > 1 and inner[0] == '!') {
                        const negated_content = inner[1..];
                        var results: std.ArrayList([]const u8) = .empty;
                        errdefer results.deinit(allocator);

                        // Return the negated pattern marker
                        const marker = try std.fmt.allocPrint(allocator, "!({s})", .{negated_content});
                        try results.append(allocator, marker);
                        return try results.toOwnedSlice(allocator);
                    }

                    // Check for numeric range {1..5}
                    if (std.mem.indexOf(u8, inner, "..")) |idx| {
                        const before = inner[0..idx];
                        const after = inner[idx + 2 ..];
                        if (isNumeric(before) and isNumeric(after)) {
                            var results: std.ArrayList([]const u8) = .empty;
                            errdefer results.deinit(allocator);

                            const start_num = std.fmt.parseInt(i64, before, 10) catch 0;
                            const end_num = std.fmt.parseInt(i64, after, 10) catch 0;
                            const step: i64 = if (start_num <= end_num) 1 else -1;
                            var num = start_num;

                            while (true) {
                                const num_str = try std.fmt.allocPrint(allocator, "{d}", .{num});
                                const expanded = try std.mem.concat(allocator, u8, &.{ prefix, num_str, suffix });
                                try results.append(allocator, expanded);
                                if (num == end_num) break;
                                num += step;
                            }
                            return try results.toOwnedSlice(allocator);
                        }
                    }

                    // Parse comma-separated
                    var results: std.ArrayList([]const u8) = .empty;
                    errdefer results.deinit(allocator);

                    var seg_start: usize = 0;
                    var j: usize = 0;
                    while (j <= inner.len) {
                        if (j == inner.len or inner[j] == ',') {
                            const seg = inner[seg_start..j];
                            if (seg.len > 0) {
                                const expanded = try std.mem.concat(allocator, u8, &.{ prefix, seg, suffix });
                                try results.append(allocator, expanded);
                            }
                            seg_start = j + 1;
                        }
                        j += 1;
                    }
                    return try results.toOwnedSlice(allocator);
                }
            },
            else => {},
        }
        i += 1;
    }

    const result = try allocator.alloc([]const u8, 1);
    result[0] = try allocator.dupe(u8, pattern);
    return result;
}

// Directory Walking

/// Gitignore context that tracks rules from all visited directories
pub const GitignoreContext = struct {
    entries: std.ArrayList(GitignoreEntry),
    root_cwd: []const u8,

    pub fn init(root_cwd: []const u8) @This() {
        return .{
            .entries = .empty,
            .root_cwd = root_cwd,
        };
    }

    pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
        for (self.entries.items) |e| allocator.free(e.pattern);
        self.entries.deinit(allocator);
    }

    /// Load .gitignore from a directory and add its entries
    pub fn loadGitignoreForDir(
        self: *@This(),
        allocator: std.mem.Allocator,
        io: std.Io,
        dir_path: []const u8,
        source: ?DirSource,
    ) void {
        const gitignore_path = std.fs.path.join(allocator, &.{ dir_path, ".gitignore" }) catch return;
        defer allocator.free(gitignore_path);

        const content = if (source) |src|
            (src.readFn(src.ctx, allocator, io, gitignore_path) catch return) orelse return
        else
            readHostGitignore(allocator, io, gitignore_path) orelse return;

        var line_start: usize = 0;
        while (line_start < content.len) {
            const line_end = std.mem.indexOfScalarPos(u8, content, line_start, '\n') orelse content.len;
            const line = content[line_start..line_end];

            if (parseGitignoreLine(line)) |entry| {
                var owned_entry = entry;
                owned_entry.pattern = allocator.dupe(u8, entry.pattern) catch continue;
                self.entries.append(allocator, owned_entry) catch continue;
            }

            line_start = line_end + 1;
        }
        allocator.free(content);
    }

    /// Check if a path is ignored
    pub fn isIgnored(self: *const @This(), path: []const u8) bool {
        // Get relative path from root
        var rel_path: []const u8 = path;
        if (std.mem.startsWith(u8, path, self.root_cwd)) {
            var rest = path[self.root_cwd.len..];
            if (rest.len > 0 and rest[0] == '/') {
                rel_path = rest[1..];
            } else {
                rel_path = rest;
            }
        }

        for (self.entries.items) |entry| {
            if (entry.directory_only) continue;

            // Check basename and full path
            const basename = std.fs.path.basename(rel_path);
            if (gitignoreGlobMatch(entry.pattern, basename, false) or
                gitignoreGlobMatch(entry.pattern, rel_path, false))
            {
                return !entry.negated;
            }
        }

        return false;
    }
};

/// One directory's entries, as whichever substrate produced them.
pub const Listed = struct {
    name: []const u8,
    kind: ListKind,
};

pub const ListKind = enum { file, dir };

/// Where a walk's listings and its `.gitignore` reads come from: the host's own filesystem, or the guest under `--saas`.
pub const DirSource = struct {
    ctx: *const anyopaque,
    listFn: *const fn (
        ctx: *const anyopaque,
        allocator: std.mem.Allocator,
        io: std.Io,
        dir_abs: []const u8,
    ) anyerror![]Listed,
    /// The file's bytes, or null when it cannot be read — a directory with no readable `.gitignore` is not a failure, it just has no rules.
    readFn: *const fn (
        ctx: *const anyopaque,
        allocator: std.mem.Allocator,
        io: std.Io,
        abs: []const u8,
    ) anyerror!?[]u8,
};

fn freeListed(allocator: std.mem.Allocator, listed: []Listed) void {
    for (listed) |entry| allocator.free(entry.name);
    allocator.free(listed);
}

/// The host's own listing, in the same shape a guest listing arrives in.
fn listHostDir(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    follow: bool,
) ![]Listed {
    var dir: std.Io.Dir = if (std.fs.path.isAbsolute(dir_path))
        std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true, .follow_symlinks = follow }) catch return error.PathDoesNotExist
    else
        std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true, .follow_symlinks = follow }) catch return error.PathDoesNotExist;
    defer std.Io.Dir.close(dir, io);

    var out: std.ArrayList(Listed) = .empty;
    errdefer freeListed(allocator, out.items);
    var iter = dir.iterate();
    while (true) {
        const entry = iter.next(io) catch break orelse break;
        const owned = try allocator.dupe(u8, entry.name);
        try out.append(allocator, .{
            .name = owned,
            .kind = if (entry.kind == .directory) .dir else .file,
        });
    }
    return out.toOwnedSlice(allocator);
}

/// A `.gitignore`'s bytes from the host, or null when there is not one to read.
fn readHostGitignore(
    allocator: std.mem.Allocator,
    io: std.Io,
    gitignore_path: []const u8,
) ?[]u8 {
    const file: std.Io.File = if (std.fs.path.isAbsolute(gitignore_path))
        std.Io.Dir.openFileAbsolute(io, gitignore_path, .{}) catch return null
    else
        std.Io.Dir.cwd().openFile(io, gitignore_path, .{}) catch return null;
    defer file.close(io);
    return std.Io.Dir.cwd().readFileAlloc(io, gitignore_path, allocator, std.Io.Limit.limited(1024 * 64)) catch null;
}

fn walkDir(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    patterns: []const []const u8,
    opts: GlobOptions,
    results: *std.ArrayList([]const u8),
    depth: usize,
    gitignore_ctx: ?*GitignoreContext,
    source: ?DirSource,
    cancelled: *bool,
) void {
    if (opts.max_depth) |max| if (depth >= max) return;
    // The walk returns void and swallows its own errors, so a cancel is reported through `cancelled` and turned into `error.Cancelled` by the caller.
    if (opts.cancel) |hook| {
        if (hook.requested()) {
            cancelled.* = true;
            return;
        }
    }

    // One listing, whatever answered it: the loop below cannot tell the two substrates apart, which is the whole point of the seam.
    const listed = if (source) |src|
        src.listFn(src.ctx, allocator, io, dir_path) catch return
    else
        listHostDir(allocator, io, dir_path, opts.follow) catch return;
    defer freeListed(allocator, listed);

    // Load .gitignore for this directory if we have a gitignore context
    if (gitignore_ctx) |ctx| {
        ctx.loadGitignoreForDir(allocator, io, dir_path, source);
    }

    // Separate regular patterns from negation patterns
    var negation_patterns: std.ArrayList([]const u8) = .empty;
    var regular_patterns: std.ArrayList([]const u8) = .empty;
    defer negation_patterns.deinit(allocator);
    defer regular_patterns.deinit(allocator);

    for (patterns) |pat| {
        if (isNegationPattern(pat)) {
            negation_patterns.append(allocator, pat) catch continue;
        } else {
            regular_patterns.append(allocator, pat) catch continue;
        }
    }

    for (listed) |entry| {
        const name = entry.name;
        if (!opts.dot and name.len > 0 and name[0] == '.') continue;

        // Always skip the `.git` directory regardless of `opts.dot`.
        if (entry.kind == .dir and std.mem.eql(u8, name, ".git")) continue;

        const full_path = joinPath(allocator, dir_path, name) catch continue;

        // Check gitignore first
        const is_dir = entry.kind == .dir;
        if (gitignore_ctx) |ctx| {
            if (ctx.isIgnored(full_path)) {
                allocator.free(full_path);
                continue;
            }
        }

        // Check pattern match against name and full path
        var matches = false;
        var negated_match = false;
        for (regular_patterns.items) |pat| {
            if (globMatch(pat, name, opts.nocase) or globMatch(pat, full_path, opts.nocase)) {
                matches = true;
                break;
            }
        }

        // Check negation patterns - if ANY negation pattern matches, this file is excluded
        if (negation_patterns.items.len > 0) {
            for (negation_patterns.items) |pat| {
                const inner = getNegationContent(pat);
                if (globMatch(inner, name, opts.nocase) or globMatch(inner, full_path, opts.nocase)) {
                    negated_match = true;
                    break;
                }
            }

            // If no regular patterns, negation means exclude files that match the pattern If has regular patterns, negation means exclude only if regular pattern also matches
            if (regular_patterns.items.len > 0) {
                // Regular patterns exist - negation only excludes if also matched by regular pattern
                matches = matches and !negated_match;
            } else {
                // No regular patterns - negate means find all that DON'T match
                matches = !negated_match;
            }
        }

        if (matches) {
            const include = (!opts.nodir or !is_dir) and (!opts.onlydir or is_dir);
            if (include) {
                results.append(allocator, allocator.dupe(u8, full_path) catch continue) catch continue;
            }
        }

        if (is_dir) {
            // Build the list of patterns that the "normal recursive descent" will pass down.
            var unconsumed: std.ArrayList([]const u8) = .empty;
            defer unconsumed.deinit(allocator);

            for (regular_patterns.items) |pat| {
                var consumed = false;
                var pat_idx: usize = 0;

                // Skip the prefix-aware logic entirely for wildcard first segments.
                {
                    const first_slash = std.mem.indexOfScalar(u8, pat, '/') orelse pat.len;
                    const first_seg = pat[0..first_slash];
                    if (isWildcardPattern(first_seg)) {
                        unconsumed.append(allocator, pat) catch continue;
                        continue;
                    }
                }

                while (pat_idx < pat.len) {
                    const remaining_pat = pat[pat_idx..];
                    const slash_idx = std.mem.indexOfScalar(u8, remaining_pat, '/') orelse remaining_pat.len;
                    const dir_part = remaining_pat[0..slash_idx];

                    if (globMatch(dir_part, name, opts.nocase)) {
                        // Matched a literal prefix segment — recurse with the prefix-stripped pattern and mark this pattern as consumed (do NOT also re-apply the full pattern via
                        const next_idx = pat_idx + slash_idx + 1;
                        if (next_idx < pat.len) {
                            const remaining_pattern = pat[next_idx..];

                            if (remaining_pattern.len >= 2 and
                                remaining_pattern[0] == '*' and
                                remaining_pattern[1] == '*')
                            {
                                // Recursive "**" suffix — recurse with the inner pattern.
                                var inner_start: usize = 2;
                                if (inner_start < remaining_pattern.len and
                                    remaining_pattern[inner_start] == '/')
                                {
                                    inner_start += 1;
                                }
                                const inner_pattern =
                                    if (inner_start < remaining_pattern.len)
                                        remaining_pattern[inner_start..]
                                    else
                                        "*";

                                var new_patterns: std.ArrayList([]const u8) = .empty;
                                new_patterns.append(allocator, inner_pattern) catch break;
                                walkDir(allocator, io, full_path, new_patterns.items, opts, results, depth + 1, gitignore_ctx, source, cancelled);
                                new_patterns.deinit(allocator);
                            } else {
                                // Non-recursive suffix — recurse with it.
                                var new_patterns: std.ArrayList([]const u8) = .empty;
                                new_patterns.append(allocator, remaining_pattern) catch break;
                                walkDir(allocator, io, full_path, new_patterns.items, opts, results, depth + 1, gitignore_ctx, source, cancelled);
                                new_patterns.deinit(allocator);
                            }
                        } else {
                            // Pattern ends with the matched directory name — this directory itself matches; recurse to check children.
                            if (pat[pat_idx + slash_idx - 1] != '*') {
                                walkDir(allocator, io, full_path, patterns, opts, results, depth + 1, gitignore_ctx, source, cancelled);
                            }
                        }
                        consumed = true;
                        break;
                    } else {
                        pat_idx += slash_idx + 1;
                        if (pat_idx > pat.len) break;
                    }
                }

                if (!consumed) {
                    unconsumed.append(allocator, pat) catch continue;
                }
            }

            // Always include negation patterns in the fallback recursion — they have no leading directory prefix and must be re-applied at every level.
            for (negation_patterns.items) |pat| {
                unconsumed.append(allocator, pat) catch continue;
            }

            // Fallback recursion with the unconsumed patterns only.
            if (unconsumed.items.len > 0) {
                walkDir(allocator, io, full_path, unconsumed.items, opts, results, depth + 1, gitignore_ctx, source, cancelled);
            }
        }
        allocator.free(full_path);
    }
}

// Glob Options

pub const GlobOptions = struct {
    dot: bool = true,
    nocase: bool = false,
    nodir: bool = false,
    follow: bool = false,
    onlydir: bool = false,
    max_depth: ?usize = null,
    /// Polled once per directory entry — a walk over a huge tree is the long part of `glob`, and it is all in-process, so the Stop button has to be asked from inside …
    cancel: ?shell_tool.CancelHook = null,
};

// Main Glob Execution

pub fn executeGlob(allocator: std.mem.Allocator, io: std.Io, input: GlobInput) !GlobResult {
    return executeGlobWith(allocator, io, input, null);
}

/// The same walk, with the substrate that answers its listings chosen by the caller.
pub fn executeGlobWith(
    allocator: std.mem.Allocator,
    io: std.Io,
    input: GlobInput,
    source: ?DirSource,
) !GlobResult {
    return executeGlobWithCancel(allocator, io, input, source, null);
}

/// `executeGlobWith` plus the Stop button.
pub fn executeGlobWithCancel(
    allocator: std.mem.Allocator,
    io: std.Io,
    input: GlobInput,
    source: ?DirSource,
    cancel_hook: ?shell_tool.CancelHook,
) !GlobResult {
    // ---- Up-front input validation (BEFORE expandBraces / walk) ----
    if (input.pattern.len == 0) return error.EmptyPattern;

    // The LLM chooses `path`; on Windows a malformed NT name panics the process inside std's Io backend rather than failing this call.
    if (input.path.len > 0) {
        if (invalidPathReason(input.path)) |reason| {
            std.log.debug("glob rejected path: {s}", .{reason});
            return error.InvalidPath;
        }
    }

    // Whitespace-only pattern check.
    {
        var has_non_ws = false;
        for (input.pattern) |c| {
            if (c != ' ' and c != '\t' and c != '\n' and c != '\r') {
                has_non_ws = true;
                break;
            }
        }
        if (!has_non_ws) return error.WhitespaceOnlyPattern;
    }

    // NUL byte check — expandBraces would silently corrupt the pattern.
    for (input.pattern) |c| if (c == 0) return error.PatternContainsNulByte;

    // Path existence + dir check.
    if (source) |src| {
        // Asking the guest for the listing IS the existence check there: the walk would otherwise find out only after the patterns were built.
        const probe = src.listFn(src.ctx, allocator, io, input.path) catch return error.PathDoesNotExist;
        freeListed(allocator, probe);
    } else {
        const verify_dir: std.Io.Dir = if (std.fs.path.isAbsolute(input.path))
            std.Io.Dir.openDirAbsolute(io, input.path, .{}) catch return error.PathDoesNotExist
        else
            std.Io.Dir.cwd().openDir(io, input.path, .{}) catch return error.PathDoesNotExist;
        std.Io.Dir.close(verify_dir, io);
    }

    // file_type strict validation.
    if (input.file_type) |ft| {
        const ok = std.mem.eql(u8, ft, "f") or
            std.mem.eql(u8, ft, "file") or
            std.mem.eql(u8, ft, "d") or
            std.mem.eql(u8, ft, "directory");
        if (!ok) return error.InvalidFileType;
    }

    // max_results validation.
    if (input.max_results) |mr| if (mr == 0) return error.InvalidMaxResults;

    // Brace expansion (also handles `{...}` detection up-front).
    const expanded = try expandBraces(input.pattern, allocator);
    defer {
        for (expanded) |e| allocator.free(e);
        allocator.free(expanded);
    }

    // Build options
    const opts = GlobOptions{
        .dot = input.hidden,
        .nocase = input.ignore_case,
        .follow = input.follow,
        .nodir = if (input.file_type) |ft| std.mem.eql(u8, ft, "f") or std.mem.eql(u8, ft, "file") else false,
        .onlydir = if (input.file_type) |ft| std.mem.eql(u8, ft, "d") or std.mem.eql(u8, ft, "directory") else false,
        .max_depth = DEFAULT_MAX_DEPTH,
        .cancel = cancel_hook,
    };

    // Walk directory
    var results: std.ArrayList([]const u8) = .empty;
    // Declaration ORDER is the cleanup order: defers run in reverse, so the backing slice is released LAST — iterating it after `deinit` (a slice that was just …
    defer results.deinit(allocator);
    errdefer {
        for (results.items) |r| allocator.free(r);
    }

    // Create gitignore context only when respect_ignore_files is true. walkDir's gitignore_ctx slot is already nullable; the if-guards inside walkDir (lines 677-678 …
    var gitignore_ctx_holder: ?GitignoreContext = if (input.respect_ignore_files)
        GitignoreContext.init(input.path)
    else
        null;
    defer if (gitignore_ctx_holder) |*c| c.deinit(allocator);
    const gitignore_ctx: ?*GitignoreContext = if (gitignore_ctx_holder) |*c| c else null;

    var cancelled = false;
    walkDir(allocator, io, input.path, expanded, opts, &results, 0, gitignore_ctx, source, &cancelled);
    // `errdefer` above frees every collected match; a cancelled walk has no answer to give, so it must not fall through to the offset/limit logic.
    if (cancelled) return error.Cancelled;

    // Apply offset and limit.
    const total = results.items.len;
    const offset = input.offset orelse 0;
    // Treat max_results=0 as "no limit" (same as null)
    const max_res = @min(input.max_results orelse DEFAULT_MAX_RESULTS, MAX_RECOMMENDED_RESULTS);
    const effective_max = if (max_res == 0) DEFAULT_MAX_RESULTS else max_res;
    const start = @min(offset, total);
    const end = @min(start + effective_max, total);

    // Free the offset-skipped range (results.items[0..start]).
    if (start > 0) {
        for (results.items[0..start]) |r| allocator.free(r);
    }

    var matches = std.ArrayList(GlobMatch).empty;
    errdefer {
        for (matches.items) |m| allocator.free(m.path);
        matches.deinit(allocator);
    }

    // Transfer ownership of the kept range (results.items[start..end]) into `matches[i].path` so the dups get freed by `result.deinit`.
    for (results.items[start..end]) |r| {
        try matches.append(allocator, .{ .path = r });
    }

    // Free the count-truncated range (results.items[end..total]).
    if (end < total) {
        for (results.items[end..total]) |r| allocator.free(r);
    }

    const truncated = if (total > end) total - end else 0;

    return GlobResult{
        .matches = matches,
        .truncated_count = truncated,
        .total_found = total,
        .offset_applied = offset,
    };
}

// Output Formatting

/// JSON payload mirrors the old `<glob_summary>` attributes 1:1: `pattern`, `total`, `returned`, `offset`, `truncated` and `truncated_by_size`, plus `files` (one …
pub const GlobJSON = struct {
    pattern: []const u8,
    total: usize,
    returned: usize,
    offset: usize,
    truncated: usize,
    truncated_by_size: bool,
    files: [][]const u8,
    warning: ?[]const u8 = null,
};

pub fn toJSONSuccess(allocator: std.mem.Allocator, result: GlobResult, pattern: []const u8) ![]const u8 {
    const clean_pattern = try helpers.sanitize_control_chars(allocator, pattern);
    defer allocator.free(clean_pattern);

    var files = std.ArrayList([]const u8).empty;
    defer files.deinit(allocator);

    var byte_count: usize = 0;
    var truncated_by_size_now = false;

    for (result.matches.items) |m| {
        if (byte_count + m.path.len > DEFAULT_MAX_OUTPUT_BYTES and files.items.len > 0) {
            truncated_by_size_now = true;
            break;
        }
        try files.append(allocator, m.path);
        byte_count += m.path.len;
    }

    const total_truncated = result.truncated_count + (result.matches.items.len - files.items.len);
    var owned_warning: ?[]u8 = null;
    defer if (owned_warning) |w| allocator.free(w);
    const warning: ?[]const u8 = if (files.items.len == 0)
        "No files found matching the glob pattern."
    else if (total_truncated > 0) blk: {
        owned_warning = if (truncated_by_size_now)
            try std.fmt.allocPrint(allocator, "{d} files truncated by output size (>{d} bytes). Use more specific patterns to reduce output.", .{ total_truncated, DEFAULT_MAX_OUTPUT_BYTES })
        else
            try std.fmt.allocPrint(allocator, "{d} files truncated. Use more specific patterns or pagination.", .{total_truncated});
        break :blk owned_warning;
    } else null;

    return try std.json.Stringify.valueAlloc(allocator, GlobJSON{
        .pattern = clean_pattern,
        .total = result.total_found,
        .returned = files.items.len,
        .offset = result.offset_applied,
        .truncated = total_truncated,
        .truncated_by_size = truncated_by_size_now,
        .files = files.items,
        .warning = warning,
    }, .{});
}

pub const glob_tool_system_prompt =
    \\## Glob Tool — Behavior
    \\Use `glob` to find files by pattern (e.g. `**/*.zig`, `*.ts`).
    \\- `cwd` is REQUIRED: the absolute directory this call works in. `path` is the directory to search, absolute or relative to `cwd` (default: `cwd` itself).
    \\- Respects `.gitignore` by default. Set `respect_ignore_files=false` to include ignored files.
    \\- Use to discover files by name before reading them.
    \\
;

pub const glob_tool = AgentTool{
    .type = "function",
    .function = .{
        .name = "glob",
        .description =
        \\Find files by glob pattern (e.g. `**/*.ts`). Respects .gitignore/.ignore/.rgignore; `respect_ignore_files=false` includes ignored paths (node_modules/, build/, .git/, etc.). Hidden files are excluded unless `hidden=true`. Use it to find files by name before reading them.
        \\
        \\Returns {pattern, files, total, returned, truncated}.
        ,
        .parameters = .{
            .type = "object",
            .properties = &.{
                .{
                    .name = "pattern",
                    .type = "string",
                    .description = "Glob pattern. `*` any except `/`, `**` any incl `/`, `?` one char, `[abc]` class, `{a,b,c}` alternates, `{1..5}` range. Default: \"*\"",
                },
                .{
                    .name = "path",
                    .type = "string",
                    .description = "Directory to search. Absolute, or relative to `cwd`. Default: `cwd` itself.",
                },
                .{
                    .name = "cwd",
                    .type = "string",
                    .description = "REQUIRED. Absolute path to the directory this call works in. Pass the tree you are editing (your worktree root, NOT the server's directory).",
                },
                .{
                    .name = "max_results",
                    .type = "number",
                    .description = "Max results (default: 100, max: 500)",
                },
                .{
                    .name = "offset",
                    .type = "number",
                    .description = "Skip first N results.",
                },
                .{
                    .name = "hidden",
                    .type = "boolean",
                    .description = "Include hidden files (dotfiles). Default: false",
                },
                .{
                    .name = "ignore_case",
                    .type = "boolean",
                    .description = "Case-insensitive matching. Default: false",
                },
                .{
                    .name = "file_type",
                    .type = "string",
                    .description = "Filter by type: \"f\"=files, \"d\"=directories",
                },
                .{
                    .name = "follow",
                    .type = "boolean",
                    .description = "Follow symlinks. Default: false",
                },
                .{
                    .name = "respect_ignore_files",
                    .type = "boolean",
                    .description = "Respect .gitignore/.ignore/.rgignore. Default: true; false lists gitignored paths (node_modules/, build/, .git/, etc.).",
                },
                .{
                    .name = "cwd",
                    .type = "string",
                    .description = "REQUIRED. Absolute path to the directory this call works in. Pass the tree you are editing (your worktree root, NOT the server's directory).",
                },
            },
            .required = &.{"cwd"},
        },
        .system_prompt = glob_tool_system_prompt,
    },
};

// Test Compatibility Aliases (snake_case names for backward compatibility)

const testing = std.testing;
