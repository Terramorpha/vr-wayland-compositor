// openxr.zig

const std = @import("std");
const wlr = @import("wlroots");
const wlr_c = @cImport({
    @cInclude("wlr/backend.h");
});

const gl_c = @cImport({
    @cInclude("EGL/egl.h");
    @cInclude("GLES2/gl2.h");
    @cInclude("GLES2/gl2ext.h");
});

const egl_c = @cImport({
    @cInclude("EGL/egl.h");
});

pub const xr_c = @cImport({
    @cInclude("EGL/egl.h");
    @cDefine("XR_USE_GRAPHICS_API_OPENGL_ES", "1");
    @cDefine("XR_USE_PLATFORM_EGL", "1");
    @cInclude("openxr/openxr.h");
    @cInclude("openxr/openxr_platform.h");
});

fn pad(comptime size: usize, thing: []const u8) [size]u8 {
    var out: [size]u8 = undefined;
    std.mem.copyForwards(u8, out[0..], thing);
    out[thing.len] = 0;
    return out;
}

pub inline fn unwrap(result: anytype) !void {
    switch (result) {
        xr_c.XR_SUCCESS => return,
        xr_c.XR_ERROR_SESSION_NOT_RUNNING => return error.SessionNotRunning,
        xr_c.XR_ERROR_VALIDATION_FAILURE => return error.ValidationFailure,
        xr_c.XR_ERROR_TIME_INVALID => return error.TimeInvalid,
        xr_c.XR_ERROR_POSE_INVALID => return error.PoseInvalid,
        xr_c.XR_ERROR_INSTANCE_LOST => return error.InstanceLost,
        else => return error.GenericFailure,
    }
}

pub const Instance = struct {
    base: xr_c.XrInstance,
    get_requirements_fn: xr_c.PFN_xrGetOpenGLESGraphicsRequirementsKHR = null,

    pub fn create() !@This() {
        var out: @This() = undefined;
        const app_info: xr_c.XrApplicationInfo = .{
            .applicationName = pad(128, "vr compositor"),
            .applicationVersion = 1,
            .engineName = pad(128, "Custom"),
            .engineVersion = 1,
            .apiVersion = xr_c.XR_CURRENT_API_VERSION,
        };

        const create_info: xr_c.XrInstanceCreateInfo = .{
            .type = xr_c.XR_TYPE_INSTANCE_CREATE_INFO,
            .next = null,
            .createFlags = 0,
            .applicationInfo = app_info,
            .enabledApiLayerCount = 0,
            .enabledApiLayerNames = null,
            .enabledExtensionCount = 2,
            .enabledExtensionNames = &[_][*:0]const u8{
                "XR_MNDX_egl_enable",
                "XR_KHR_opengl_es_enable",
            },
        };

        var instance: xr_c.XrInstance = undefined;
        try unwrap(xr_c.xrCreateInstance(&create_info, &instance));
        out.base = instance;

        try unwrap(xr_c.xrGetInstanceProcAddr(
            instance,
            "xrGetOpenGLESGraphicsRequirementsKHR",
            @ptrCast(&out.get_requirements_fn),
        ));

        return out;
    }

    pub fn destroy(self: *@This()) void {
        _ = xr_c.xrDestroyInstance(self.base);
    }
};

pub const System = struct {
    id: xr_c.XrSystemId,

    pub fn create(instance: *Instance) !@This() {
        const system_info: xr_c.XrSystemGetInfo = .{
            .type = xr_c.XR_TYPE_SYSTEM_GET_INFO,
            .next = null,
            .formFactor = xr_c.XR_FORM_FACTOR_HEAD_MOUNTED_DISPLAY,
        };

        var id: xr_c.XrSystemId = undefined;
        try unwrap(xr_c.xrGetSystem(instance.base, &system_info, &id));

        return .{ .id = id };
    }

    pub fn destroy(system: @This()) void {
        _ = system;
    }
};

