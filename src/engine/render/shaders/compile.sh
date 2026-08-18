#!/bin/sh
# Regenerates the compiled shader blobs beside this script.
#
# SDL_GPU takes bytecode, not source: SPIR-V for Vulkan, MSL for Metal, DXIL for
# D3D12. The blobs are committed so a clone builds with no shader toolchain at
# all — the cost is running this by hand after editing a .vert or .frag.
#
# Requires: glslc (shaderc), spirv-cross, dxc.
set -eu
cd "$(dirname "$0")"
mkdir -p compiled

for stage in vert:vertex frag:fragment; do
    ext=${stage%%:*}
    kind=${stage##*:}
    glslc -fshader-stage="$kind" "quad.$ext" -o "compiled/quad.$ext.spv"
    spirv-cross --msl --msl-version 20000 "compiled/quad.$ext.spv" \
        --output "compiled/quad.$ext.msl"
    spirv-cross --hlsl --shader-model 60 "compiled/quad.$ext.spv" \
        --output "quad.$ext.hlsl"
done

# dxc signs the container; unsigned DXIL fails D3D12 validation.
dxc -T vs_6_0 -E main quad.vert.hlsl -Fo compiled/quad.vert.dxil
dxc -T ps_6_0 -E main quad.frag.hlsl -Fo compiled/quad.frag.dxil
rm -f quad.vert.hlsl quad.frag.hlsl

echo "shaders rebuilt:"
ls -l compiled/
