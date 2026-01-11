// main.zig

const std = @import("std");
const posix = std.posix;
const gpa = std.heap.c_allocator;

const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const xkb = @import("xkbcommon");
const Backend = @import("./Backend.zig");

const arrays = @import("./arrays.zig");
const Mat4 = arrays.Mat4;
const Vec4 = arrays.Vec4;
const shapes = @import("./shapes.zig");
const Plane = shapes.Plane;
const Ray = shapes.Ray;
const Rect = shapes.Rect;

const wlr_c = @cImport({
    @cInclude("wlr/render/gles2.h");
    @cInclude("wlr/render/allocator.h");
});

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

const linux = @cImport({
    @cInclude("linux/input-event-codes.h");
});

// distance per pixel
const dpp = 0.001;

const hover_distance = 0.05;

// Define GL_BGRA_EXT if not available
const GL_BGRA_EXT: c_uint = 0x80E1;

pub fn float(x: c_int) f32 {
    return @floatFromInt(x);
}

pub fn main() anyerror!void {
    // const t = @import("./test_openxr.zig");
    // try t.main();
    try trueMain();
}

pub fn trueMain() anyerror!void {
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

const FpsCounter = struct {
    frame_count: u32 = 0,
    last_time: i64 = 0,

    fn tick(self: *FpsCounter) void {
        self.frame_count += 1;
        const now = std.time.milliTimestamp();

        if (now - self.last_time >= 1000) {
            std.log.info("FPS: {}", .{self.frame_count});

            self.frame_count = 0;
            self.last_time = now;

            const server: *Server = @fieldParentPtr("fps_counter", self);
            _ = server; // autofix

            // std.log.info("state: {}", .{server.cursor_mode});
        }
    }
};

const Server = struct {
    wl_server: *wl.Server,
    backend: *wlr.Backend,
    renderer: *wlr.Renderer,
    // allocator: *wlr.Allocator,
    xdg_shell: *wlr.XdgShell,
    new_xdg_toplevel: wl.Listener(*wlr.XdgToplevel) = .init(newXdgToplevel),
    new_xdg_popup: wl.Listener(*wlr.XdgPopup) = .init(newXdgPopup),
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

    // My stuff

    cursor_mode: union(enum) {
        passthrough,

        focused: struct {
            active: *Window,
        },
        move: struct {
            window: *Window,
            anchor_x: f32,
            anchor_y: f32,
        },
        resize: struct {
            window: *Window,
            edges: wlr.Edges,
            anchor_x: f32,
            anchor_y: f32,
        },
    } = .passthrough,

    fps_counter: FpsCounter = .{},

    windows: wl.list.Head(Window, .link),

    shader_program: ?ShaderProgram = null,

    camera: Camera = .{},
    keyboard_mode: union(enum) {
        normal,
        movement: std.EnumSet(MovementKey),
    } = .{ .movement = .{} },
    pointer: Pointer = .{},

    frame: wl.Listener(*Backend.FrameEvent) = .init(handleFrame),

    fn init(server: *Server) !void {
        const wl_server = try wl.Server.create();
        const loop = wl_server.getEventLoop();

        const xr_backend = try Backend.create(loop);
        const backend = &xr_backend.backend;

        // const backend = try wlr.Backend.autocreate(loop, null);
        const renderer = xr_backend.renderer;
        server.* = .{
            .wl_server = wl_server,
            .backend = backend,
            .renderer = renderer,
            // .allocator = try wlr.Allocator.autocreate(backend, renderer),
            .xdg_shell = try wlr.XdgShell.create(wl_server, 3),
            .seat = try wlr.Seat.create(wl_server, "default"),
            .cursor = try wlr.Cursor.create(),
            .cursor_mgr = try wlr.XcursorManager.create(null, 24),

            .windows = undefined,
        };

        try server.renderer.initServer(wl_server);
        _ = try wlr.Compositor.create(server.wl_server, 6, server.renderer);
        _ = try wlr.Subcompositor.create(server.wl_server);
        _ = try wlr.DataDeviceManager.create(server.wl_server);
        server.xdg_shell.events.new_toplevel.add(&server.new_xdg_toplevel);
        server.xdg_shell.events.new_popup.add(&server.new_xdg_popup);

        server.windows.init();

        server.backend.events.new_input.add(&server.new_input);
        server.seat.events.request_set_cursor.add(&server.request_set_cursor);
        server.seat.events.request_set_selection.add(&server.request_set_selection);
        server.keyboards.init();
        try server.cursor_mgr.load(1);
        server.cursor.events.motion.add(&server.cursor_motion);
        server.cursor.events.motion_absolute.add(&server.cursor_motion_absolute);
        server.cursor.events.button.add(&server.cursor_button);
        server.cursor.events.axis.add(&server.cursor_axis);
        server.cursor.events.frame.add(&server.cursor_frame);

        xr_backend.frame.add(&server.frame);
    }

    fn deinit(server: *Server) void {
        server.wl_server.destroyClients();
        server.new_input.link.remove();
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

    fn newXdgToplevel(listener: *wl.Listener(*wlr.XdgToplevel), xdg_toplevel: *wlr.XdgToplevel) void {
        std.log.info("toplevel", .{});
        const server: *Server = @fieldParentPtr("new_xdg_toplevel", listener);
        const xdg_surface = xdg_toplevel.base;
        const window = gpa.create(Window) catch {
            std.log.err("failed to allocate new window", .{});
            return;
        };

        window.* = .{
            .link = undefined,
            .server = server,
            .kind = .{
                .toplevel = .{
                    .base = xdg_toplevel,
                },
            },
        };

        window.link.init();

        xdg_surface.surface.events.commit.add(&window.commit);
        xdg_surface.surface.events.map.add(&window.map);
        xdg_surface.surface.events.unmap.add(&window.unmap);
        xdg_toplevel.events.destroy.add(&window.destroy);
        xdg_toplevel.events.request_move.add(&window.kind.toplevel.request_move);
        xdg_toplevel.events.request_resize.add(&window.kind.toplevel.request_resize);

        // Store window pointer on the surface
        xdg_toplevel.base.surface.data = @ptrCast(window);
    }

    fn newXdgPopup(listener: *wl.Listener(*wlr.XdgPopup), popup: *wlr.XdgPopup) void {
        std.log.info("popup", .{});
        const server: *Server = @fieldParentPtr("new_xdg_popup", listener);
        const xdg_surface = popup.base;
        const window = gpa.create(Window) catch {
            std.log.err("failed to allocate new window", .{});
            return;
        };

        const parent_window: *Window = @ptrCast(@alignCast(popup.parent.?.data));
        const parent_surface = parent_window.surface();
        _ = parent_surface; // autofix

        window.* = .{
            .link = undefined,
            .server = server,
            .kind = .{
                .popup = .{
                    .base = popup,
                },
            },
        };
        window.link.init();

        xdg_surface.surface.events.commit.add(&window.commit);
        xdg_surface.surface.events.map.add(&window.map);
        xdg_surface.surface.events.unmap.add(&window.unmap);

        popup.events.destroy.add(&window.destroy);
        // popup.events.request_move.add(&window.kind.toplevel.request_move);
        // popup.events.request_resize.add(&window.kind.toplevel.request_resize);

        // Store window pointer on the surface
        popup.base.surface.data = @ptrCast(window);
    }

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

    fn cursorMotion(_: *wl.Listener(*wlr.Pointer.event.Motion), motion: *wlr.Pointer.event.Motion) void {
        _ = motion; // autofix

    }

    fn unfocusWindow(server: *@This()) void {
        server.seat.pointerNotifyClearFocus();
        server.seat.keyboardClearFocus();
    }

    fn focusWindow(server: *@This(), surface: *wlr.Surface, sx: f64, sy: f64) void {
        server.seat.pointerNotifyEnter(surface, sx, sy);
        server.seat.keyboardNotifyEnter(surface, &[_]u32{}, null);
    }

    fn updateState(server: *@This(), time_msec: i64) void {
        const camera_ray = server.camera.rayTowards(server.pointer.x, server.pointer.y);

        switch (server.cursor_mode) {
            .focused => |*focused| {
                if (server.windowAt(camera_ray)) |r| {
                    const surface = r.window.surface();
                    const sx = @as(f64, @floatCast(r.x + 0.5)) * @as(f64, @floatFromInt(surface.current.width));
                    const sy = @as(f64, @floatCast(r.y + 0.5)) * @as(f64, @floatFromInt(surface.current.height));

                    if (focused.active == r.window) {
                        // Same window, just motion
                        server.seat.pointerNotifyMotion(@intCast(time_msec), sx, sy);
                    } else {
                        // Different window - clear focus first, then enter new
                        server.unfocusWindow();
                        server.focusWindow(surface, sx, sy);
                        focused.active = r.window;
                    }
                } else {
                    // we leave the window
                    server.unfocusWindow();
                    server.cursor_mode = .passthrough;
                }
                server.seat.pointerNotifyFrame();
            },
            .passthrough => {
                if (server.windowAt(camera_ray)) |r| {
                    const surface = r.window.surface();
                    const sx = @as(f64, @floatCast(r.x + 0.5)) * @as(f64, @floatFromInt(surface.current.width));
                    const sy = @as(f64, @floatCast(r.y + 0.5)) * @as(f64, @floatFromInt(surface.current.height));

                    server.cursor_mode = .{ .focused = .{ .active = r.window } };
                    server.focusWindow(surface, sx, sy);
                    server.seat.pointerNotifyFrame();
                }
            },
            .move => |move| {
                const rect = move.window.rect();

                const w2m = rect.world2Model();
                const m2w = rect.model2World();

                const ray = server.camera.rayTowards(server.pointer.x, server.pointer.y);

                if (ray.intersectRayPlane(rect.plane)) |t| {
                    const intersect = ray.origin.plus(ray.direction.scale(t));
                    const model_intersect = w2m.vecMul(intersect);
                    const model_new_center = model_intersect.sub(.{
                        .x = move.anchor_x,
                        .y = move.anchor_y,
                    });
                    const world_new_center = m2w.vecMul(model_new_center);
                    move.window.kind.toplevel.pose.origin = world_new_center;
                }
            },
            .resize => |resize| {
                const rect = resize.window.rect();

                const w2m = rect.world2Model();

                const ray = server.camera.rayTowards(server.pointer.x, server.pointer.y);

                if (ray.intersectRayPlane(rect.plane)) |t| {
                    const intersect = ray.origin.plus(ray.direction.scale(t));
                    const model_intersect = w2m.vecMul(intersect);
                    const model_edge = model_intersect.sub(.{ .x = resize.anchor_x, .y = resize.anchor_y });

                    std.log.info("edge: {}", .{model_edge});

                    var width = resize.window.kind.toplevel.base.base.geometry.width;
                    var height = resize.window.kind.toplevel.base.base.geometry.height;

                    if (resize.edges.left or resize.edges.right) {
                        // resize.anchor_x = -0.5;
                        const width_factor = model_intersect.x / resize.anchor_x;

                        width = @intFromFloat(width_factor * float(resize.window.kind.toplevel.base.base.geometry.width));
                    }

                    if (resize.edges.top or resize.edges.bottom) {
                        // resize.anchor_x = -0.5;
                        const height_factor = model_intersect.y / resize.anchor_y;

                        height = @intFromFloat(height_factor * float(resize.window.kind.toplevel.base.base.geometry.height));
                    }

                    // const ret = resize.window.kind.toplevel.base.setSize(int_width, resize.window.kind.toplevel.base.current.height);
                    std.log.info("resizing {} {}", .{ width, height });
                    if (width != resize.window.kind.toplevel.base.base.geometry.width or
                        height != resize.window.kind.toplevel.base.base.geometry.height)
                    {
                        const ret = resize.window.kind.toplevel.base.setSize(
                            @max(width, 0),
                            @max(height, 0),
                        );
                        _ = ret; // autofix}
                    }
                }
            },
        }
    }

    const OrderEntry = struct {
        window: *Window,
        dist: f32,
        fn lessThan(_: void, a: @This(), b: @This()) bool {
            return a.dist > b.dist; // Descending = far to near
        }
    };

    fn windowsInOrder(server: *Server) std.ArrayList(OrderEntry) {
        // Collect windows and their distances

        const c = server.camera;
        var windows_to_render: std.ArrayList(OrderEntry) = std.ArrayList(OrderEntry).initCapacity(gpa, server.windows.length()) catch @panic("TODO");

        var it = server.windows.iterator(.forward);
        while (it.next()) |tl| {
            const rect = tl.rect();
            // Vector from plane origin to camera
            const to_cam = Vec4{
                .x = c.origin.x - rect.plane.origin.x,
                .y = c.origin.y - rect.plane.origin.y,
                .z = c.origin.z - rect.plane.origin.z,
                .w = 0,
            };

            // Signed distance = dot product with plane normal
            // Positive = camera is in front of plane
            // Negative = camera is behind plane
            const dist = to_cam.scalarProd(rect.plane.normal.normalize());

            // const dist = shapes.pointRectDistance(c.origin, .{
            //     .height = tl.worldHeight(),
            //     .width = tl.worldWidth(),
            //     .plane = tl.pose,
            // });

            // std.log.info("dist: {}", .{dist});
            windows_to_render.appendAssumeCapacity(.{ .window = tl, .dist = dist });
        }

        // Sort back-to-front (farthest first)
        std.mem.sort(OrderEntry, windows_to_render.items, {}, OrderEntry.lessThan);
        return windows_to_render;
    }

    fn cursorMotionAbsolute(listener: *wl.Listener(*wlr.Pointer.event.MotionAbsolute), event: *wlr.Pointer.event.MotionAbsolute) void {
        const server: *Server = @fieldParentPtr("cursor_motion_absolute", listener);

        server.cursor.warpAbsolute(event.device, event.x, event.y);
        server.pointer.x = @floatCast(event.x * 2.0 - 1.0);
        server.pointer.y = @floatCast(event.y * 2.0 - 1.0);
        server.updateState(timeMsec());
    }

    fn cursorButton(listener: *wl.Listener(*wlr.Pointer.event.Button), event: *wlr.Pointer.event.Button) void {
        const server: *Server = @fieldParentPtr("cursor_button", listener);

        switch (server.cursor_mode) {
            .focused => {
                // Forward button event to the focused surface
                _ = server.seat.pointerNotifyButton(event.time_msec, event.button, event.state);

                // Frame event to commit the button press/release
                server.seat.pointerNotifyFrame();
            },
            .passthrough => {},
            .move => |move| {
                _ = move; // autofix
                if (event.button == linux.BTN_LEFT) {
                    switch (event.state) {
                        .released => {
                            server.cursor_mode = .passthrough;
                            server.updateState(timeMsec());
                        },
                        else => {
                            @panic("what?");
                        },
                    }
                }
            },
            .resize => |resize| {
                _ = resize; // autofix
                if (event.button == linux.BTN_LEFT) {
                    switch (event.state) {
                        .released => {
                            // _ = resize.window.kind.toplevel.base.base.scheduleConfigure();

                            server.cursor_mode = .passthrough;

                            // _ = resize.window.kind.toplevel.base.setResizing(false);
                            server.updateState(timeMsec());
                        },
                        else => {
                            @panic("weird event");
                        },
                    }
                }
            },
        }
    }

    fn cursorAxis(listener: *wl.Listener(*wlr.Pointer.event.Axis), event: *wlr.Pointer.event.Axis) void {
        const server: *Server = @fieldParentPtr("cursor_axis", listener);
        server.seat.pointerNotifyAxis(event.time_msec, event.orientation, event.delta, event.delta_discrete, event.source, event.relative_direction);
    }

    fn cursorFrame(listener: *wl.Listener(*wlr.Cursor), _: *wlr.Cursor) void {
        const server: *Server = @fieldParentPtr("cursor_frame", listener);
        server.seat.pointerNotifyFrame();
    }

    fn windowAt(server: *Server, ray: Ray) ?struct { window: *Window, x: f32, y: f32 } {
        var result: ?struct { window: *Window, res: shapes.HitResult } = null;

        var it = server.windows.iterator(.forward);

        while (it.next()) |tl| {
            const rect = tl.rect();
            const world_to_model = rect.world2Model();
            _ = world_to_model; // autofix

            if (ray.intersectRayRect(rect)) |r| {
                if (result) |old| {
                    if (r.t < old.res.t) {
                        result = .{ .window = tl, .res = r };
                    }
                } else {
                    result = .{ .res = r, .window = tl };
                }
            }
        }
        if (result) |r| {
            return .{
                .window = r.window,
                .x = r.res.model_x,
                .y = r.res.model_y,
            };
        } else {
            return null;
        }
    }

    fn tick(server: *Server) void {
        var moved = false;
        switch (server.keyboard_mode) {
            .movement => |s| {
                if (s.contains(.w)) {
                    server.camera.moveForward(0.01);
                    moved = true;
                }
                if (s.contains(.s)) {
                    server.camera.moveForward(-0.01);
                    moved = true;
                }
                if (s.contains(.a)) {
                    server.camera.moveRight(-0.01);
                    moved = true;
                }
                if (s.contains(.d)) {
                    server.camera.moveRight(0.01);
                    moved = true;
                }

                if (s.contains(.i)) {
                    server.camera.lookUp(0.01);
                    moved = true;
                }
                if (s.contains(.k)) {
                    server.camera.lookUp(-0.01);
                    moved = true;
                }
                if (s.contains(.j)) {
                    server.camera.lookRight(-0.01);
                    moved = true;
                }
                if (s.contains(.l)) {
                    server.camera.lookRight(0.01);
                    moved = true;
                }
                if (moved) {
                    server.updateState(timeMsec());
                }
            },
            .normal => {},
        }
    }
};

fn handleFrame(listener: *wl.Listener(*Backend.FrameEvent), event: *Backend.FrameEvent) void {
    const server: *Server = @fieldParentPtr("frame", listener);

    // Initialize shader if needed
    if (server.shader_program == null) {
        server.shader_program = ShaderProgram.init() catch |err| {
            std.log.err("Failed to init shader: {}", .{err});
            return;
        };
    }
    const shader = server.shader_program.?;

    // Tick for camera movement
    server.tick();

    for (event.eyes) |eye| {
        const view = eye.viewMatrix();
        const projection = eye.projectionMatrix();

        var fbo: gl.GLuint = undefined;
        gl.glGenFramebuffers(1, &fbo);
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, fbo);
        gl.glFramebufferTexture2D(gl.GL_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT0, gl.GL_TEXTURE_2D, eye.gl_texture, 0);

        const status = gl.glCheckFramebufferStatus(gl.GL_FRAMEBUFFER);
        if (status != gl.GL_FRAMEBUFFER_COMPLETE) {
            std.log.err("FBO incomplete: 0x{X}", .{status});
            gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, 0);
            gl.glDeleteFramebuffers(1, &fbo);
            continue;
        }

        // Setup viewport and state
        gl.glViewport(0, 0, @intCast(eye.width), @intCast(eye.height));
        gl.glDisable(gl.GL_SCISSOR_TEST);
        gl.glDisable(gl.GL_DEPTH_TEST);
        gl.glDisable(gl.GL_STENCIL_TEST);
        gl.glEnable(gl.GL_BLEND);
        gl.glBlendFunc(gl.GL_SRC_ALPHA, gl.GL_ONE_MINUS_SRC_ALPHA);
        gl.glDisable(gl.GL_CULL_FACE);
        gl.glColorMask(gl.GL_TRUE, gl.GL_TRUE, gl.GL_TRUE, gl.GL_TRUE);

        // Clear to background color
        gl.glClearColor(0, 0, 0, 1.0);
        gl.glClear(gl.GL_COLOR_BUFFER_BIT);

        // Render windows back-to-front
        var windows_ordered = server.windowsInOrder();
        defer windows_ordered.deinit(gpa);

        for (windows_ordered.items) |entry| {
            const window = entry.window;
            const surface = window.surface();

            // Get the texture from wlroots
            const texture = surface.getTexture() orelse {
                std.log.warn("Surface has no texture", .{});
                continue;
            };

            var attribs: wlr_c.struct_wlr_gles2_texture_attribs = undefined;
            wlr_c.wlr_gles2_texture_get_attribs(
                @ptrCast(@alignCast(@constCast(texture))),
                &attribs,
            );

            // std.log.info("Texture ID: {}, has_alpha: {}, target: 0x{X}", .{ attribs.tex, attribs.has_alpha, attribs.target });

            // Build model matrix from window rect
            const rect = window.rect();
            const model = rect.model2World();

            const endpoint = projection.vecMul(view.vecMul(model.vecMul(rect.plane.origin)));
            _ = endpoint; // autofix
            // std.log.info("rect: {}", .{rect});
            // std.log.info("endpoint: {}", .{endpoint});
            // Render the window
            shader.renderTexturedQuad(attribs.tex, model, view, projection);

            // Send frame done
            const ts = std.posix.clock_gettime(.MONOTONIC) catch continue;
            surface.sendFrameDone(&ts);
        }

        gl.glFlush();
        gl.glFinish();

        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, 0);
        gl.glDeleteFramebuffers(1, &fbo);
    }

    server.fps_counter.tick();
}

