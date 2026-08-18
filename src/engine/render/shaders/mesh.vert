#version 450

// Model space, from the primitive's vertex buffer.
layout(location = 0) in vec3 in_position;
layout(location = 1) in vec3 in_normal;

layout(location = 0) out vec3 out_normal;
layout(location = 1) out vec4 out_color;

// One block per draw. Projection happens here rather than on the CPU because a
// mesh is thousands of vertices and the transform is the whole cost.
layout(set = 1, binding = 0) uniform Draw {
    mat4 view_projection;
    mat4 model;
    // A mat3 in a uniform block is padded to three vec4s, so it is declared as
    // one to keep the Zig side's layout obvious rather than implied.
    vec4 normal_0;
    vec4 normal_1;
    vec4 normal_2;
    vec4 color;
} draw;

void main() {
    vec4 world = draw.model * vec4(in_position, 1.0);
    gl_Position = draw.view_projection * world;

    mat3 normal_basis = mat3(draw.normal_0.xyz, draw.normal_1.xyz, draw.normal_2.xyz);
    out_normal = normalize(normal_basis * in_normal);
    out_color = draw.color;
}
