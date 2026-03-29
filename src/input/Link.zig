//! A link is a clickable element that can be used to trigger some action.
//! A link is NOT just a URL that opens in a browser. A link is any generic
//! regular expression match over terminal text that can trigger various
//! action types.
const Link = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const oni = @import("oniguruma");
const c = oni.c.c;
const Mods = @import("key.zig").Mods;
const Uri = std.Uri;

/// The regular expression that will be used to match the link. Ownership
/// of this memory is up to the caller. The link will never free this memory.
regex: []const u8,

/// The action that will be triggered when the link is clicked.
action: Action,

/// The situations in which the link will be highlighted. A link is only
/// clickable by the mouse when it is highlighted, so this also controls
/// when the link is clickable.
highlight: Highlight,

/// Internal marker for built-in links that should not be serialized
/// back out as user-provided config.
built_in: bool = false,

pub const Action = union(enum) {
    /// Open the full matched value using the default open program.
    /// For example, on macOS this is "open" and on Linux this is "xdg-open".
    ///
    /// When null, the matched text itself is opened. When set, the value
    /// is treated as a target template that is expanded from regex captures.
    open: ?[]const u8,

    /// Open the OSC8 hyperlink under the mouse position. _-prefixed means
    /// this can't be user-specified, it's only used internally.
    _open_osc8: void,
};

pub const Highlight = union(enum) {
    /// Always highlight the link.
    always: void,

    /// Only highlight the link when the mouse is hovering over it.
    hover: void,

    /// Highlight anytime the given mods are pressed, either when
    /// hovering or always. For always, all links will be highlighted
    /// when the mods are pressed regardless of if the mouse is hovering
    /// over them.
    ///
    /// Note that if "shift" is specified here, this will NEVER match in
    /// TUI programs that capture mouse events. "Shift" with mouse capture
    /// escapes the mouse capture but strips the "shift" so it can't be
    /// detected.
    always_mods: Mods,
    hover_mods: Mods,
};

/// Returns a new oni.Regex that can be used to match the link.
pub fn oniRegex(self: *const Link) !oni.Regex {
    return try oni.Regex.init(
        self.regex,
        .{},
        oni.Encoding.utf8,
        oni.Syntax.default,
        null,
    );
}

/// Deep clone the link.
pub fn clone(self: *const Link, alloc: Allocator) Allocator.Error!Link {
    return .{
        .regex = try alloc.dupe(u8, self.regex),
        .action = switch (self.action) {
            .open => |target| .{ .open = if (target) |v| try alloc.dupe(u8, v) else null },
            ._open_osc8 => .{ ._open_osc8 = {} },
        },
        .highlight = self.highlight,
        .built_in = self.built_in,
    };
}

/// Check if two links are equal.
pub fn equal(self: *const Link, other: *const Link) bool {
    return actionEqual(self.action, other.action) and
        self.built_in == other.built_in and
        std.meta.eql(self.highlight, other.highlight) and
        std.mem.eql(u8, self.regex, other.regex);
}

fn actionEqual(a: Action, b: Action) bool {
    return switch (a) {
        .open => |a_target| switch (b) {
            .open => |b_target| {
                if (a_target == null and b_target == null) return true;
                if (a_target == null or b_target == null) return false;
                return std.mem.eql(u8, a_target.?, b_target.?);
            },
            else => false,
        },
        ._open_osc8 => b == ._open_osc8,
    };
}

pub const TargetTemplateError = error{
    InvalidPlaceholder,
    UnknownCapture,
};

const EncodingContext = enum {
    raw,
    escaped,
    path,
    query,
    fragment,
};

pub fn expandOpenTarget(
    alloc: Allocator,
    regex: *const oni.Regex,
    region: *const oni.Region,
    source: []const u8,
    template: []const u8,
) (Allocator.Error || TargetTemplateError || error{WriteFailed})![:0]const u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    var uri_state = UriTemplateState.init(template);
    var i: usize = 0;
    while (i < template.len) {
        const placeholder = (try nextPlaceholder(template, i)) orelse {
            try out.writer.writeByte(template[i]);
            uri_state.advance(template[i]);
            i += 1;
            continue;
        };

        try out.writer.writeAll(template[i..placeholder.start]);
        for (template[i..placeholder.start]) |ch| uri_state.advance(ch);

        const replacement = try captureSlice(regex, region, source, placeholder.key);
        try writeReplacement(&out.writer, replacement, uri_state.context());

        i = placeholder.end;
    }

    return try out.toOwnedSliceSentinel(0);
}

