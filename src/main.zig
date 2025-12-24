const std = @import("std");
const posix = std.posix;

const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const xkb = @import("xkbcommon");

const gl = @cImport({
    @cInclude("GLES2/gl2.h");
    @cInclude("GLES2/gl2ext.h");
});

const egl = @cImport({
    @cInclude("EGL/egl.h");
});

const drm = @cImport({
    @cInclude("drm/drm_fourcc.h");
});

const gpa = std.heap.c_allocator;

// Define GL_BGRA_EXT if not available
const GL_BGRA_EXT: c_uint = 0x80E1;

pub fn main() anyerror!void {
    wlr.log.init(.debug, null);

    var server: Server = undefined;
    try server.init();
    defer server.deinit();

    var buf: [11]u8 = undefined;
    const socket = try server.wl_server.addSocketAuto(&buf);

    if (std.os.argv.len >= 2) {
        const cmd = std.mem.span(std.os.argv[1]);
        var child = std.process.Child.init(&[_][]const u8{ "/bin/sh", "-c", cmd }, gpa);
        var env_map = try std.process.getEnvMap(gpa);
        defer env_map.deinit();
        try env_map.put("WAYLAND_DISPLAY", socket);
        child.env_map = &env_map;
        try child.spawn();
    }

    try server.backend.start();

    std.log.info("Running compositor on WAYLAND_DISPLAY={s}", .{socket});
    server.wl_server.run();
}