fn renderSubsurface(
    shader_program: ShaderProgram,
    subsurface: *wlr.Subsurface,
    model: Mat4,
    view: Mat4,
    projection: Mat4,
    when: *const std.os.linux.timespec,
) void {
    const parent_surface = subsurface.parent;
    const surface = subsurface.surface;

    defer subsurface.surface.sendFrameDone(when);

    const texture = subsurface.surface.getTexture() orelse @panic("");
    const offset_x = @as(f32, @floatFromInt(subsurface.current.x)) / @as(f32, @floatFromInt(parent_surface.current.width)) - 0.5;
    const offset_y = @as(f32, @floatFromInt(subsurface.current.y)) / @as(f32, @floatFromInt(parent_surface.current.height)) - 0.5;
    const scale_x = @as(f32, @floatFromInt(surface.current.width)) / @as(f32, @floatFromInt(parent_surface.current.width)) - 0.5;
    const scale_y = @as(f32, @floatFromInt(surface.current.height)) / @as(f32, @floatFromInt(parent_surface.current.height)) - 0.5;

    const pre_model = translateScaleXY(offset_x, offset_y, scale_x, scale_y);

    var attribs: wlr_c.struct_wlr_gles2_texture_attribs = undefined;
    wlr_c.wlr_gles2_texture_get_attribs(@ptrCast(@alignCast(@constCast(texture))), &attribs);

    const complete_model = model.matMul(pre_model);

    shader_program.renderTexturedQuad(attribs.tex, complete_model, view, projection);
}