pub fn validateOpenTargetTemplate(
    regex: *const oni.Regex,
    template: []const u8,
) TargetTemplateError!void {
    var i: usize = 0;
    while (i < template.len) {
        const placeholder = (try nextPlaceholder(template, i)) orelse {
            i += 1;
            continue;
        };

        _ = try validateCaptureKey(regex, placeholder.key);
        i = placeholder.end;
    }
}

fn captureSlice(
    regex: *const oni.Regex,
    region: *const oni.Region,
    source: []const u8,
    key: []const u8,
) TargetTemplateError![]const u8 {
    const group_idx = try captureIndex(regex, region, key);

    const starts = region.starts();
    const ends = region.ends();
    if (group_idx >= starts.len or group_idx >= ends.len) return error.UnknownCapture;

    const start_raw = starts[group_idx];
    const end_raw = ends[group_idx];
    if (start_raw < 0 or end_raw < 0) return "";

    const start: usize = @intCast(start_raw);
    const end: usize = @intCast(end_raw);
    if (start > end or end > source.len) return error.UnknownCapture;
    return source[start..end];
}

fn captureIndex(
    regex: *const oni.Regex,
    region: *const oni.Region,
    key: []const u8,
) TargetTemplateError!usize {
    if (key.len == 0) return error.InvalidPlaceholder;

    return std.fmt.parseUnsigned(usize, key, 10) catch named: {
        const backref = c.onig_name_to_backref_number(
            regex.value,
            key.ptr,
            key.ptr + key.len,
            @constCast(@ptrCast(region)),
        );
        if (backref < 0) return error.UnknownCapture;
        break :named @as(usize, @intCast(backref));
    };
}

fn validateCaptureKey(
    regex: *const oni.Regex,
    key: []const u8,
) TargetTemplateError!void {
    if (key.len == 0) return error.InvalidPlaceholder;

    if (std.fmt.parseUnsigned(usize, key, 10)) |group_idx| {
        const capture_count = c.onig_number_of_captures(regex.value);
        if (capture_count < 0) return error.UnknownCapture;
        if (group_idx > @as(usize, @intCast(capture_count))) return error.UnknownCapture;
        return;
    } else |_| {}

    var nums: [*c]c_int = null;
    const count = c.onig_name_to_group_numbers(
        regex.value,
        key.ptr,
        key.ptr + key.len,
        &nums,
    );
    if (count <= 0) return error.UnknownCapture;
}

const Placeholder = struct {
    start: usize,
    end: usize,
    key: []const u8,
};

fn nextPlaceholder(
    template: []const u8,
    start: usize,
) TargetTemplateError!?Placeholder {
    const open_idx = std.mem.indexOfScalarPos(u8, template, start, '{') orelse return null;
    const close_idx = std.mem.indexOfScalarPos(u8, template, open_idx + 1, '}') orelse {
        return error.InvalidPlaceholder;
    };
    if (close_idx == open_idx + 1) return error.InvalidPlaceholder;
    return .{
        .start = open_idx,
        .end = close_idx + 1,
        .key = template[open_idx + 1 .. close_idx],
    };
}

fn writeReplacement(
    writer: *std.Io.Writer,
    replacement: []const u8,
    context: EncodingContext,
) !void {
    const component: Uri.Component = .{ .raw = replacement };
    switch (context) {
        .raw => try writer.writeAll(replacement),
        .escaped => try component.formatEscaped(writer),
        .path => try component.formatPath(writer),
        .query => try component.formatQuery(writer),
        .fragment => try component.formatFragment(writer),
    }
}

const UriTemplateState = struct {
    const Self = @This();

    uri_like: bool,
    in_authority: bool = false,
    encoding: EncodingContext = .raw,

    fn init(template: []const u8) Self {
        const scheme_end = schemeEnd(template) orelse return .{ .uri_like = false };
        const has_authority = std.mem.startsWith(u8, template[scheme_end + 1 ..], "//");
        return .{
            .uri_like = true,
            .in_authority = has_authority,
            .encoding = if (has_authority) .escaped else .path,
        };
    }

    fn context(self: Self) EncodingContext {
        return self.encoding;
    }

    fn advance(self: *Self, ch: u8) void {
        if (!self.uri_like) return;

        switch (self.encoding) {
            .query => {
                if (ch == '#') self.encoding = .fragment;
            },
            .fragment => {},
            .escaped => {
                if (self.in_authority) {
                    switch (ch) {
                        '/' => {
                            self.in_authority = false;
                            self.encoding = .path;
                        },
                        '?' => {
                            self.in_authority = false;
                            self.encoding = .query;
                        },
                        '#' => {
                            self.in_authority = false;
                            self.encoding = .fragment;
                        },
                        else => {},
                    }
                } else switch (ch) {
                    '?' => self.encoding = .query,
                    '#' => self.encoding = .fragment,
                    else => {},
                }
            },
            .path => switch (ch) {
                '?' => self.encoding = .query,
                '#' => self.encoding = .fragment,
                else => {},
            },
            .raw => {},
        }
    }
};

