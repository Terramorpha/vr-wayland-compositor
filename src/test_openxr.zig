// test_openxr_flags.zig
// Try different swapchain usage flags

const std = @import("std");

const gl = @cImport({
    @cInclude("GL/gl.h");
    @cInclude("GL/glext.h");
});

const egl = @cImport({
    @cInclude("EGL/egl.h");
});

const xr = @cImport({
    @cInclude("EGL/egl.h");
    @cDefine("XR_USE_GRAPHICS_API_OPENGL", "1");
    @cDefine("XR_USE_PLATFORM_EGL", "1");
    @cInclude("openxr/openxr.h");
    @cInclude("openxr/openxr_platform.h");
});

fn check(result: xr.XrResult) !void {
    if (result != xr.XR_SUCCESS) {
        std.log.err("OpenXR error: {}", .{result});
        return error.OpenXRError;
    }
}

const Swapchain = struct {
    handle: xr.XrSwapchain,
    width: u32,
    height: u32,
    images: []xr.XrSwapchainImageOpenGLKHR,
};

pub fn main() !void {
    std.log.info("=== OpenXR Usage Flags Test ===", .{});

    // ===== EGL Setup =====
    const egl_display = egl.eglGetDisplay(egl.EGL_DEFAULT_DISPLAY);
    if (egl_display == egl.EGL_NO_DISPLAY) return error.NoDisplay;

    var major: egl.EGLint = undefined;
    var minor: egl.EGLint = undefined;
    if (egl.eglInitialize(egl_display, &major, &minor) == egl.EGL_FALSE) return error.EGLInitFailed;

    const config_attribs = [_]egl.EGLint{
        egl.EGL_SURFACE_TYPE,    egl.EGL_PBUFFER_BIT,
        egl.EGL_RENDERABLE_TYPE, egl.EGL_OPENGL_BIT,
        egl.EGL_RED_SIZE,        8,
        egl.EGL_GREEN_SIZE,      8,
        egl.EGL_BLUE_SIZE,       8,
        egl.EGL_ALPHA_SIZE,      8,
        egl.EGL_NONE,
    };

    var egl_config: egl.EGLConfig = undefined;
    var num_configs: egl.EGLint = undefined;
    if (egl.eglChooseConfig(egl_display, &config_attribs, &egl_config, 1, &num_configs) == egl.EGL_FALSE) {
        return error.ConfigFailed;
    }

    if (egl.eglBindAPI(egl.EGL_OPENGL_API) == egl.EGL_FALSE) {
        return error.BindAPIFailed;
    }

    const context_attribs = [_]egl.EGLint{egl.EGL_NONE};
    const egl_context = egl.eglCreateContext(egl_display, egl_config, egl.EGL_NO_CONTEXT, &context_attribs);
    if (egl_context == egl.EGL_NO_CONTEXT) return error.ContextFailed;

    _ = egl.eglMakeCurrent(egl_display, egl.EGL_NO_SURFACE, egl.EGL_NO_SURFACE, egl_context);

    // ===== OpenXR Setup =====
    var instance: xr.XrInstance = undefined;
    try check(xr.xrCreateInstance(&.{
        .type = xr.XR_TYPE_INSTANCE_CREATE_INFO,
        .next = null,
        .createFlags = 0,
        .applicationInfo = .{
            .applicationName = pad(128, "Flags Test"),
            .applicationVersion = 1,
            .engineName = pad(128, "None"),
            .engineVersion = 1,
            .apiVersion = xr.XR_CURRENT_API_VERSION,
        },
        .enabledApiLayerCount = 0,
        .enabledApiLayerNames = null,
        .enabledExtensionCount = 2,
        .enabledExtensionNames = &[_][*:0]const u8{
            "XR_MNDX_egl_enable",
            "XR_KHR_opengl_enable",
        },
    }, &instance));

    var system_id: xr.XrSystemId = undefined;
    try check(xr.xrGetSystem(instance, &.{
        .type = xr.XR_TYPE_SYSTEM_GET_INFO,
        .next = null,
        .formFactor = xr.XR_FORM_FACTOR_HEAD_MOUNTED_DISPLAY,
    }, &system_id));

    var get_requirements_fn: xr.PFN_xrGetOpenGLGraphicsRequirementsKHR = null;
    try check(xr.xrGetInstanceProcAddr(instance, "xrGetOpenGLGraphicsRequirementsKHR", @ptrCast(&get_requirements_fn)));
    var graphics_requirements: xr.XrGraphicsRequirementsOpenGLKHR = .{
        .type = xr.XR_TYPE_GRAPHICS_REQUIREMENTS_OPENGL_KHR,
        .next = null,
        .minApiVersionSupported = 0,
        .maxApiVersionSupported = 0,
    };
    try check(get_requirements_fn.?(instance, system_id, &graphics_requirements));

    var session: xr.XrSession = undefined;
    const binding: xr.XrGraphicsBindingEGLMNDX = .{
        .type = xr.XR_TYPE_GRAPHICS_BINDING_EGL_MNDX,
        .next = null,
        .getProcAddress = egl.eglGetProcAddress,
        .display = egl_display,
        .config = egl_config,
        .context = egl_context,
    };
    try check(xr.xrCreateSession(instance, &.{
        .type = xr.XR_TYPE_SESSION_CREATE_INFO,
        .next = @ptrCast(&binding),
        .createFlags = 0,
        .systemId = system_id,
    }, &session));

    var space: xr.XrSpace = undefined;
    try check(xr.xrCreateReferenceSpace(session, &.{
        .type = xr.XR_TYPE_REFERENCE_SPACE_CREATE_INFO,
        .next = null,
        .referenceSpaceType = xr.XR_REFERENCE_SPACE_TYPE_LOCAL,
        .poseInReferenceSpace = .{
            .orientation = .{ .x = 0, .y = 0, .z = 0, .w = 1 },
            .position = .{ .x = 0, .y = 0, .z = 0 },
        },
    }, &space));

    var view_count: u32 = 0;
    try check(xr.xrEnumerateViewConfigurationViews(instance, system_id, xr.XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO, 0, &view_count, null));
    var view_configs: [2]xr.XrViewConfigurationView = undefined;
    for (&view_configs) |*v| v.* = .{ .type = xr.XR_TYPE_VIEW_CONFIGURATION_VIEW, .next = null, .recommendedImageRectWidth = 0, .maxImageRectWidth = 0, .recommendedImageRectHeight = 0, .maxImageRectHeight = 0, .recommendedSwapchainSampleCount = 0, .maxSwapchainSampleCount = 0 };
    try check(xr.xrEnumerateViewConfigurationViews(instance, system_id, xr.XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO, 2, &view_count, &view_configs));

    const use_width: u32 = view_configs[0].recommendedImageRectWidth;
    const use_height: u32 = view_configs[0].recommendedImageRectHeight;
    std.log.info("Using {}x{}", .{ use_width, use_height });

    var format_count: u32 = 0;
    try check(xr.xrEnumerateSwapchainFormats(session, 0, &format_count, null));
    var formats: [32]i64 = undefined;
    try check(xr.xrEnumerateSwapchainFormats(session, 32, &format_count, &formats));

    var chosen_format: i64 = formats[0];
    for (formats[0..format_count]) |fmt| {
        if (fmt == 0x8058) {
            chosen_format = fmt;
            break;
        }
    }

    // Try different usage flags
    const usage_flags: u64 =
        xr.XR_SWAPCHAIN_USAGE_COLOR_ATTACHMENT_BIT |
        xr.XR_SWAPCHAIN_USAGE_SAMPLED_BIT |
        xr.XR_SWAPCHAIN_USAGE_TRANSFER_DST_BIT;

    std.log.info("Using usage flags: 0x{X}", .{usage_flags});

    var swapchains: [2]Swapchain = undefined;
    for (&swapchains, 0..) |*sc, eye| {
        var handle: xr.XrSwapchain = undefined;
        try check(xr.xrCreateSwapchain(session, &.{
            .type = xr.XR_TYPE_SWAPCHAIN_CREATE_INFO,
            .next = null,
            .createFlags = 0,
            .usageFlags = usage_flags,
            .format = chosen_format,
            .sampleCount = 1,
            .width = use_width,
            .height = use_height,
            .faceCount = 1,
            .arraySize = 1,
            .mipCount = 1,
        }, &handle));

        var image_count: u32 = 0;
        try check(xr.xrEnumerateSwapchainImages(handle, 0, &image_count, null));

        const images = try std.heap.page_allocator.alloc(xr.XrSwapchainImageOpenGLKHR, image_count);
        for (images) |*img| img.* = .{ .type = xr.XR_TYPE_SWAPCHAIN_IMAGE_OPENGL_KHR, .next = null, .image = 0 };
        try check(xr.xrEnumerateSwapchainImages(handle, image_count, &image_count, @ptrCast(images.ptr)));

        sc.* = .{ .handle = handle, .width = use_width, .height = use_height, .images = images };
        std.log.info("Swapchain {}: tex {}", .{ eye, images[0].image });
    }

    try check(xr.xrBeginSession(session, &.{
        .type = xr.XR_TYPE_SESSION_BEGIN_INFO,
        .next = null,
        .primaryViewConfigurationType = xr.XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO,
    }));

    // Create pattern - simpler this time, just solid quadrants
    const pixel_count = use_width * use_height;
    var left_pixels = try std.heap.page_allocator.alloc(u8, pixel_count * 4);
    var right_pixels = try std.heap.page_allocator.alloc(u8, pixel_count * 4);

    // Left: quadrants (no gradient to keep it simple)
    for (0..use_height) |y| {
        for (0..use_width) |x| {
            const i = (y * use_width + x) * 4;
            const in_top = y < use_height / 2;
            const in_left = x < use_width / 2;

            if (in_top and in_left) {
                left_pixels[i + 0] = 255;
                left_pixels[i + 1] = 0;
                left_pixels[i + 2] = 0;
            } else if (in_top and !in_left) {
                left_pixels[i + 0] = 0;
                left_pixels[i + 1] = 255;
                left_pixels[i + 2] = 0;
            } else if (!in_top and in_left) {
                left_pixels[i + 0] = 0;
                left_pixels[i + 1] = 0;
                left_pixels[i + 2] = 255;
            } else {
                left_pixels[i + 0] = 255;
                left_pixels[i + 1] = 255;
                left_pixels[i + 2] = 0;
            }
            left_pixels[i + 3] = 255;
        }
    }

    // Right: checkerboard
    for (0..use_height) |y| {
        for (0..use_width) |x| {
            const i = (y * use_width + x) * 4;
            const is_white = ((x / 32) + (y / 32)) % 2 == 0;
            const val: u8 = if (is_white) 255 else 50;
            right_pixels[i + 0] = val;
            right_pixels[i + 1] = val;
            right_pixels[i + 2] = val;
            right_pixels[i + 3] = 255;
        }
    }

    std.log.info("Running...", .{});

    var frame_count: u32 = 0;

    while (true) : (frame_count += 1) {
        var event_buffer: xr.XrEventDataBuffer = .{ .type = xr.XR_TYPE_EVENT_DATA_BUFFER, .next = null };
        while (xr.xrPollEvent(instance, &event_buffer) == xr.XR_SUCCESS) {
            if (event_buffer.type == xr.XR_TYPE_EVENT_DATA_SESSION_STATE_CHANGED) {
                const state_event: *xr.XrEventDataSessionStateChanged = @ptrCast(@alignCast(&event_buffer));
                std.log.info("Session state: {}", .{state_event.state});
            }
        }

        var frame_state: xr.XrFrameState = .{ .type = xr.XR_TYPE_FRAME_STATE, .next = null, .predictedDisplayTime = 0, .predictedDisplayPeriod = 0, .shouldRender = 0 };
        try check(xr.xrWaitFrame(session, &.{ .type = xr.XR_TYPE_FRAME_WAIT_INFO, .next = null }, &frame_state));
        try check(xr.xrBeginFrame(session, &.{ .type = xr.XR_TYPE_FRAME_BEGIN_INFO, .next = null }));

        var layers: [1]*const xr.XrCompositionLayerBaseHeader = undefined;
        var layer_count: u32 = 0;
        var projection_views: [2]xr.XrCompositionLayerProjectionView = undefined;
        var projection_layer: xr.XrCompositionLayerProjection = undefined;

        if (frame_state.shouldRender != 0) {
            _ = egl.eglMakeCurrent(egl_display, egl.EGL_NO_SURFACE, egl.EGL_NO_SURFACE, egl_context);

            var views: [2]xr.XrView = undefined;
            for (&views) |*v| v.* = .{ .type = xr.XR_TYPE_VIEW, .next = null, .pose = undefined, .fov = undefined };
            var view_count_out: u32 = 2;
            var view_state: xr.XrViewState = .{ .type = xr.XR_TYPE_VIEW_STATE, .next = null, .viewStateFlags = 0 };
            try check(xr.xrLocateViews(session, &.{
                .type = xr.XR_TYPE_VIEW_LOCATE_INFO,
                .next = null,
                .viewConfigurationType = xr.XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO,
                .displayTime = frame_state.predictedDisplayTime,
                .space = space,
            }, &view_state, 2, &view_count_out, &views));

            for (&swapchains, 0..) |*sc, eye| {
                var image_index: u32 = undefined;
                try check(xr.xrAcquireSwapchainImage(sc.handle, &.{ .type = xr.XR_TYPE_SWAPCHAIN_IMAGE_ACQUIRE_INFO, .next = null }, &image_index));
                try check(xr.xrWaitSwapchainImage(sc.handle, &.{ .type = xr.XR_TYPE_SWAPCHAIN_IMAGE_WAIT_INFO, .next = null, .timeout = xr.XR_INFINITE_DURATION }));

                const gl_texture = sc.images[image_index].image;
                const pixels = if (eye == 0) left_pixels else right_pixels;

                gl.glBindTexture(gl.GL_TEXTURE_2D, gl_texture);
                gl.glTexSubImage2D(
                    gl.GL_TEXTURE_2D,
                    0,
                    0,
                    0,
                    @intCast(sc.width),
                    @intCast(sc.height),
                    gl.GL_RGBA,
                    gl.GL_UNSIGNED_BYTE,
                    pixels.ptr,
                );
                gl.glBindTexture(gl.GL_TEXTURE_2D, 0);
                gl.glFinish();

                try check(xr.xrReleaseSwapchainImage(sc.handle, &.{ .type = xr.XR_TYPE_SWAPCHAIN_IMAGE_RELEASE_INFO, .next = null }));

                projection_views[eye] = .{
                    .type = xr.XR_TYPE_COMPOSITION_LAYER_PROJECTION_VIEW,
                    .next = null,
                    .pose = views[eye].pose,
                    .fov = views[eye].fov,
                    .subImage = .{
                        .swapchain = sc.handle,
                        .imageRect = .{ .offset = .{ .x = 0, .y = 0 }, .extent = .{ .width = @intCast(sc.width), .height = @intCast(sc.height) } },
                        .imageArrayIndex = 0,
                    },
                };
            }

            projection_layer = .{
                .type = xr.XR_TYPE_COMPOSITION_LAYER_PROJECTION,
                .next = null,
                .layerFlags = 0,
                .space = space,
                .viewCount = 2,
                .views = &projection_views,
            };
            layers[0] = @ptrCast(&projection_layer);
            layer_count = 1;
        }

        try check(xr.xrEndFrame(session, &.{
            .type = xr.XR_TYPE_FRAME_END_INFO,
            .next = null,
            .displayTime = frame_state.predictedDisplayTime,
            .environmentBlendMode = xr.XR_ENVIRONMENT_BLEND_MODE_OPAQUE,
            .layerCount = layer_count,
            .layers = if (layer_count > 0) &layers else null,
        }));

        if (frame_count % 100 == 0) {
            std.log.info("Frame {}", .{frame_count});
        }
    }
}

fn pad(comptime size: usize, thing: []const u8) [size]u8 {
    var out: [size]u8 = undefined;
    std.mem.copyForwards(u8, out[0..], thing);
    out[thing.len] = 0;
    return out;
}
