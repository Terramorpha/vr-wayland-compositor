// Backend.zig

const std = @import("std");
const gpa = std.heap.c_allocator;

const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");

const arrays = @import("./arrays.zig");
const Mat4 = arrays.Mat4;
const xr = @import("./openxr.zig");
const xr_c = xr.xr_c;

const gl = @cImport({
    @cInclude("GLES2/gl2.h");
    @cInclude("GLES2/gl2ext.h");
});

const wlr_c = @cImport({
    @cInclude("wlr/render/egl.h");
    @cInclude("wlr/render/gles2.h");
});

const egl_c = @cImport({
    @cInclude("EGL/egl.h");
});

const Backend = @This();

event_loop: *wl.EventLoop,

backend: wlr.Backend,

egl_display: egl_c.EGLDisplay,
egl_context: egl_c.EGLContext,
egl_config: egl_c.EGLConfig,

renderer: *wlr.Renderer,

frame_timer: ?*wl.EventSource = null,

instance: xr.Instance,
session: xr.Session,

frame: wl.Signal(*FrameEvent),

pub const FrameEvent = struct {
    const Eye = struct {
        gl_texture: c_uint,
        height: u32,
        width: u32,
        view: xr_c.XrView,

        pub fn viewMatrix(self: @This()) Mat4 {
            const pose = self.view.pose;

            // Quaternion to rotation matrix
            const q = pose.orientation;
            const x = q.x;
            const y = q.y;
            const z = q.z;
            const w = q.w;

            // This is the pose matrix (transforms from local to world)
            // We need its inverse for the view matrix
            const rot = Mat4.fromArray([_]f32{
                1 - 2 * (y * y + z * z), 2 * (x * y - w * z),     2 * (x * z + w * y),     0,
                2 * (x * y + w * z),     1 - 2 * (x * x + z * z), 2 * (y * z - w * x),     0,
                2 * (x * z - w * y),     2 * (y * z + w * x),     1 - 2 * (x * x + y * y), 0,
                0,                       0,                       0,                       1,
            });

            const p = pose.position;

            // View matrix = inverse of pose
            // For a rigid transform: inverse = R^T * (-R^T * t)
            const rot_inv = rot.transpose();

            const neg_pos = rot_inv.vecMul(.{ .x = p.x, .y = p.y, .z = p.z, .w = 1.0 });

            return Mat4.fromArray([_]f32{
                rot_inv.data[0], rot_inv.data[1], rot_inv.data[2],  -neg_pos.x,
                rot_inv.data[4], rot_inv.data[5], rot_inv.data[6],  -neg_pos.y,
                rot_inv.data[8], rot_inv.data[9], rot_inv.data[10], -neg_pos.z,
                0,               0,               0,                1,
            });
        }

        pub fn projectionMatrix(self: @This()) Mat4 {
            const fov = self.view.fov;
            const near = 0.1;
            const far = 100.0;

            const tan_left = std.math.tan(fov.angleLeft);
            const tan_right = std.math.tan(fov.angleRight);
            const tan_up = std.math.tan(fov.angleUp);
            const tan_down = std.math.tan(fov.angleDown);

            const tan_width = tan_right - tan_left;
            const tan_height = tan_up - tan_down;

            return Mat4.fromArray([_]f32{
                2 / tan_width, 0,              (tan_right + tan_left) / tan_width, 0,
                0,             2 / tan_height, (tan_up + tan_down) / tan_height,   0,
                0,             0,              -(far + near) / (far - near),       -2 * far * near / (far - near),
                0,             0,              -1,                                 0,
            });
        }
    };
    eyes: []Eye,
};

const BackendImpl = extern struct {
    start: *const fn (backend: *wlr.Backend) callconv(.c) bool,
    destroy: *const fn (backend: *wlr.Backend) callconv(.c) void,
    get_drm_fd: *const fn (backend: *wlr.Backend) callconv(.c) c_int,
    get_buffer_caps: *const fn (backend: *wlr.Backend) callconv(.c) u32,
};

const impl: BackendImpl = .{
    .start = &startImpl,
    .destroy = &destroyImpl,
    .get_drm_fd = &getDrmFdImpl,
    .get_buffer_caps = &getBufferCapsImpl,
};

