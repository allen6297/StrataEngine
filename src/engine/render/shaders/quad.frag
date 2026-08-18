// One pipeline draws everything: untextured quads sample a 1x1 white texture,
// so a solid colour is just the tint with nothing to modulate it. Two
// pipelines would mean two of every state change for no gain.
#version 450

layout(location = 0) in vec4 frag_color;
layout(location = 1) in vec2 frag_uv;

layout(location = 0) out vec4 out_color;

layout(set = 2, binding = 0) uniform sampler2D tex;

void main() {
    out_color = texture(tex, frag_uv) * frag_color;
}