const Server = struct {
    wl_server: *wl.Server,
    backend: *wlr.Backend,
    renderer: *wlr.Renderer,
    allocator: *wlr.Allocator,
    output_layout: *wlr.OutputLayout,
    new_output: wl.Listener(*wlr.Output) = .init(newOutput),
    xdg_shell: *wlr.XdgShell,
    new_xdg_toplevel: wl.Listener(*wlr.XdgToplevel) = .init(newXdgToplevel),
    new_xdg_popup: wl.Listener(*wlr.XdgPopup) = .init(newXdgPopup),
    toplevels: wl.list.Head(Toplevel, .link) = undefined,
    seat: *wlr.Seat,
    new_input: wl.Listener(*wlr.InputDevice) = .init(newInput),
    request_set_cursor: wl.Listener(*wlr.Seat.event.RequestSetCursor) = .init(requestSetCursor),
    request_set_selection: wl.Listener(*wlr.Seat.event.RequestSetSelection) = .init(requestSetSelection),
    keyboards: wl.list.Head(Keyboard, .link) = undefined,
    cursor: *wlr.Cursor,
    cursor_mgr: *wlr.XcursorManager,
    cursor_motion: wl.Listener(*wlr.Pointer.event.Motion) = .init(cursorMotion),
    cursor_motion_absolute: wl.Listener(*wlr.Pointer.event.MotionAbsolute) = .init(cursorMotionAbsolute),
    cursor_button: wl.Listener(*wlr.Pointer.event.Button) = .init(cursorButton),
    cursor_axis: wl.Listener(*wlr.Pointer.event.Axis) = .init(cursorAxis),
    cursor_frame: wl.Listener(*wlr.Cursor) = .init(cursorFrame),
    cursor_mode: enum { passthrough, move, resize } = .passthrough,
    grabbed_view: ?*Toplevel = null,
    grab_x: f64 = 0,
    grab_y: f64 = 0,
    grab_box: wlr.Box = undefined,
    resize_edges: wlr.Edges = .{},
    shader_program: ?ShaderProgram = null,

    fn init(server: *Server) !void {
        const wl_server = try wl.Server.create();
        const loop = wl_server.getEventLoop();
        const backend = try wlr.Backend.autocreate(loop, null);
        const renderer = try wlr.Renderer.autocreate(backend);
        const output_layout = try wlr.OutputLayout.create(wl_server);
        server.* = .{
            .wl_server = wl_server,
            .backend = backend,
            .renderer = renderer,
            .allocator = try wlr.Allocator.autocreate(backend, renderer),
            .output_layout = output_layout,
            .xdg_shell = try wlr.XdgShell.create(wl_server, 2),
            .seat = try wlr.Seat.create(wl_server, "default"),
            .cursor = try wlr.Cursor.create(),
            .cursor_mgr = try wlr.XcursorManager.create(null, 24),
        };

        try server.renderer.initServer(wl_server);
        _ = try wlr.Compositor.create(server.wl_server, 6, server.renderer);
        _ = try wlr.Subcompositor.create(server.wl_server);
        _ = try wlr.DataDeviceManager.create(server.wl_server);
        server.backend.events.new_output.add(&server.new_output);
        server.xdg_shell.events.new_toplevel.add(&server.new_xdg_toplevel);
        server.xdg_shell.events.new_popup.add(&server.new_xdg_popup);
        server.toplevels.init();
        server.backend.events.new_input.add(&server.new_input);
        server.seat.events.request_set_cursor.add(&server.request_set_cursor);
        server.seat.events.request_set_selection.add(&server.request_set_selection);
        server.keyboards.init();
        server.cursor.attachOutputLayout(server.output_layout);
        try server.cursor_mgr.load(1);
        server.cursor.events.motion.add(&server.cursor_motion);
        server.cursor.events.motion_absolute.add(&server.cursor_motion_absolute);
        server.cursor.events.button.add(&server.cursor_button);
        server.cursor.events.axis.add(&server.cursor_axis);
        server.cursor.events.frame.add(&server.cursor_frame);
    }

    fn deinit(server: *Server) void {
        server.wl_server.destroyClients();
        server.new_input.link.remove();
        server.new_output.link.remove();
        server.new_xdg_toplevel.link.remove();
        server.new_xdg_popup.link.remove();
        server.request_set_cursor.link.remove();
        server.request_set_selection.link.remove();
        server.cursor_motion.link.remove();
        server.cursor_motion_absolute.link.remove();
        server.cursor_button.link.remove();
        server.cursor_axis.link.remove();
        server.cursor_frame.link.remove();
        server.backend.destroy();
        server.wl_server.destroy();
        if (server.shader_program) |*program| program.deinit();
    }

    fn newOutput(listener: *wl.Listener(*wlr.Output), wlr_output: *wlr.Output) void {
        const server: *Server = @fieldParentPtr("new_output", listener);
        if (!wlr_output.initRender(server.allocator, server.renderer)) return;
        var state = wlr.Output.State.init();
        defer state.finish();
        state.setEnabled(true);
        if (wlr_output.preferredMode()) |mode| state.setMode(mode);
        if (!wlr_output.commitState(&state)) return;
        Output.create(server, wlr_output) catch {
            std.log.err("failed to allocate new output", .{});
            wlr_output.destroy();
            return;
        };
    }

    fn newXdgToplevel(listener: *wl.Listener(*wlr.XdgToplevel), xdg_toplevel: *wlr.XdgToplevel) void {
        const server: *Server = @fieldParentPtr("new_xdg_toplevel", listener);
        const xdg_surface = xdg_toplevel.base;
        const toplevel = gpa.create(Toplevel) catch {
            std.log.err("failed to allocate new toplevel", .{});
            return;
        };
        toplevel.* = .{ .server = server, .xdg_toplevel = xdg_toplevel };
        xdg_surface.surface.events.commit.add(&toplevel.commit);
        xdg_surface.surface.events.map.add(&toplevel.map);
        xdg_surface.surface.events.unmap.add(&toplevel.unmap);
        xdg_toplevel.events.destroy.add(&toplevel.destroy);
        xdg_toplevel.events.request_move.add(&toplevel.request_move);
        xdg_toplevel.events.request_resize.add(&toplevel.request_resize);
    }

    fn newXdgPopup(_: *wl.Listener(*wlr.XdgPopup), _: *wlr.XdgPopup) void {}

    fn newInput(listener: *wl.Listener(*wlr.InputDevice), device: *wlr.InputDevice) void {
        const server: *Server = @fieldParentPtr("new_input", listener);
        switch (device.type) {
            .keyboard => Keyboard.create(server, device) catch |err| {
                std.log.err("failed to create keyboard: {}", .{err});
                return;
            },
            .pointer => server.cursor.attachInputDevice(device),
            else => {},
        }
        server.seat.setCapabilities(.{
            .pointer = true,
            .keyboard = server.keyboards.length() > 0,
        });
    }

    fn requestSetCursor(listener: *wl.Listener(*wlr.Seat.event.RequestSetCursor), event: *wlr.Seat.event.RequestSetCursor) void {
        const server: *Server = @fieldParentPtr("request_set_cursor", listener);
        if (event.seat_client == server.seat.pointer_state.focused_client)
            server.cursor.setSurface(event.surface, event.hotspot_x, event.hotspot_y);
    }

    fn requestSetSelection(listener: *wl.Listener(*wlr.Seat.event.RequestSetSelection), event: *wlr.Seat.event.RequestSetSelection) void {
        const server: *Server = @fieldParentPtr("request_set_selection", listener);
        server.seat.setSelection(event.source, event.serial);
    }

    fn cursorMotion(_: *wl.Listener(*wlr.Pointer.event.Motion), _: *wlr.Pointer.event.Motion) void {}
    fn cursorMotionAbsolute(listener: *wl.Listener(*wlr.Pointer.event.MotionAbsolute), event: *wlr.Pointer.event.MotionAbsolute) void {
        const server: *Server = @fieldParentPtr("cursor_motion_absolute", listener);
        server.cursor.warpAbsolute(event.device, event.x, event.y);
    }
    fn processCursorMotion(_: *Server, _: u32) void {}
    fn cursorButton(_: *wl.Listener(*wlr.Pointer.event.Button), _: *wlr.Pointer.event.Button) void {}
    fn cursorAxis(listener: *wl.Listener(*wlr.Pointer.event.Axis), event: *wlr.Pointer.event.Axis) void {
        const server: *Server = @fieldParentPtr("cursor_axis", listener);
        server.seat.pointerNotifyAxis(event.time_msec, event.orientation, event.delta, event.delta_discrete, event.source, event.relative_direction);
    }
    fn cursorFrame(listener: *wl.Listener(*wlr.Cursor), _: *wlr.Cursor) void {
        const server: *Server = @fieldParentPtr("cursor_frame", listener);
        server.seat.pointerNotifyFrame();
    }
    fn handleKeybind(server: *Server, key: xkb.Keysym) bool {
        switch (@intFromEnum(key)) {
            xkb.Keysym.Escape => server.wl_server.terminate(),
            else => return false,
        }
        return true;
    }
};