fn startImpl(backend: *wlr.Backend) callconv(.c) bool {
    const self: *Backend = @fieldParentPtr("backend", backend);

    // 4. Start the frame timer
    self.frame_timer = self.event_loop.addTimer(*Backend, callback, self) catch unreachable;

    // Fire immediately to start the loop
    self.frame_timer.?.timerUpdate(10) catch unreachable;

    std.log.info("Backend started successfully", .{});
    return true;
}

fn handleEvents(self: *Backend) void {
    var event_buffer: xr_c.XrEventDataBuffer = .{
        .type = xr_c.XR_TYPE_EVENT_DATA_BUFFER,
        .next = null,
    };

    while (xr_c.xrPollEvent(self.instance.base, &event_buffer) == xr_c.XR_SUCCESS) {
        switch (event_buffer.type) {
            xr_c.XR_TYPE_EVENT_DATA_SESSION_STATE_CHANGED => {
                const state_event: *xr_c.XrEventDataSessionStateChanged = @ptrCast(@alignCast(&event_buffer));
                std.log.info("Session state changed to: {}", .{state_event.state});

                // Handle state transitions
                switch (state_event.state) {
                    xr_c.XR_SESSION_STATE_READY => {
                        std.log.info("Session READY - beginning session", .{});
                        // Session already begun in startImpl, so this might be redundant
                    },
                    xr_c.XR_SESSION_STATE_SYNCHRONIZED => {
                        std.log.info("Session SYNCHRONIZED", .{});
                    },
                    xr_c.XR_SESSION_STATE_VISIBLE => {
                        std.log.info("Session VISIBLE", .{});
                    },
                    xr_c.XR_SESSION_STATE_FOCUSED => {
                        std.log.info("Session FOCUSED - rendering enabled", .{});
                    },
                    else => {},
                }
            },
            else => {
                std.log.info("Unhandled event type: {}", .{event_buffer.type});
            },
        }
    }
}

