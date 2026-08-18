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

for name in quad mesh; do
    for stage in vert:vertex frag:fragment; do
        ext=${stage%%:*}
        kind=${stage##*:}
        glslc -fshader-stage="$kind" "$name.$ext" -o "compiled/$name.$ext.spv"
        spirv-cross --msl --msl-version 20000 "compiled/$name.$ext.spv" \
            --output "compiled/$name.$ext.msl"
        spirv-cross --hlsl --shader-model 60 "compiled/$name.$ext.spv" \
            --output "$name.$ext.hlsl"
    done

    # dxc signs the container; unsigned DXIL fails D3D12 validation.
    dxc -T vs_6_0 -E main "$name.vert.hlsl" -Fo "compiled/$name.vert.dxil"
    dxc -T ps_6_0 -E main "$name.frag.hlsl" -Fo "compiled/$name.frag.dxil"
    rm -f "$name.vert.hlsl" "$name.frag.hlsl"
done

echo "shaders rebuilt:"
ls -l compiled/