fn schemeEnd(template: []const u8) ?usize {
    const colon_idx = std.mem.indexOfScalar(u8, template, ':') orelse return null;
    if (colon_idx == 0) return null;
    if (!std.ascii.isAlphabetic(template[0])) return null;
    for (template[1..colon_idx]) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '+' and ch != '-' and ch != '.') {
            return null;
        }
    }
    return colon_idx;
}

test "expandOpenTarget named captures" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const source = "/tmp/demo.txt:12:34";
    var regex = try oni.Regex.init(
        "(?<file>/[^\\s:]+):(?<line>\\d+)(?::(?<col>\\d+))?",
        .{},
        oni.Encoding.utf8,
        oni.Syntax.default,
        null,
    );
    defer regex.deinit();

    var region = try regex.search(source, .{});
    defer region.deinit();

    const expanded = try expandOpenTarget(
        alloc,
        &regex,
        &region,
        source,
        "https://example.com/?file={file}&line={line}&col={col}",
    );
    defer alloc.free(expanded);

    try testing.expectEqualStrings(
        "https://example.com/?file=%2Ftmp%2Fdemo.txt&line=12&col=34",
        expanded,
    );
}

test "expandOpenTarget missing optional capture becomes empty string" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const source = "/tmp/demo.txt:56";
    var regex = try oni.Regex.init(
        "(?<file>/[^\\s:]+):(?<line>\\d+)(?::(?<col>\\d+))?",
        .{},
        oni.Encoding.utf8,
        oni.Syntax.default,
        null,
    );
    defer regex.deinit();

    var region = try regex.search(source, .{});
    defer region.deinit();

    const expanded = try expandOpenTarget(
        alloc,
        &regex,
        &region,
        source,
        "https://example.com/?file={file}&line={line}&col={col}",
    );
    defer alloc.free(expanded);

    try testing.expectEqualStrings(
        "https://example.com/?file=%2Ftmp%2Fdemo.txt&line=56&col=",
        expanded,
    );
}

test "expandOpenTarget percent-encodes query values" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const source = "/tmp/a b&c#.txt:12";
    var regex = try oni.Regex.init(
        "(?<file>/.+):(?<line>\\d+)",
        .{},
        oni.Encoding.utf8,
        oni.Syntax.default,
        null,
    );
    defer regex.deinit();

    var region = try regex.search(source, .{});
    defer region.deinit();

    const expanded = try expandOpenTarget(
        alloc,
        &regex,
        &region,
        source,
        "https://example.com/?file={file}&line={line}",
    );
    defer alloc.free(expanded);

    try testing.expectEqualStrings(
        "https://example.com/?file=%2Ftmp%2Fa%20b%26c%23.txt&line=12",
        expanded,
    );
}

test "expandOpenTarget preserves raw non-uri targets" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const source = "/tmp/a b.txt:12";
    var regex = try oni.Regex.init(
        "(?<file>/.+):(?<line>\\d+)",
        .{},
        oni.Encoding.utf8,
        oni.Syntax.default,
        null,
    );
    defer regex.deinit();

    var region = try regex.search(source, .{});
    defer region.deinit();

    const expanded = try expandOpenTarget(
        alloc,
        &regex,
        &region,
        source,
        "/tmp/open {file} {line}",
    );
    defer alloc.free(expanded);

    try testing.expectEqualStrings(
        "/tmp/open /tmp/a b.txt 12",
        expanded,
    );
}

test "validateOpenTargetTemplate rejects unknown placeholder" {
    var regex = try oni.Regex.init(
        "(?<file>/[^\\s:]+):(?<line>\\d+)",
        .{},
        oni.Encoding.utf8,
        oni.Syntax.default,
        null,
    );
    defer regex.deinit();

    try std.testing.expectError(
        error.UnknownCapture,
        validateOpenTargetTemplate(&regex, "https://example.com/?file={path}&line={line}"),
    );
}

test "validateOpenTargetTemplate rejects malformed placeholder" {
    var regex = try oni.Regex.init(
        "(?<file>/[^\\s:]+):(?<line>\\d+)",
        .{},
        oni.Encoding.utf8,
        oni.Syntax.default,
        null,
    );
    defer regex.deinit();

    try std.testing.expectError(
        error.InvalidPlaceholder,
        validateOpenTargetTemplate(&regex, "https://example.com/?file={file&line={line}"),
    );
}
