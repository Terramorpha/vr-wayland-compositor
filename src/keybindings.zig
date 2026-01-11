const std = @import("std");

const wl = @import("wayland").server.wl;
const xkb = @import("xkbcommon");

pub const Modifier = enum {
    left_alt,
    right_alt,
    left_ctrl,
    right_ctrl,
    left_shift,
    right_shift,
};

pub const Key = struct {
    modifiers: std.EnumSet(Modifier),
    keysym: xkb.Keysym,

    pub fn eql(a: Key, b: Key) bool {
        return a.keysym == b.keysym and a.modifiers.bits.mask == b.modifiers.bits.mask;
    }
};

pub const Action = enum {
    quit,
    close_focused,
    spawn_terminal,

    // Movement (continuous)
    move_forward,
    move_back,
    move_left,
    move_right,
    look_up,
    look_down,
    look_left,
    look_right,
};

pub const Node = struct {
    entries: []const Entry,

    pub fn match(self: *const Node, key: Key) ?Continuation {
        for (self.entries) |entry| {
            if (entry.key.eql(key)) {
                return entry.cont;
            }
        }
        return null;
    }

    pub fn depth(self: Node) usize {
        var o: usize = 0;

        for (self.entries) |e| {
            switch (e.cont) {
                .action => {},
                .node => |n| {
                    o = @max(o, n.depth());
                },
            }
        }

        return o + 1;
    }
};

pub const Entry = struct {
    key: Key,
    cont: Continuation,
};

pub const Continuation = union(enum) {
    node: *const Node,
    action: Action,
};

pub const BufferedEvent = struct {
    keycode: u32,
    state: wl.Keyboard.KeyState,
    time_msec: u32,
};

pub const KeybindState = struct {
    allocator: std.mem.Allocator,
    root: *const Node,
    current: *const Node,
    buffer: std.ArrayList(BufferedEvent),

    pub fn init(allocator: std.mem.Allocator, root: *const Node) !KeybindState {
        const depth = root.depth();

        const buffer: std.ArrayList(BufferedEvent) = try .initCapacity(allocator, depth);

        return .{
            .allocator = allocator,
            .root = root,
            .current = root,
            .buffer = buffer,
        };
    }

    pub const FeedResult = union(enum) {
        /// Key matched, continue waiting or action triggered
        consumed: ?Action,
        /// No match - flush these events to client, including the current one
        forward: []const BufferedEvent,
    };

    pub fn feed(
        self: *KeybindState,
        key: Key,
        keycode: u32,
        state: wl.Keyboard.KeyState,
        time_msec: u32,
    ) FeedResult {
        // Always forward releases
        if (state == .released) {
            return .{ .forward = &.{.{
                .keycode = keycode,
                .state = .released,
                .time_msec = time_msec,
            }} };
        }

        // Try to match in current node
        if (self.current.match(key)) |cont| {
            switch (cont) {
                .node => |next_node| {
                    // Matched intermediate node, buffer and continue
                    self.buffer.appendAssumeCapacity(.{
                        .keycode = keycode,
                        .state = .pressed,
                        .time_msec = time_msec,
                    });
                    self.current = next_node;
                    return .{ .consumed = null };
                },
                .action => |action| {
                    // Matched action, reset and return it
                    self.reset();
                    return .{ .consumed = action };
                },
            }
        } else {
            // No match - flush buffer + this key to client
            self.buffer.appendAssumeCapacity(.{
                .keycode = keycode,
                .state = .pressed,
                .time_msec = time_msec,
            });
            const events = self.buffer.items;
            self.reset();
            return .{ .forward = events };
        }
    }

    pub fn reset(self: *KeybindState) void {
        self.current = self.root;
        self.buffer.clearRetainingCapacity();
    }

    /// Check if we're mid-sequence (for UI indication)
    pub fn isPartial(self: *const KeybindState) bool {
        return self.current != self.root;
    }
};

// Example tree definition (comptime)
pub const default_bindings = blk: {
    const alt_mods = std.EnumSet(Modifier).initMany(&.{ .left_alt, .right_alt });
    const ctrl_mods = std.EnumSet(Modifier).initMany(&.{ .left_ctrl, .right_ctrl });

    // C-x subtree
    const cx_node = Node{
        .entries = &.{
            .{ .key = .{ .modifiers = ctrl_mods, .keysym = .c }, .cont = .{ .action = .quit } }, // C-x C-c = quit
            .{ .key = .{ .modifiers = .{}, .keysym = .k }, .cont = .{ .action = .close_focused } }, // C-x k = close
        },
    };

    // Root
    break :blk Node{
        .entries = &.{
            // C-x prefix
            .{ .key = .{ .modifiers = ctrl_mods, .keysym = .x }, .cont = .{ .node = &cx_node } },

            // Alt+movement (direct)
            .{ .key = .{ .modifiers = alt_mods, .keysym = .w }, .cont = .{ .action = .move_forward } },
            .{ .key = .{ .modifiers = alt_mods, .keysym = .s }, .cont = .{ .action = .move_back } },
            .{ .key = .{ .modifiers = alt_mods, .keysym = .a }, .cont = .{ .action = .move_left } },
            .{ .key = .{ .modifiers = alt_mods, .keysym = .d }, .cont = .{ .action = .move_right } },
            .{ .key = .{ .modifiers = alt_mods, .keysym = .i }, .cont = .{ .action = .look_up } },
            .{ .key = .{ .modifiers = alt_mods, .keysym = .k }, .cont = .{ .action = .look_down } },
            .{ .key = .{ .modifiers = alt_mods, .keysym = .j }, .cont = .{ .action = .look_left } },
            .{ .key = .{ .modifiers = alt_mods, .keysym = .l }, .cont = .{ .action = .look_right } },

            // Alt+Return = terminal
            .{ .key = .{ .modifiers = alt_mods, .keysym = .Return }, .cont = .{ .action = .spawn_terminal } },
        },
    };
};

test {
    std.testing.refAllDeclsRecursive(@This());
}
