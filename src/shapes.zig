// shapes.zig

const std = @import("std");
const arrays = @import("./arrays.zig");
const Vec4 = arrays.Vec4;
const Mat4 = arrays.Mat4;

pub const Plane = struct {
    origin: Vec4,
    normal: Vec4,
};

pub const Ray = struct {
    origin: Vec4,
    direction: Vec4,

    pub fn intersectRayRect(ray: Ray, rect: Rect) ?HitResult {
        const world_to_model = rect.world2Model();
        const plane = rect.plane;
        if (intersectRayPlane(ray, plane)) |t| {
            if (t > 0) {
                const point = ray.origin.plus(ray.direction.scale(t));

                const model_point = world_to_model.vecMul(point);

                if (@abs(model_point.x) < 0.50 and @abs(model_point.y) < 0.50) {
                    return .{
                        .t = t,
                        .model_x = model_point.x,
                        .model_y = model_point.y,
                    };
                }
            }
        }
        return null;
    }

    pub fn intersectRayPlane(r: Ray, p: Plane) ?f32 {
        // Equations

        // Plane: (v - p.origin) * p.normal = 0
        // ray: v = r.origin + r.direction * t = 0

        // (r.origin + r.direction * t - p.origin) * p.normal = 0
        //
        // t * (r.direction * p.normal) = (p.origin - r.origin) * p.normal
        //
        // t = (p.origin - r.origin) * p.normal / r.direction * p.normal

        const num = (p.origin.sub(r.origin)).scalarProd(p.normal);
        const denum = r.direction.scalarProd(p.normal);

        if (@abs(denum) < 1e-6) {
            return null;
        }

        return num / denum;
    }
};

pub const HitResult = struct {
    t: f32,
    model_x: f32,
    model_y: f32,
};

pub const Rect = struct {
    plane: Plane,
    width: f32,
    height: f32,

    pub fn model2World(rect: Rect) Mat4 {
        const height = rect.height;
        const width = rect.width;

        const n = rect.plane.normal;

        const yp = n.yawPitch();
        const yaw = yp.yaw;
        const pitch = yp.pitch;
        const scale = Mat4.scale(.{
            .x = width,
            .y = height,
            .z = 1,
            .w = 1,
        });

        const move = fpsMatrix(
            yaw + std.math.pi,
            pitch,
            rect.plane.origin,
        ).homogeneousInverse();
        return move.matMul(scale);
    }

    pub fn world2Model(rect: Rect) Mat4 {
        // The purpose of this matrix is to map the [-1, 1] × [-1, 1] to the
        // corners in world coordinates. In other words, we want to map the
        // (origin + normal * t) vector which is (0 + -1z * t) in model space to
        // the right spot.

        const world_width = rect.width;
        const world_height = rect.height;

        const n = rect.plane.normal;

        const yaw_pitch = n.yawPitch();
        const yaw = yaw_pitch.yaw;
        const pitch = yaw_pitch.pitch;
        const scale = Mat4.scale(.{
            .x = 1 / world_width,
            .y = 1 / world_height,
            .z = 1,
            .w = 1,
        });
        const move = fpsMatrix(yaw + std.math.pi, pitch, rect.plane.origin);
        return scale.matMul(move);
    }
};

pub fn pointRectDistance(p: Vec4, r: Rect) f32 {
    const yp = r.plane.normal.yawPitch();
    const unrotate: Mat4 = .rotYawPitch(yp.yaw, yp.pitch);

    const unshift: Mat4 = .translate(r.plane.origin.negative());

    const new_p = unrotate.vecMul(unshift.vecMul(p));

    const half_width = r.width / 2.0;
    const half_height = r.width / 2.0;

    const closest_point: Vec4 = .{
        .x = std.math.clamp(new_p.x, -half_width, half_width),
        .y = std.math.clamp(new_p.y, -half_height, half_height),
        .z = 0.0,
        .w = 1.0,
    };

    return closest_point.sub(new_p).norm();
}

fn fpsMatrix(yaw: f32, pitch: f32, pos: Vec4) Mat4 {

    // Multiply: pitch * yaw
    const rot = Mat4.rotYawPitch(yaw, pitch);

    // Transpose rotation (invert it)
    const rot_inv = rot.transpose();

    // Translation (negate position)
    const trans = Mat4.fromArray([_]f32{
        1.0, 0.0, 0.0, -pos.x,
        0.0, 1.0, 0.0, -pos.y,
        0.0, 0.0, 1.0, -pos.z,
        0.0, 0.0, 0.0, 1.0,
    });

    // View = rotation_inv * translation
    return rot_inv.matMul(trans);
}