fn callback(self: *Backend) c_int {
    self.handleEvents();

    const wait_info: xr_c.XrFrameWaitInfo = .{
        .type = xr_c.XR_TYPE_FRAME_WAIT_INFO,
        .next = null,
    };

    var frame_state: xr_c.XrFrameState = .{
        .type = xr_c.XR_TYPE_FRAME_STATE,
        .next = null,
        // .predictedDisplayTime = 0,
        // .predictedDisplayPeriod = 0,
        // .shouldRender = 0,
    };

    xr.unwrap(xr.waitFrame(
        self.session.base,
        &wait_info,
        &frame_state,
    )) catch unreachable;

    const begin_info: xr_c.XrFrameBeginInfo = .{
        .type = xr_c.XR_TYPE_FRAME_BEGIN_INFO,
        .next = null,
    };
    xr.unwrap(xr.beginFrame(self.session.base, &begin_info)) catch unreachable;

    if (frame_state.shouldRender != 0) {
        // Make EGL context current BEFORE rendering
        if (egl_c.eglMakeCurrent(
            self.egl_display,
            egl_c.EGL_NO_SURFACE,
            egl_c.EGL_NO_SURFACE,
            self.egl_context,
        ) == egl_c.EGL_FALSE) {
            std.log.err("Failed to make context current", .{});
        }

        // Query view poses and FOVs
        var views: [2]xr_c.XrView = undefined;
        for (&views) |*view| {
            view.* = .{
                .type = xr_c.XR_TYPE_VIEW,
                .next = null,
                .pose = undefined,
                .fov = undefined,
            };
        }

        _ = self.session.locateViews(frame_state.predictedDisplayTime, &views) catch unreachable;

        var projection_views: [2]xr_c.XrCompositionLayerProjectionView = undefined;

        var eyes: [2]FrameEvent.Eye = .{
            .{
                .view = views[0],
                .gl_texture = undefined,
                .width = undefined,
                .height = undefined,
            },
            .{
                .view = views[1],
                .gl_texture = undefined,
                .width = undefined,
                .height = undefined,
            },
        };

        for (self.session.swapchains[0..], 0..) |*chain, eye_index| {
            var image_index: u32 = undefined;
            xr.unwrap(xr_c.xrAcquireSwapchainImage(
                chain.handle,
                &.{
                    .type = xr_c.XR_TYPE_SWAPCHAIN_IMAGE_ACQUIRE_INFO,
                    .next = null,
                },
                &image_index,
            )) catch unreachable;

            xr.unwrap(xr_c.xrWaitSwapchainImage(
                chain.handle,
                &.{
                    .type = xr_c.XR_TYPE_SWAPCHAIN_IMAGE_WAIT_INFO,
                    .next = null,
                    .timeout = xr_c.XR_INFINITE_DURATION,
                },
            )) catch unreachable;

            projection_views[eye_index] = .{
                .type = xr_c.XR_TYPE_COMPOSITION_LAYER_PROJECTION_VIEW,
                .next = null,
                .pose = views[eye_index].pose,
                .fov = views[eye_index].fov,
                .subImage = .{
                    .swapchain = chain.handle,
                    .imageRect = .{
                        .offset = .{ .x = 0, .y = 0 },
                        .extent = .{
                            .width = @intCast(chain.width),
                            .height = @intCast(chain.height),
                        },
                    },
                    .imageArrayIndex = 0,
                },
            };

            eyes[eye_index].gl_texture = chain.images[image_index].image;
            eyes[eye_index].height = chain.height;
            eyes[eye_index].width = chain.width;
        }

        var frame_event: FrameEvent = .{
            .eyes = eyes[0..],
        };

        self.frame.emit(&frame_event);

        for (self.session.swapchains, 0..) |chain, eye_index| {
            _ = eye_index; // autofix

            // 3d. Release the image
            xr.unwrap(xr_c.xrReleaseSwapchainImage(
                chain.handle,
                &.{
                    .type = xr_c.XR_TYPE_SWAPCHAIN_IMAGE_RELEASE_INFO,
                    .next = null,
                },
            )) catch unreachable;
        }

        // Create the projection layer
        const projection_layer: xr_c.XrCompositionLayerProjection = .{
            .type = xr_c.XR_TYPE_COMPOSITION_LAYER_PROJECTION,
            .next = null,
            .layerFlags = 0,
            .space = self.session.space,
            .viewCount = 2,
            .views = &projection_views,
        };

        // Submit the layer
        const layers: [1]*const xr_c.XrCompositionLayerBaseHeader = .{
            @ptrCast(&projection_layer),
        };

        const end_info: xr_c.XrFrameEndInfo = .{
            .type = xr_c.XR_TYPE_FRAME_END_INFO,
            .next = null,

            .displayTime = frame_state.predictedDisplayTime,
            .environmentBlendMode = xr_c.XR_ENVIRONMENT_BLEND_MODE_OPAQUE,
            .layerCount = 1,
            .layers = &layers,
        };

        xr.unwrap(xr.endFrame(self.session.base, &end_info)) catch unreachable;
    } else {
        const end_info: xr_c.XrFrameEndInfo = .{
            .type = xr_c.XR_TYPE_FRAME_END_INFO,
            .next = null,

            .displayTime = frame_state.predictedDisplayTime,
            .environmentBlendMode = xr_c.XR_ENVIRONMENT_BLEND_MODE_OPAQUE,
            .layerCount = 0,
            .layers = null,
        };

        xr.unwrap(xr.endFrame(self.session.base, &end_info)) catch unreachable;
    }

    self.frame_timer.?.timerUpdate(10) catch unreachable;
    return 0;
}

fn destroyImpl(backend: *wlr.Backend) callconv(.c) void {
    _ = backend; // autofix
    @panic("TODO");
}

fn getDrmFdImpl(backend: *wlr.Backend) callconv(.c) c_int {
    _ = backend; // autofix
    return -1;
}

fn getBufferCapsImpl(backend: *wlr.Backend) callconv(.c) u32 {
    _ = backend; // autofix
    @panic("TODO");
}

