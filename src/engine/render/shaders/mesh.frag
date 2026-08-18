#version 450

layout(location = 0) in vec3 in_normal;
layout(location = 1) in vec4 in_color;

layout(location = 0) out vec4 out_color;

// A single fixed directional light plus ambient. Not a lighting system: enough
// to make a surface's orientation readable, which is the difference between a
// cube and a hexagon. Real lights are their own feature.
const vec3 light_direction = normalize(vec3(-0.4, -1.0, -0.55));
const float ambient = 0.28;

void main() {
    vec3 n = normalize(in_normal);
    float diffuse = max(dot(n, -light_direction), 0.0);

    // A weak fill from below, so a face turned away from the light is shaded
    // rather than flat black.
    float fill = max(dot(n, vec3(0.0, 1.0, 0.0)), 0.0) * 0.12;

    float light = ambient + diffuse * 0.85 + fill;
    out_color = vec4(in_color.rgb * light, in_color.a);
}