pub const Swapchain = struct {
    handle: xr_c.XrSwapchain,
    width: u32,
    height: u32,
    images: []xr_c.XrSwapchainImageOpenGLESKHR,

    pub fn deinit(self: *Swapchain, allocator: std.mem.Allocator) void {
        allocator.free(self.images);
        _ = xr_c.xrDestroySwapchain(self.handle);
    }

    pub fn create(
        session: xr_c.XrSession,
        width: u32,
        height: u32,
        allocator: std.mem.Allocator,
    ) !@This() {
        var format_count: u32 = 0;
        try unwrap(xr_c.xrEnumerateSwapchainFormats(session, 0, &format_count, null));

        const formats = try allocator.alloc(i64, format_count);
        defer allocator.free(formats);

        try unwrap(xr_c.xrEnumerateSwapchainFormats(session, format_count, &format_count, formats.ptr));

        var chosen_format: i64 = formats[0];
        for (formats) |fmt| {
            // GL_RGBA8 = 0x8058 = 32856
            // GL_SRGB8_ALPHA8 = 0x8C43 = 35907 (often preferred for VR)
            if (fmt == 0x8058) { // GL_RGBA8
                chosen_format = fmt;
                break;
            }
        }

        std.log.info("Using swapchain format: {}", .{chosen_format});

        const create_info: xr_c.XrSwapchainCreateInfo = .{
            .type = xr_c.XR_TYPE_SWAPCHAIN_CREATE_INFO,
            .next = null,
            .createFlags = 0,
            .usageFlags = xr_c.XR_SWAPCHAIN_USAGE_COLOR_ATTACHMENT_BIT,
            .format = chosen_format,
            .sampleCount = 1,
            .width = width,
            .height = height,
            .faceCount = 1,
            .arraySize = 1,
            .mipCount = 1,
        };

        var swapchain: xr_c.XrSwapchain = undefined;
        try unwrap(xr_c.xrCreateSwapchain(session, &create_info, &swapchain));

        var image_count: u32 = 0;
        try unwrap(xr_c.xrEnumerateSwapchainImages(swapchain, 0, &image_count, null));

        const images = try allocator.alloc(xr_c.XrSwapchainImageOpenGLESKHR, image_count);
        for (images) |*img| {
            img.* = .{
                .type = xr_c.XR_TYPE_SWAPCHAIN_IMAGE_OPENGL_ES_KHR,
                .next = null,
                .image = 0,
            };
        }

        try unwrap(xr_c.xrEnumerateSwapchainImages(
            swapchain,
            image_count,
            &image_count,
            @ptrCast(images.ptr),
        ));

        std.log.info("Created swapchain: {}x{} with {} images", .{ width, height, image_count });

        // In your Swapchain.create, log more details:
        std.log.info("Swapchain created: format=0x{X}, size={}x{}, images={}, arraySize={}", .{
            chosen_format,
            width,
            height,
            image_count,
            create_info.arraySize,
        });

        // Also log each image's texture ID
        for (images, 0..) |img, i| {
            std.log.info("  Image {}: GL texture ID = {}", .{ i, img.image });
        }

        return .{
            .handle = swapchain,
            .width = width,
            .height = height,
            .images = images,
        };
    }
};