pub fn create(loop: *wl.EventLoop) !*@This() {
    const backend: *@This() = try gpa.create(@This());
    errdefer gpa.destroy(backend);

    // Get EGL display
    const egl_display = egl_c.eglGetDisplay(egl_c.EGL_DEFAULT_DISPLAY);
    if (egl_display == egl_c.EGL_NO_DISPLAY) {
        return error.NoEGLDisplay;
    }

    // Initialize EGL
    var major: egl_c.EGLint = undefined;
    var minor: egl_c.EGLint = undefined;
    if (egl_c.eglInitialize(egl_display, &major, &minor) == egl_c.EGL_FALSE) {
        return error.EGLInitFailed;
    }
    std.log.info("EGL {}.{} initialized", .{ major, minor });

    // Choose config
    const config_attribs = [_]egl_c.EGLint{
        egl_c.EGL_SURFACE_TYPE,    egl_c.EGL_PBUFFER_BIT,
        egl_c.EGL_RENDERABLE_TYPE, egl_c.EGL_OPENGL_ES2_BIT,
        egl_c.EGL_RED_SIZE,        8,
        egl_c.EGL_GREEN_SIZE,      8,
        egl_c.EGL_BLUE_SIZE,       8,
        egl_c.EGL_ALPHA_SIZE,      8,
        egl_c.EGL_DEPTH_SIZE,      24,
        egl_c.EGL_NONE,
    };

    var egl_config: egl_c.EGLConfig = undefined;
    var num_configs: egl_c.EGLint = undefined;
    if (egl_c.eglChooseConfig(
        egl_display,
        &config_attribs,
        &egl_config,
        1,
        &num_configs,
    ) == egl_c.EGL_FALSE or num_configs == 0) {
        return error.EGLChooseConfigFailed;
    }

    // Bind OpenGL ES API
    if (egl_c.eglBindAPI(egl_c.EGL_OPENGL_ES_API) == egl_c.EGL_FALSE) {
        return error.EGLBindAPIFailed;
    }

    // Create context
    const context_attribs = [_]egl_c.EGLint{
        egl_c.EGL_CONTEXT_CLIENT_VERSION, 2,
        egl_c.EGL_NONE,
    };

    const egl_context = egl_c.eglCreateContext(
        egl_display,
        egl_config,
        egl_c.EGL_NO_CONTEXT,
        &context_attribs,
    );

    if (egl_context == egl_c.EGL_NO_CONTEXT) {
        return error.EGLCreateContextFailed;
    }

    // Make it current
    if (egl_c.eglMakeCurrent(
        egl_display,
        egl_c.EGL_NO_SURFACE,
        egl_c.EGL_NO_SURFACE,
        egl_context,
    ) == egl_c.EGL_FALSE) {
        return error.EGLMakeCurrentFailed;
    }

    std.log.info("EGL context created and made current", .{});

    const renderer = wlr_c.wlr_gles2_renderer_create_with_drm_fd(-1);

    var instance = try xr.Instance.create();

    var system = try xr.System.create(&instance);

    const session = try xr.Session.create(
        &instance,
        &system,
        egl_display,
        egl_config,
        egl_context,
    );

    try session.begin();

    backend.* = .{
        .backend = .{
            .impl = @ptrCast(&impl),
            .buffer_caps = 0,
            .features = .{
                .timeline = false,
            },
            .events = undefined,
        },
        .event_loop = loop,
        .egl_display = egl_display,
        .egl_context = egl_context,
        .egl_config = egl_config,
        .renderer = @ptrCast(renderer),
        .instance = instance,
        .session = session,
        .frame = undefined,
    };

    backend.frame.init();

    backend.backend.events.destroy.init();
    backend.backend.events.new_input.init();
    backend.backend.events.new_output.init();

    return backend;
}

fn renderToTexture(gl_texture: u32, width: u32, height: u32, eye_index: usize) void {
    var fbo: gl.GLuint = undefined;
    gl.glGenFramebuffers(1, &fbo);
    gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, fbo);
    gl.glFramebufferTexture2D(gl.GL_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT0, gl.GL_TEXTURE_2D, gl_texture, 0);

    // Check framebuffer status
    const status = gl.glCheckFramebufferStatus(gl.GL_FRAMEBUFFER);
    if (status != gl.GL_FRAMEBUFFER_COMPLETE) {
        std.log.err("Framebuffer incomplete: 0x{X}", .{status});
        @panic("error");
    }

    gl.glViewport(0, 0, @intCast(width), @intCast(height));

    gl.glDisable(gl.GL_SCISSOR_TEST);

    if (eye_index == 0) {
        gl.glClearColor(0.0, 1.0, 0.0, 1.0); // Green instead of red
    } else {
        gl.glClearColor(1.0, 1.0, 0.0, 1.0); // Yellow instead of blue
    }

    // if (eye_index == 0) {
    //     gl.glClearColor(1.0, 0.0, 0.0, 1.0);
    // } else {
    //     gl.glClearColor(0.0, 0.0, 1.0, 1.0);
    // }
    gl.glClear(gl.GL_COLOR_BUFFER_BIT);

    // CRITICAL: Ensure rendering is complete before releasing to OpenXR
    gl.glFlush();
    gl.glFinish();

    gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, 0);
    gl.glDeleteFramebuffers(1, &fbo);
}
