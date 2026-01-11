// arrays.zig

const std = @import("std");

pub const Mat4 = struct {
    data: [4 * 4]f32,

    pub fn scale(v: Vec4) Mat4 {
        return .fromArray([_]f32{
            // Transposed rotation
            v.x, 0,   0,   0,
            0,   v.y, 0,   0,
            0,   0,   v.z, 0,
            0,   0,   0,   v.w,
        });
    }

    pub fn fromArray(a: [4 * 4]f32) @This() {
        return .{ .data = a };
    }

    pub fn matMul(ma: @This(), mb: @This()) @This() {
        const a = ma.data;
        const b = mb.data;
        var result: [4 * 4]f32 = undefined;
        var i: usize = 0;
        while (i < 4) : (i += 1) {
            var j: usize = 0;
            while (j < 4) : (j += 1) {
                result[i * 4 + j] =
                    a[i * 4 + 0] * b[0 * 4 + j] +
                    a[i * 4 + 1] * b[1 * 4 + j] +
                    a[i * 4 + 2] * b[2 * 4 + j] +
                    a[i * 4 + 3] * b[3 * 4 + j];
            }
        }
        return .{ .data = result };
    }

    pub fn vecMul(mmat: Mat4, vvec: Vec4) Vec4 {
        const mat = mmat.data;
        const vec: [4]f32 = vvec.toArray();
        return .{
            .x = mat[0] * vec[0] +
                mat[1] * vec[1] +
                mat[2] * vec[2] +
                mat[3] * vec[3],
            .y = mat[4] * vec[0] +
                mat[5] * vec[1] +
                mat[6] * vec[2] +
                mat[7] * vec[3],
            .z = mat[8] * vec[0] +
                mat[9] * vec[1] +
                mat[10] * vec[2] +
                mat[11] * vec[3],
            .w = mat[12] * vec[0] +
                mat[13] * vec[1] +
                mat[14] * vec[2] +
                mat[15] * vec[3],
        };
    }

    pub fn transpose(self: @This()) @This() {
        var o: @This() = undefined;
        for (0..16) |idx1| {
            const i = idx1 % 4;
            const j = idx1 / 4;

            const idx2 = j + i * 4;

            o.data[idx2] = self.data[idx1];
        }
        return o;
    }

    pub fn homogeneousInverse(self: @This()) @This() {
        const m = self.data;

        // Extract the 3x3 rotation part (indices 0,1,2, 4,5,6, 8,9,10)
        const r00 = m[0];
        const r01 = m[1];
        const r02 = m[2];
        const r10 = m[4];
        const r11 = m[5];
        const r12 = m[6];
        const r20 = m[8];
        const r21 = m[9];
        const r22 = m[10];

        // Extract translation vector (indices 3, 7, 11)
        const tx = m[3];
        const ty = m[7];
        const tz = m[11];

        // Compute -R^T * T
        const new_tx = -(r00 * tx + r10 * ty + r20 * tz);
        const new_ty = -(r01 * tx + r11 * ty + r21 * tz);
        const new_tz = -(r02 * tx + r12 * ty + r22 * tz);

        return .{
            .data = [16]f32{
                // Transposed rotation
                r00, r10, r20, new_tx,
                r01, r11, r21, new_ty,
                r02, r12, r22, new_tz,
                0,   0,   0,   1,
            },
        };
    }

    pub fn rotYawPitch(yaw: f32, pitch: f32) @This() {
        const cos_yaw = @cos(yaw);
        const sin_yaw = @sin(yaw);
        const cos_pitch = @cos(pitch);
        const sin_pitch = @sin(pitch);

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

        return yaw_rot.matMul(pitch_rot);
    }

    pub fn translate(v: Vec4) @This() {
        return fromArray([_]f32{
            1, 0, 0, v.x,
            0, 1, 0, v.y,
            0, 0, 1, v.z,
            0, 0, 0, 1,
        });
    }
};

pub const Vec4 = struct {
    x: f32 = 0.0,
    y: f32 = 0.0,
    z: f32 = 0.0,
    w: f32 = 0.0,

    pub fn xyz1(x: f32, y: f32, z: f32) Vec4 {
        return .{ .x = x, .y = y, .z = z, .w = 1.0 };
    }

    pub fn fromArray(a: [4]f32) Vec4 {
        return .{
            .x = a[0],
            .y = a[1],
            .z = a[2],
            .w = a[3],
        };
    }

    pub fn toArray(vec: Vec4) [4]f32 {
        return [_]f32{
            vec.x,
            vec.y,
            vec.z,
            vec.w,
        };
    }

    pub fn scalarProd(a: Vec4, b: Vec4) f32 {
        return a.x * b.x +
            a.y * b.y +
            a.z * b.z +
            a.w * b.w;
    }

    pub fn scale(a: Vec4, k: f32) Vec4 {
        return .{
            .x = k * a.x,
            .y = k * a.y,
            .z = k * a.z,
            .w = k * a.w,
        };
    }

    pub fn sub(a: Vec4, b: Vec4) Vec4 {
        return .{
            .x = a.x - b.x,
            .y = a.y - b.y,
            .z = a.z - b.z,
            .w = a.w - b.w,
        };
    }

    pub fn plus(a: Vec4, b: Vec4) Vec4 {
        return .{
            .x = a.x + b.x,
            .y = a.y + b.y,
            .z = a.z + b.z,
            .w = a.w + b.w,
        };
    }

    pub fn normalize(vec: Vec4) Vec4 {
        const len = vec.norm();
        return .{
            .x = vec.x / len,
            .y = vec.y / len,
            .z = vec.z / len,
            .w = vec.w / len,
        };
    }

    pub fn yawPitch(vec: Vec4) struct { yaw: f32, pitch: f32 } {
        const yaw = std.math.atan2(vec.x, vec.z);
        const pitch = std.math.atan2(vec.y, std.math.sqrt(vec.x * vec.x + vec.z * vec.z));
        return .{
            .yaw = yaw,
            .pitch = pitch,
        };
    }

    pub fn negative(vec: Vec4) Vec4 {
        return .{
            .x = -vec.x,
            .y = -vec.y,
            .z = -vec.z,
            .w = -vec.w,
        };
    }

    pub fn norm(vec: Vec4) f32 {
        const len2 = vec.x * vec.x + vec.y * vec.y + vec.z * vec.z + vec.w * vec.w;
        return @sqrt(len2);
    }
};
