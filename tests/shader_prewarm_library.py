#!/usr/bin/env python3
"""Print Metal source for a stand-in Generic.metallib: shader_prewarm_library.py COUNT SALT

COUNT vertex/pixel shader pairs and a compute shader of the family "lib", named and bound like the
game's own. A pixel shader costs about as much to compile as one of its materials. The salt keeps
Metal's compiler cache from serving functions built by an earlier run.
"""
import sys

count, salt = int(sys.argv[1]), float(sys.argv[2])
print("""#include <metal_stdlib>
using namespace metal;
struct In { float3 pos [[attribute(0)]]; float2 uv [[attribute(1)]]; };
struct Mid { float4 pos [[position]]; float4 uv [[user(TEXCOORD0)]]; };""")
for i in range(count):
    name = f"lib_hlsl_{i:08x}_{i:08X}__GEN"
    steps = "\n".join(
        f"    p = fract(p.yzx * float3({1.1 + salt + i * 1e-4 + k * 0.013:.6f}, 1.7, 2.3)) + dot(p, p.zxy + {k + 0.19:.2f});\n"
        f"    a += sin(p.x * {k + 1}.0) * exp2(-abs(p.y)) + pow(abs(p.z) + 0.01, {0.4 + k * 0.07:.3f});"
        for k in range(24))
    print(f"""vertex Mid vs_main_{name}(In in [[stage_in]], constant float4x4 &cb0 [[buffer(0)]]) {{
    Mid o;
    o.pos = cb0 * float4(in.pos * {1 + salt + i * 1e-4:.6f}, 1);
    o.uv = in.uv.xyxy;
    return o;
}}
fragment float4 fs_main_{name}(Mid in [[stage_in]], constant float4 &cb{i % 3} [[buffer({i % 3})]],
                               texture2d<float> t2 [[texture(2)]], sampler s1 [[sampler(1)]]) {{
    float3 p = in.pos.xyz + t2.sample(s1, in.uv.xy).xyz + cb{i % 3}.xyz;
    float a = 0;
{steps}
    return float4(p, a);
}}""")
print(f"""kernel void cs_main_lib_hlsl_{0:08x}_{0:08X}__GEN(constant float4 &cb0 [[buffer(0)]], device float4 *u0 [[buffer(1)]],
                                                 uint id [[thread_position_in_grid]]) {{
    u0[id] = cb0 * {1 + salt:.6f};
}}""")