fn renderSurface(shader_program: ShaderProgram, surface: *wlr.Surface, model: Mat4, view: Mat4, projection: Mat4) void {
    const ts = std.posix.clock_gettime(.MONOTONIC) catch @panic("");

    // Under
    var under_it = surface.current.subsurfaces_below.iterator(.reverse);
    while (under_it.next()) |st| {
        const subsurface: *wlr.Subsurface = @fieldParentPtr("current", st);
        renderSubsurface(
            shader_program,
            subsurface,
            model,
            view,
            projection,
            &ts,
        );
    }

    const texture = surface.getTexture() orelse @panic("");

    var attribs: wlr_c.struct_wlr_gles2_texture_attribs = undefined;
    wlr_c.wlr_gles2_texture_get_attribs(@ptrCast(@alignCast(@constCast(texture))), &attribs);
    shader_program.renderTexturedQuad(attribs.tex, model, view, projection);

    {
        // Tests

        const v: Vec4 = .{
            .x = 0,
            .y = 0,
            .z = 0,
            .w = 1,
        };

        const v_world = model.vecMul(v);
        std.log.info("world: {}", .{v_world});

        const v_view = view.vecMul(v_world);
        std.log.info("view: {}", .{v_view});

        const v_proj = projection.vecMul(v_view);
        std.log.info("proj: {}", .{v_proj});
    }

    surface.sendFrameDone(&ts);

    // Under
    var over_it = surface.current.subsurfaces_above.iterator(.forward);
    while (over_it.next()) |st| {
        const subsurface: *wlr.Subsurface = @fieldParentPtr("current", st);
        renderSubsurface(
            shader_program,
            subsurface,
            model,
            view,
            projection,
            &ts,
        );
    }
}