const Output = struct {
    server: *Server,
    wlr_output: *wlr.Output,
    frame: wl.Listener(*wlr.Output) = .init(handleFrame),
    request_state: wl.Listener(*wlr.Output.event.RequestState) = .init(handleRequestState),
    destroy: wl.Listener(*wlr.Output) = .init(handleDestroy),

    fn create(server: *Server, wlr_output: *wlr.Output) !void {
        const output = try gpa.create(Output);
        output.* = .{ .server = server, .wlr_output = wlr_output };
        wlr_output.events.frame.add(&output.frame);
        wlr_output.events.request_state.add(&output.request_state);
        wlr_output.events.destroy.add(&output.destroy);
        const layout_output = try server.output_layout.addAuto(wlr_output);
        _ = layout_output;
    }

    fn handleFrame(listener: *wl.Listener(*wlr.Output), _: *wlr.Output) void {
        const output: *Output = @fieldParentPtr("frame", listener);
        const server = output.server;

        const DRM_FORMAT_MOD_INTEL_Y_TILED_CCS: u64 = 0x0100000000000004;
        var modifiers = [_]u64{DRM_FORMAT_MOD_INTEL_Y_TILED_CCS};
        const drm_format = wlr.DrmFormat{
            .format = drm.DRM_FORMAT_XRGB8888,
            .len = 1,
            .capacity = 1,
            .modifiers = &modifiers,
        };

        const buffer = server.allocator.createBuffer(output.wlr_output.width, output.wlr_output.height, &drm_format) orelse {
            std.log.err("BUFFER CREATION FAILED", .{});
            return;
        };
        defer buffer.drop();

        const pass = server.renderer.beginBufferPass(buffer, null) catch {
            std.log.err("beginBufferPass failed", .{});
            return;
        };

        const shader_program = if (server.shader_program) |program|
            program
        else blk: {
            const prog = ShaderProgram.init() catch |err| {
                std.log.err("Failed to init shader: {}", .{err});
                return;
            };
            server.shader_program = prog;
            break :blk prog;
        };

        gl.glViewport(0, 0, @intCast(output.wlr_output.width), @intCast(output.wlr_output.height));
        gl.glClearColor(0.2, 0.2, 0.2, 1.0); // Dark gray, not red
        gl.glClear(gl.GL_COLOR_BUFFER_BIT);

        var it = server.toplevels.iterator(.forward);
        while (it.next()) |tl| {
            const texture = tl.xdg_toplevel.base.surface.getTexture().?;

            const wlr_gles2 = @cImport({
                @cInclude("wlr/render/gles2.h");
            });

            var attribs: wlr_gles2.struct_wlr_gles2_texture_attribs = undefined;
            wlr_gles2.wlr_gles2_texture_get_attribs(@ptrCast(@alignCast(@constCast(texture))), &attribs);

            shader_program.renderTexturedQuad(attribs.tex);
        }

        _ = pass.submit();

        var state = wlr.Output.State.init();
        defer state.finish();
        state.setBuffer(buffer);
        if (!output.wlr_output.commitState(&state)) {
            std.log.err("COMMIT FAILED!", .{});
        }
    }

    fn handleRequestState(listener: *wl.Listener(*wlr.Output.event.RequestState), event: *wlr.Output.event.RequestState) void {
        const output: *Output = @fieldParentPtr("request_state", listener);
        _ = output.wlr_output.commitState(event.state);
    }

    fn handleDestroy(listener: *wl.Listener(*wlr.Output), _: *wlr.Output) void {
        const output: *Output = @fieldParentPtr("destroy", listener);
        output.frame.link.remove();
        output.request_state.link.remove();
        output.destroy.link.remove();
        gpa.destroy(output);
    }
};