pub const Session = struct {
    base: xr_c.XrSession,
    space: xr_c.XrSpace,
    swapchains: [2]Swapchain,

    pub fn create(
        instance: *Instance,
        system: *System,
        egl_display: egl_c.EGLDisplay,
        egl_config: egl_c.EGLConfig,
        egl_context: egl_c.EGLContext,
    ) !@This() {
        std.log.info("Creating XR session...", .{});

        var graphics_requirements: xr_c.XrGraphicsRequirementsOpenGLESKHR = .{
            .type = xr_c.XR_TYPE_GRAPHICS_REQUIREMENTS_OPENGL_ES_KHR,
            .next = null,
            .minApiVersionSupported = 0,
            .maxApiVersionSupported = 0,
        };

        try unwrap(instance.get_requirements_fn.?(
            instance.base,
            system.id,
            &graphics_requirements,
        ));

        std.log.info("Graphics requirements OK", .{});

        const binding: xr_c.XrGraphicsBindingEGLMNDX = .{
            .type = xr_c.XR_TYPE_GRAPHICS_BINDING_EGL_MNDX,
            .next = null,
            .getProcAddress = egl_c.eglGetProcAddress,
            .display = egl_display,
            .config = egl_config,
            .context = egl_context,
        };

        const info: xr_c.XrSessionCreateInfo = .{
            .type = xr_c.XR_TYPE_SESSION_CREATE_INFO,
            .systemId = system.id,
            .createFlags = 0,
            .next = @ptrCast(&binding),
        };

        var session: xr_c.XrSession = undefined;
        try unwrap(xr_c.xrCreateSession(instance.base, &info, &session));

        std.log.info("XR session created successfully", .{});

        // Create reference space
        const space_info: xr_c.XrReferenceSpaceCreateInfo = .{
            .type = xr_c.XR_TYPE_REFERENCE_SPACE_CREATE_INFO,
            .next = null,
            .referenceSpaceType = xr_c.XR_REFERENCE_SPACE_TYPE_LOCAL,
            .poseInReferenceSpace = .{
                .orientation = .{ .x = 0, .y = 0, .z = 0, .w = 1 },
                .position = .{ .x = 0, .y = 0, .z = 0 },
            },
        };

        var space: xr_c.XrSpace = undefined;
        try unwrap(xr_c.xrCreateReferenceSpace(session, &space_info, &space));

        // Query recommended swapchain size
        var view_count: u32 = 0;
        try unwrap(xr_c.xrEnumerateViewConfigurationViews(
            instance.base,
            system.id,
            xr_c.XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO,
            0,
            &view_count,
            null,
        ));

        const view_configs = try std.heap.page_allocator.alloc(xr_c.XrViewConfigurationView, view_count);
        defer std.heap.page_allocator.free(view_configs);

        for (view_configs) |*cfg| {
            cfg.* = .{
                .type = xr_c.XR_TYPE_VIEW_CONFIGURATION_VIEW,
                .next = null,
                .recommendedImageRectWidth = 0,
                .maxImageRectWidth = 0,
                .recommendedImageRectHeight = 0,
                .maxImageRectHeight = 0,
                .recommendedSwapchainSampleCount = 0,
                .maxSwapchainSampleCount = 0,
            };
        }

        try unwrap(xr_c.xrEnumerateViewConfigurationViews(
            instance.base,
            system.id,
            xr_c.XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO,
            view_count,
            &view_count,
            view_configs.ptr,
        ));

        // Create swapchains for each eye
        const swapchains = [2]Swapchain{
            try Swapchain.create(
                session,
                view_configs[0].recommendedImageRectWidth,
                view_configs[0].recommendedImageRectHeight,
                std.heap.page_allocator,
            ),
            try Swapchain.create(
                session,
                view_configs[1].recommendedImageRectWidth,
                view_configs[1].recommendedImageRectHeight,
                std.heap.page_allocator,
            ),
        };

        return .{
            .base = session,
            .space = space,
            .swapchains = swapchains,
        };
    }

    pub fn destroy(self: *@This()) void {
        for (&self.swapchains) |*sc| {
            sc.deinit(std.heap.page_allocator);
        }
        _ = xr_c.xrDestroySpace(self.space);
        _ = xr_c.xrDestroySession(self.base);
    }

    pub fn begin(self: Session) !void {
        try unwrap(xr_c.xrBeginSession(
            self.base,
            &.{
                .type = xr_c.XR_TYPE_SESSION_BEGIN_INFO,
                .next = null,
                .primaryViewConfigurationType = xr_c.XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO,
            },
        ));

        std.log.info("XR session begun", .{});
    }

    pub fn locateViews(
        self: *Session,
        display_time: xr_c.XrTime,
        views: []xr_c.XrView,
    ) !u32 {
        const view_locate_info: xr_c.XrViewLocateInfo = .{
            .type = xr_c.XR_TYPE_VIEW_LOCATE_INFO,
            .next = null,
            .viewConfigurationType = xr_c.XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO,
            .displayTime = display_time,
            .space = self.space,
        };

        var view_state: xr_c.XrViewState = .{
            .type = xr_c.XR_TYPE_VIEW_STATE,
            .next = null,
            .viewStateFlags = 0,
        };

        var view_count: u32 = @intCast(views.len);
        try unwrap(xr_c.xrLocateViews(
            self.base,
            &view_locate_info,
            &view_state,
            view_count,
            &view_count,
            views.ptr,
        ));

        return view_count;
    }
};

pub const waitFrame = xr_c.xrWaitFrame;
pub const beginFrame = xr_c.xrBeginFrame;
pub const endFrame = xr_c.xrEndFrame;