const Window = struct {
    const ToplevelKind = struct {
        base: *wlr.XdgToplevel,
        request_move: wl.Listener(*wlr.XdgToplevel.event.Move) = .init(handleRequestMove),
        request_resize: wl.Listener(*wlr.XdgToplevel.event.Resize) = .init(handleRequestResize),
        pose: Plane = default_plane,

        const default_plane: Plane = .{ .origin = .{
            .x = 0.0,
            .y = 0.0,
            .z = -0.5,
            .w = 1.0,
        }, .normal = .{
            .z = 1.0,
        } };

        fn window(kind: *@This()) *Window {
            return @fieldParentPtr("kind", kind);
        }
    };

    server: *Server,
    link: wl.list.Link,
    kind: union(enum) {
        toplevel: ToplevelKind,
        popup: struct {
            base: *wlr.XdgPopup,
        },
    },
    commit: wl.Listener(*wlr.Surface) = .init(handleCommit),
    map: wl.Listener(void) = .init(handleMap),
    unmap: wl.Listener(void) = .init(handleUnmap),
    destroy: wl.Listener(void) = .init(handleDestroy),

    fn handleCommit(listener: *wl.Listener(*wlr.Surface), wlr_surface: *wlr.Surface) void {
        const window: *Window = @fieldParentPtr("commit", listener);

        const texture = wlr_surface.getTexture();
        if (texture) |tex| {
            if (wlr_surface.current.buffer) |buffer| {
                const updated = tex.updateFromBuffer(buffer, &wlr_surface.buffer_damage);
                _ = updated; // autofix
                // std.log.info("Texture update from buffer: {}", .{updated});
            }
        }

        switch (window.kind) {
            .toplevel => |tl| {
                if (tl.base.base.initial_commit) {
                    _ = tl.base.setSize(0, 0);
                }
            },
            .popup => |p| {
                if (p.base.base.initial_commit) {
                    _ = p.base.base.scheduleConfigure();
                }
            },
        }
    }

    fn handleMap(listener: *wl.Listener(void)) void {
        const window: *Window = @fieldParentPtr("map", listener);
        std.log.info("map", .{});
        window.server.windows.append(window);
    }

    fn handleUnmap(listener: *wl.Listener(void)) void {
        const window: *Window = @fieldParentPtr("unmap", listener);
        window.link.remove();
    }

    fn handleDestroy(listener: *wl.Listener(void)) void {
        const window: *Window = @fieldParentPtr("destroy", listener);
        window.commit.link.remove();
        window.map.link.remove();
        window.unmap.link.remove();
        window.destroy.link.remove();

        switch (window.kind) {
            .toplevel => |*tl| {
                tl.request_move.link.remove();
                tl.request_resize.link.remove();
            },
            .popup => {},
        }

        gpa.destroy(window);
    }

    fn handleRequestMove(listener: *wl.Listener(*wlr.XdgToplevel.event.Move), move: *wlr.XdgToplevel.event.Move) void {
        std.log.info("move", .{});
        const kind: *Window.ToplevelKind = @fieldParentPtr("request_move", listener);

        const window: *Window = @ptrCast(@alignCast(kind.base.base.surface.data));

        const server = window.server;

        if (!server.seat.validatePointerGrabSerial(null, move.serial)) {
            return;
        }

        const ray = server.camera.rayTowards(server.pointer.x, server.pointer.y);
        const win_rect = window.rect();

        if (ray.intersectRayRect(win_rect)) |result| {
            std.log.info("thing: {}", .{.{
                .anchor_x = result.model_x,
                .anchor_y = result.model_y,
            }});

            switch (server.cursor_mode) {
                .focused => {
                    server.seat.pointerClearFocus();
                },
                else => {},
            }
            server.cursor_mode = .{
                .move = .{
                    .window = window,
                    .anchor_x = result.model_x,
                    .anchor_y = result.model_y,
                },
            };
        } else {
            @panic("impossible?");
        }
    }
    fn handleRequestResize(listener: *wl.Listener(*wlr.XdgToplevel.event.Resize), event: *wlr.XdgToplevel.event.Resize) void {
        const kind: *ToplevelKind = @fieldParentPtr("request_resize", listener);
        const window: *Window = @ptrCast(@alignCast(kind.base.base.surface.data));
        const server = window.server;

        if (!server.seat.validatePointerGrabSerial(null, event.serial)) {
            return;
        }

        const ray = server.camera.rayTowards(server.pointer.x, server.pointer.y);
        const win_rect = window.rect();

        if (Ray.intersectRayRect(ray, win_rect)) |result| {
            std.log.info("thing: {}", .{.{
                .anchor_x = result.model_x,
                .anchor_y = result.model_y,
            }});

            switch (server.cursor_mode) {
                .focused => {
                    server.seat.pointerClearFocus();
                },
                else => {},
            }

            server.cursor_mode = .{
                .resize = .{
                    .window = window,
                    .edges = event.edges,
                    .anchor_x = result.model_x,
                    .anchor_y = result.model_y,
                },
            };

            _ = window.kind.toplevel.base.setResizing(true);
        } else {
            @panic("this is weird");
        }
    }

    fn worldHeight(window: *Window) f32 {
        return float(window.surface().current.height) * dpp;
    }

    fn worldWidth(window: *Window) f32 {
        return float(window.surface().current.width) * dpp;
    }

    fn surface(window: *Window) *wlr.Surface {
        switch (window.kind) {
            .toplevel => |tl| return tl.base.base.surface,
            .popup => |p| return p.base.base.surface,
        }

        @panic("TODO");
    }

    fn rect(window: *Window) Rect {
        switch (window.kind) {
            .toplevel => |tl| {
                return .{
                    .plane = tl.pose,
                    .width = float(tl.base.base.geometry.width) * dpp,
                    .height = float(tl.base.base.geometry.height) * dpp,
                };
            },
            .popup => |popup| {
                const parent: *Window = @ptrCast(@alignCast(popup.base.parent.?.data));
                const parent_rect = parent.rect();
                const parent_surface = popup.base.parent.?;
                const g = popup.base.current.geometry;

                const parent_w = float(parent_surface.current.width);
                const parent_h = float(parent_surface.current.height);

                const popup_surface = popup.base.base.surface;
                const popup_w = float(popup_surface.current.width);
                const popup_h = float(popup_surface.current.height);

                // g.x, g.y = top-left corner in parent pixels
                // Convert top-left to parent model space [-0.5, 0.5]
                const top_left_model_x = float(g.x) / parent_w - 0.5;
                const top_left_model_y = float(g.y) / parent_h - 0.5;

                // Half popup size in parent model space (not popup model space!)
                const half_w_in_parent_model = (popup_w / 2.0) / parent_w;
                const half_h_in_parent_model = (popup_h / 2.0) / parent_h;

                // Center = top-left + half size
                const center_model_x = top_left_model_x + half_w_in_parent_model;
                const center_model_y = top_left_model_y + half_h_in_parent_model;

                const model_offset: Vec4 = .{
                    .x = center_model_x,
                    .y = center_model_y, // Flip Y
                    .z = -hover_distance,
                    .w = 1,
                };

                // Transform to world space
                const parent_model2world = parent_rect.model2World();
                const world_pos = parent_model2world.vecMul(model_offset);

                // Move slightly in front
                const final_pos = world_pos.plus(parent_rect.plane.normal.scale(-0.01));

                return .{
                    .plane = .{
                        .normal = parent_rect.plane.normal,
                        .origin = final_pos,
                    },
                    .width = popup_w * dpp,
                    .height = popup_h * dpp,
                };
            },
        }
    }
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
        const context = xkb.Context.new(.no_flags) orelse @panic("");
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

    fn handleKey(listener: *wl.Listener(*wlr.Keyboard.event.Key), event: *wlr.Keyboard.event.Key) void {
        const keyboard: *Keyboard = @fieldParentPtr("key", listener);
        const server = keyboard.server;
        const wlr_keyboard = keyboard.device.toKeyboard();

        const keycode = event.keycode + 8;
        const syms = wlr_keyboard.xkb_state.?.keyGetSyms(keycode);
        for (syms) |sym| {
            switch (server.keyboard_mode) {
                .movement => |*m| {
                    std.log.info("in movement mode", .{});
                    const key_enum: ?MovementKey = switch (@intFromEnum(sym)) {
                        xkb.Keysym.w => .w,
                        xkb.Keysym.a => .a,
                        xkb.Keysym.s => .s,
                        xkb.Keysym.d => .d,
                        xkb.Keysym.i => .i,
                        xkb.Keysym.j => .j,
                        xkb.Keysym.k => .k,
                        xkb.Keysym.l => .l,
                        xkb.Keysym.q => if (event.state == .pressed) {
                            server.wl_server.destroy();
                            continue;
                        } else null,
                        xkb.Keysym.Escape => if (event.state == .pressed) {
                            std.log.info("switching to normal mode", .{});
                            server.keyboard_mode = .normal;
                            continue;
                        } else null,
                        else => null,
                    };

                    if (key_enum) |k| {
                        // Update held key state
                        if (event.state == .pressed) {
                            m.insert(k);
                        } else {
                            m.remove(k);
                        }
                    }
                },
                .normal => {
                    switch (@intFromEnum(sym)) {
                        xkb.Keysym.Escape => if (event.state == .pressed) {
                            std.log.info("switching to movement mode", .{});
                            server.keyboard_mode = .{ .movement = .{} };
                            continue;
                        },
                        else => {},
                    }

                    _ = server.seat.keyboardNotifyKey(event.time_msec, event.keycode, event.state);
                },
            }
        }

        server.seat.setKeyboard(wlr_keyboard);
    }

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
            \\uniform mat4 view;
            \\uniform mat4 projection;
            \\void main() {
            \\    gl_Position = projection * view * model * vec4(aPos, 1.0);
            \\    TexCoord = aTexCoord;
            \\}
        ;

        const fragment_src =
            \\precision mediump float;
            \\varying vec2 TexCoord;
            \\uniform sampler2D texture;
            \\void main() {
            \\    // gl_FragColor = vec4(1.0, 0.0, 1.0, 1.0);
            \\    gl_FragColor = texture2D(texture, TexCoord);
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
            -0.5, -0.5, 0.0, 1.0, 1.0,
            0.5,  -0.5, 0.0, 0.0, 1.0,
            0.5,  0.5,  0.0, 0.0, 0.0,
            -0.5, 0.5,  0.0, 1.0, 0.0,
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

    fn renderTexturedQuad(self: *const @This(), texture: c_uint, model: Mat4, view: Mat4, projection: Mat4) void {
        gl.glUseProgram(self.program);

        if (texture == 0) {
            std.log.err("Attempting to render with texture ID 0!", .{});
            return;
        }

        // SET TEXTURE PARAMETERS ON WLROOTS TEXTURE
        gl.glBindTexture(gl.GL_TEXTURE_2D, texture);
        const bind_err = gl.glGetError();
        if (bind_err != gl.GL_NO_ERROR) {
            std.log.err("Error binding texture {}: 0x{X}", .{ texture, bind_err });
        }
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

        // On set les transformations
        const model2world_loc = gl.glGetUniformLocation(self.program, "model");
        const world2camera_loc = gl.glGetUniformLocation(self.program, "view");
        const camera2clip_loc = gl.glGetUniformLocation(self.program, "projection");

        const tex_loc = gl.glGetUniformLocation(self.program, "texture");

        gl.glUniformMatrix4fv(model2world_loc, 1, gl.GL_TRUE, &model.data);
        gl.glUniformMatrix4fv(world2camera_loc, 1, gl.GL_TRUE, &view.data);
        gl.glUniformMatrix4fv(camera2clip_loc, 1, gl.GL_TRUE, &projection.data);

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

fn mat4Perspective(fov_radians: f32, aspect: f32, near: f32, far: f32) Mat4 {
    const f = 1.0 / @tan(fov_radians / 2.0);
    const range_inv = 1.0 / (far - near);

    // return [_]f32{
    //     f / aspect, 0.0, 0.0,                       0.0,
    //     0.0,        f,   0.0,                       0.0,
    //     0.0,        0.0, -(near + far) * range_inv, 2.0 * near * far * range_inv,
    //     0.0,        0.0, 1.0,                       0.0,
    // };

    // return [_]f32{
    //     f / aspect, 0.0, 0.0, 0.0,
    //     0.0,        f,   0.0, 0.0,
    //     0.0,        0.0, 1.0, 0.0,
    //     0.0,        0.0, 0.0, 1.0,
    // };

    return Mat4.fromArray([_]f32{
        f / aspect, 0.0, 0.0,             0.0,
        0.0,        f,   0.0,             0.0,
        0.0,        0.0, far * range_inv, -near * far * range_inv,
        0.0,        0.0, 1.0,             0.0,
    });
}

const mat4_identity: Mat4 = [_]f32{
    1.0, 0.0, 0.0, 0.0,
    0.0, 1.0, 0.0, 0.0,
    0.0, 0.0, 1.0, 0.0,
    0.0, 0.0, 0.0, 1.0,
};

const BillboardCoord = struct {
    x: f32,
    y: f32,
    z: f32,
    yaw: f32,
    scale: f32,

    pub fn plane(self: @This()) Plane {
        return .{
            .origin = Vec4.fromArray([_]f32{ self.x, self.y, self.z, 1.0 }),
            .normal = Vec4.xyz1(@sin(self.yaw), 0.0, @cos(self.yaw)),
        };
    }

    fn modelMatrix(c: BillboardCoord) Mat4 {
        const cos = @cos(c.yaw);
        const sin = @sin(c.yaw);

        const scale = c.scale;
        const x = c.x;
        const y = c.y;
        const z = c.z;

        return Mat4.fromArray([_]f32{
            cos * scale,  0.0,   scale * sin, x,
            0.0,          scale, 0.0,         y,
            -scale * sin, 0.0,   scale * cos, z,
            0.0,          0.0,   0.0,         1.0,
        });
    }
};

const Camera = struct {
    origin: Vec4 = .{
        .z = -1,
        .w = 1,
    },

    yaw: f32 = 0.0,
    pitch: f32 = 0.0,

    fn getViewMatrix(self: Camera) Mat4 {
        const cos_yaw = @cos(self.yaw);
        const sin_yaw = @sin(self.yaw);
        const cos_pitch = @cos(self.pitch);
        const sin_pitch = @sin(self.pitch);

        // Build camera matrix (camera to world), then invert it
        // Yaw rotation (around Y)
        const yaw_rot = Mat4.fromArray([_]f32{
            cos_yaw,  0.0, sin_yaw, 0.0,
            0.0,      1.0, 0.0,     0.0,
            -sin_yaw, 0.0, cos_yaw, 0.0,
            0.0,      0.0, 0.0,     1.0,
        });

        // Pitch rotation (around X)
        const pitch_rot = Mat4.fromArray([_]f32{
            1.0, 0.0,       0.0,        0.0,
            0.0, cos_pitch, -sin_pitch, 0.0,
            0.0, sin_pitch, cos_pitch,  0.0,
            0.0, 0.0,       0.0,        1.0,
        });

        // Multiply: pitch * yaw
        const rot = yaw_rot.matMul(pitch_rot);

        // Transpose rotation (invert it)
        const rot_inv = rot.transpose();

        // Translation (negate position)
        const trans = Mat4.fromArray([_]f32{
            1.0, 0.0, 0.0, -self.origin.x,
            0.0, 1.0, 0.0, -self.origin.y,
            0.0, 0.0, 1.0, -self.origin.z,
            0.0, 0.0, 0.0, 1.0,
        });

        // View = rotation_inv * translation
        return rot_inv.matMul(trans);
    }

    fn moveForward(self: *Camera, amount: f32) void {
        self.origin.x += @cos(self.pitch) * @sin(self.yaw) * amount;
        self.origin.z += @cos(self.pitch) * @cos(self.yaw) * amount;
    }

    fn moveRight(self: *Camera, amount: f32) void {
        self.origin.x += @cos(self.yaw) * amount;
        self.origin.z -= @sin(self.yaw) * amount;
    }

    fn lookUp(self: *Camera, amount: f32) void {
        self.pitch += amount;
    }

    fn lookRight(self: *Camera, amount: f32) void {
        self.yaw += amount;
    }

    fn rayTowards(self: Camera, x: f32, y: f32) Ray {
        const view = self.getViewMatrix();

        const direction = Vec4.fromArray([_]f32{ x, y, 1.0, 0.0 });

        const inverse_view = view.homogeneousInverse();

        return .{
            .origin = self.origin,
            .direction = inverse_view.vecMul(direction),
        };
    }
};

const MovementKey = enum {
    w,
    a,
    s,
    d,

    i,
    j,
    k,
    l,
};

const Pointer = struct {
    x: f32 = 0.0,
    y: f32 = 0.0,
};

fn timeMsec() u32 {
    const ts = std.posix.clock_gettime(std.posix.CLOCK.MONOTONIC) catch @panic("");
    const time_msec: u32 = @intCast(@mod(ts.sec * 1000 + @divTrunc(ts.nsec, 1_000_000), std.math.maxInt(u32)));
    return time_msec;
}

fn translateScaleXY(x: f32, y: f32, sx: f32, sy: f32) Mat4 {
    return .fromArray([_]f32{
        sx,  0.0, 0.0, x,
        0.0, sy,  0.0, y,
        0.0, 0.0, 1.0, 0.0,
        0.0, 0.0, 0.0, 1.0,
    });
}

const TestRenderer = struct {
    program: c_uint,
    vbo: c_uint,
    ebo: c_uint,
    initialized: bool = false,

    fn init() !@This() {
        const vertex_src =
            \\attribute vec3 aPos;
            \\uniform mat4 model;
            \\uniform mat4 view;
            \\uniform mat4 projection;
            \\void main() {
            \\    gl_Position = projection * view * model * vec4(aPos, 1.0);
            \\}
        ;

        const fragment_src =
            \\precision mediump float;
            \\void main() {
            \\    gl_FragColor = vec4(1.0, 0.0, 1.0, 1.0);
            \\}
        ;

        const vertex_shader = try compileShader(vertex_src, gl.GL_VERTEX_SHADER);
        defer gl.glDeleteShader(vertex_shader);
        const fragment_shader = try compileShader(fragment_src, gl.GL_FRAGMENT_SHADER);
        defer gl.glDeleteShader(fragment_shader);

        const program = gl.glCreateProgram();
        gl.glAttachShader(program, vertex_shader);
        gl.glAttachShader(program, fragment_shader);
        gl.glLinkProgram(program);

        var success: c_int = undefined;
        gl.glGetProgramiv(program, gl.GL_LINK_STATUS, &success);
        if (success == 0) {
            return error.ShaderLinkingFailed;
        }

        const vertices = [_]f32{
            -0.5, -0.5, 0.0,
            0.5,  -0.5, 0.0,
            0.5,  0.5,  0.0,
            -0.5, 0.5,  0.0,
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

        return .{ .program = program, .vbo = vbo, .ebo = ebo, .initialized = true };
    }

    fn render(self: *const @This(), model: Mat4, view: Mat4, projection: Mat4) void {
        gl.glUseProgram(self.program);

        gl.glBindBuffer(gl.GL_ARRAY_BUFFER, self.vbo);
        gl.glBindBuffer(gl.GL_ELEMENT_ARRAY_BUFFER, self.ebo);

        const pos_attrib = gl.glGetAttribLocation(self.program, "aPos");
        gl.glEnableVertexAttribArray(@intCast(pos_attrib));
        gl.glVertexAttribPointer(@intCast(pos_attrib), 3, gl.GL_FLOAT, gl.GL_FALSE, 3 * @sizeOf(f32), null);

        const model_loc = gl.glGetUniformLocation(self.program, "model");
        const view_loc = gl.glGetUniformLocation(self.program, "view");
        const proj_loc = gl.glGetUniformLocation(self.program, "projection");

        gl.glUniformMatrix4fv(model_loc, 1, gl.GL_TRUE, &model.data);
        gl.glUniformMatrix4fv(view_loc, 1, gl.GL_TRUE, &view.data);
        gl.glUniformMatrix4fv(proj_loc, 1, gl.GL_TRUE, &projection.data);

        gl.glDrawElements(gl.GL_TRIANGLES, 6, gl.GL_UNSIGNED_INT, null);

        gl.glDisableVertexAttribArray(@intCast(pos_attrib));
        gl.glBindBuffer(gl.GL_ARRAY_BUFFER, 0);
        gl.glBindBuffer(gl.GL_ELEMENT_ARRAY_BUFFER, 0);
    }
};

var test_renderer: ?TestRenderer = null;

fn renderTestQuad(view: Mat4, projection: Mat4) void {
    if (test_renderer == null) {
        test_renderer = TestRenderer.init() catch |err| {
            std.log.err("Failed to init test renderer: {}", .{err});
            return;
        };
    }

    // Identity model = quad at origin, size 1x1
    const model = Mat4.fromArray([_]f32{
        1, 0, 0, 0,
        0, 1, 0, 0,
        0, 0, 1, -0.5, // z = -0.5 (in front of camera)
        0, 0, 0, 1,
    });

    test_renderer.?.render(model, view, projection);
}