const Toplevel = struct {
    server: *Server,
    link: wl.list.Link = undefined,
    xdg_toplevel: *wlr.XdgToplevel,
    commit: wl.Listener(*wlr.Surface) = .init(handleCommit),
    map: wl.Listener(void) = .init(handleMap),
    unmap: wl.Listener(void) = .init(handleUnmap),
    destroy: wl.Listener(void) = .init(handleDestroy),
    request_move: wl.Listener(*wlr.XdgToplevel.event.Move) = .init(handleRequestMove),
    request_resize: wl.Listener(*wlr.XdgToplevel.event.Resize) = .init(handleRequestResize),

    fn handleCommit(listener: *wl.Listener(*wlr.Surface), _: *wlr.Surface) void {
        const toplevel: *Toplevel = @fieldParentPtr("commit", listener);
        if (toplevel.xdg_toplevel.base.initial_commit) _ = toplevel.xdg_toplevel.setSize(0, 0);
    }

    fn handleMap(listener: *wl.Listener(void)) void {
        const toplevel: *Toplevel = @fieldParentPtr("map", listener);
        toplevel.server.toplevels.prepend(toplevel);
    }

    fn handleUnmap(listener: *wl.Listener(void)) void {
        const toplevel: *Toplevel = @fieldParentPtr("unmap", listener);
        toplevel.link.remove();
    }

    fn handleDestroy(listener: *wl.Listener(void)) void {
        const toplevel: *Toplevel = @fieldParentPtr("destroy", listener);
        toplevel.commit.link.remove();
        toplevel.map.link.remove();
        toplevel.unmap.link.remove();
        toplevel.destroy.link.remove();
        toplevel.request_move.link.remove();
        toplevel.request_resize.link.remove();
        gpa.destroy(toplevel);
    }

    fn handleRequestMove(_: *wl.Listener(*wlr.XdgToplevel.event.Move), _: *wlr.XdgToplevel.event.Move) void {}
    fn handleRequestResize(_: *wl.Listener(*wlr.XdgToplevel.event.Resize), _: *wlr.XdgToplevel.event.Resize) void {}
};

const Keyboard = struct {
    server: *Server,
    link: wl.list.Link = undefined,
    device: *wlr.InputDevice,
    modifiers: wl.Listener(*wlr.Keyboard) = .init(handleModifiers),
    key: wl.Listener(*wlr.Keyboard.event.Key) = .init(handleKey),
    destroy: wl.Listener(*wlr.InputDevice) = .init(handleDestroy),

    fn create(server: *Server, device: *wlr.InputDevice) !void {
        const keyboard = try gpa.create(Keyboard);
        errdefer gpa.destroy(keyboard);
        keyboard.* = .{ .server = server, .device = device };
        const context = xkb.Context.new(.no_flags) orelse return error.ContextFailed;
        defer context.unref();
        const keymap = xkb.Keymap.newFromNames(context, null, .no_flags) orelse return error.KeymapFailed;
        defer keymap.unref();
        const wlr_keyboard = device.toKeyboard();
        if (!wlr_keyboard.setKeymap(keymap)) return error.SetKeymapFailed;
        wlr_keyboard.setRepeatInfo(25, 600);
        wlr_keyboard.events.modifiers.add(&keyboard.modifiers);
        wlr_keyboard.events.key.add(&keyboard.key);
        device.events.destroy.add(&keyboard.destroy);
        server.seat.setKeyboard(wlr_keyboard);
        server.keyboards.append(keyboard);
    }

    fn handleModifiers(listener: *wl.Listener(*wlr.Keyboard), wlr_keyboard: *wlr.Keyboard) void {
        const keyboard: *Keyboard = @fieldParentPtr("modifiers", listener);
        keyboard.server.seat.setKeyboard(wlr_keyboard);
        keyboard.server.seat.keyboardNotifyModifiers(&wlr_keyboard.modifiers);
    }

    fn handleKey(_: *wl.Listener(*wlr.Keyboard.event.Key), _: *wlr.Keyboard.event.Key) void {}

    fn handleDestroy(listener: *wl.Listener(*wlr.InputDevice), _: *wlr.InputDevice) void {
        const keyboard: *Keyboard = @fieldParentPtr("destroy", listener);
        keyboard.link.remove();
        keyboard.modifiers.link.remove();
        keyboard.key.link.remove();
        keyboard.destroy.link.remove();
        gpa.destroy(keyboard);
    }
};

fn compileShader(src: []const u8, shader_type: c_uint) !c_uint {
    const shader = gl.glCreateShader(shader_type);
    if (shader == 0) return error.ShaderCreationFailed;
    errdefer gl.glDeleteShader(shader);

    gl.glShaderSource(shader, 1, &src.ptr, &@intCast(src.len));
    gl.glCompileShader(shader);

    var success: c_int = undefined;
    gl.glGetShaderiv(shader, gl.GL_COMPILE_STATUS, &success);
    if (success == gl.GL_FALSE) {
        var info_log: [512]u8 = undefined;
        var len: c_int = undefined;
        gl.glGetShaderInfoLog(shader, info_log.len, &len, &info_log);
        std.log.err("Shader compilation failed: {s}", .{info_log[0..@intCast(len)]});
        return error.ShaderCompilationFailed;
    }
    return shader;
}

const ShaderProgram = struct {
    program: c_uint,
    vbo: c_uint,
    ebo: c_uint,

    fn init() !@This() {
        const vertex_src =
            \\attribute vec3 aPos;
            \\attribute vec2 aTexCoord;
            \\varying vec2 TexCoord;
            \\uniform mat4 model;
            \\void main() {
            \\    gl_Position = model * vec4(aPos, 1.0);
            \\    TexCoord = aTexCoord;
            \\}
        ;

        const fragment_src =
            \\precision mediump float;
            \\varying vec2 TexCoord;
            \\uniform sampler2D texture1;
            \\void main() {
            \\    // gl_FragColor = vec4(1.0, 0.0, 1.0, 1.0);
            \\    gl_FragColor = texture2D(texture1, TexCoord);
            \\}
        ;

        const vertex_shader = try compileShader(vertex_src, gl.GL_VERTEX_SHADER);
        defer gl.glDeleteShader(vertex_shader);
        const fragment_shader = try compileShader(fragment_src, gl.GL_FRAGMENT_SHADER);
        defer gl.glDeleteShader(fragment_shader);

        const program = gl.glCreateProgram();
        errdefer gl.glDeleteProgram(program);
        gl.glAttachShader(program, vertex_shader);
        gl.glAttachShader(program, fragment_shader);
        gl.glLinkProgram(program);

        var success: c_int = undefined;
        gl.glGetProgramiv(program, gl.GL_LINK_STATUS, &success);
        if (success == 0) {
            var info_log: [512]u8 = undefined;
            var len: c_int = undefined;
            gl.glGetProgramInfoLog(program, info_log.len, &len, &info_log);
            std.log.err("Shader linking failed: {s}", .{info_log[0..@intCast(len)]});
            return error.ShaderLinkingFailed;
        }

        const vertices = [_]f32{
            -0.5, -0.5, 0.0, 0.0, 1.0,
            0.5,  -0.5, 0.0, 1.0, 1.0,
            0.5,  0.5,  0.0, 1.0, 0.0,
            -0.5, 0.5,  0.0, 0.0, 0.0,
        };
        const indices = [_]c_uint{ 0, 1, 2, 2, 3, 0 };

        var vbo: c_uint = undefined;
        var ebo: c_uint = undefined;
        gl.glGenBuffers(1, &vbo);
        gl.glGenBuffers(1, &ebo);
        gl.glBindBuffer(gl.GL_ARRAY_BUFFER, vbo);
        gl.glBufferData(gl.GL_ARRAY_BUFFER, @sizeOf(@TypeOf(vertices)), &vertices, gl.GL_STATIC_DRAW);
        gl.glBindBuffer(gl.GL_ELEMENT_ARRAY_BUFFER, ebo);
        gl.glBufferData(gl.GL_ELEMENT_ARRAY_BUFFER, @sizeOf(@TypeOf(indices)), &indices, gl.GL_STATIC_DRAW);
        gl.glBindBuffer(gl.GL_ARRAY_BUFFER, 0);
        gl.glBindBuffer(gl.GL_ELEMENT_ARRAY_BUFFER, 0);

        return .{ .program = program, .vbo = vbo, .ebo = ebo };
    }

    fn renderTexturedQuad(self: *const @This(), texture: c_uint) void {
        gl.glUseProgram(self.program);

        // SET TEXTURE PARAMETERS ON WLROOTS TEXTURE
        gl.glBindTexture(gl.GL_TEXTURE_2D, texture);
        gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MIN_FILTER, gl.GL_LINEAR);
        gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MAG_FILTER, gl.GL_LINEAR);
        gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_WRAP_S, gl.GL_CLAMP_TO_EDGE);
        gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_WRAP_T, gl.GL_CLAMP_TO_EDGE);

        gl.glBindBuffer(gl.GL_ARRAY_BUFFER, self.vbo);
        gl.glBindBuffer(gl.GL_ELEMENT_ARRAY_BUFFER, self.ebo);

        const pos_attrib = gl.glGetAttribLocation(self.program, "aPos");
        const tex_attrib = gl.glGetAttribLocation(self.program, "aTexCoord");

        if (pos_attrib < 0 or tex_attrib < 0) @panic("Invalid attributes");

        gl.glEnableVertexAttribArray(@intCast(pos_attrib));
        gl.glVertexAttribPointer(@intCast(pos_attrib), 3, gl.GL_FLOAT, gl.GL_FALSE, 5 * @sizeOf(f32), null);
        gl.glEnableVertexAttribArray(@intCast(tex_attrib));
        gl.glVertexAttribPointer(@intCast(tex_attrib), 2, gl.GL_FLOAT, gl.GL_FALSE, 5 * @sizeOf(f32), @ptrFromInt(3 * @sizeOf(f32)));

        const model_loc = gl.glGetUniformLocation(self.program, "model");
        const tex_loc = gl.glGetUniformLocation(self.program, "texture1");

        const identity = [_]f32{
            1.0, 0.0, 0.0, 0.0,
            0.0, 1.0, 0.0, 0.0,
            0.0, 0.0, 1.0, 0.0,
            0.0, 0.0, 0.0, 1.0,
        };
        gl.glUniformMatrix4fv(model_loc, 1, gl.GL_FALSE, &identity);
        gl.glActiveTexture(gl.GL_TEXTURE0);
        gl.glBindTexture(gl.GL_TEXTURE_2D, texture);
        gl.glUniform1i(tex_loc, 0);

        const err = gl.glGetError();
        if (err != gl.GL_NO_ERROR) std.log.err("GL error before draw: 0x{X}", .{err});

        gl.glDrawElements(gl.GL_TRIANGLES, 6, gl.GL_UNSIGNED_INT, null);

        const err2 = gl.glGetError();
        if (err2 != gl.GL_NO_ERROR) std.log.err("GL error after draw: 0x{X}", .{err2});

        gl.glDisableVertexAttribArray(@intCast(pos_attrib));
        gl.glDisableVertexAttribArray(@intCast(tex_attrib));
        gl.glBindBuffer(gl.GL_ARRAY_BUFFER, 0);
        gl.glBindBuffer(gl.GL_ELEMENT_ARRAY_BUFFER, 0);
    }

    fn deinit(self: *const @This()) void {
        gl.glDeleteBuffers(1, &self.vbo);
        gl.glDeleteBuffers(1, &self.ebo);
        gl.glDeleteProgram(self.program);
    }
};
