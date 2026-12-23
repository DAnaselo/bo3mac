// DXBC fixtures for tests/shader_prewarm.mm, built with the encoder helpers of the translator's
// own test (its main() is renamed so this file can reuse them).
#pragma clang diagnostic ignored "-Wreturn-type"
#define main dxbc_fixture_main
#include "../metal/dxbc/test_dxbc.mm"
#undef main

#include "shader_prewarm_fixtures.h"

// The translator fixture's pixel shader (two samples, discard, loop) with a caller-chosen
// constant, so every shader produces distinct MSL and Metal's compiler cache cannot serve it.
std::vector<uint8_t> prewarm_fixture_sampling_ps(float salt) {
    Code c(0);
    c.op(Op::DCL_TEMPS, {{3}});
    c.op(Op::DCL_INPUT_PS, {dst(Reg::Input, 0, 3)}, 2u << 11);
    c.op(Op::DCL_INPUT_PS, {dst(Reg::Input, 1, 1)}, 1u << 11);
    c.op(Op::DCL_INPUT_PS_SIV, {dst(Reg::Input, 2), {1}}, 4u << 11);
    c.op(Op::DCL_OUTPUT, {dst(Reg::Output, 0)});
    texture_decl(c, 0, Dim::Tex2D);
    texture_decl(c, 3, Dim::Tex2D);
    c.op(Op::DCL_SAMPLER, {decl(Reg::Sampler, 0)});
    c.op(Op::DCL_SAMPLER, {decl(Reg::Sampler, 1)}, 1u << 11);
    c.op(Op::SAMPLE, {{1 | (1 << 9) | (15 << 13)}, dst(Reg::Temp, 0), src(Reg::Input, 0),
                      src(Reg::Srv, 0), decl(Reg::Sampler, 0)}, 1u << 31);
    c.op(Op::SAMPLE_C_LZ, {dst(Reg::Temp, 1), src(Reg::Input, 0), src(Reg::Srv, 3),
                          decl(Reg::Sampler, 1), immf(salt)});
    c.op(Op::MOV, {dst(Reg::Temp, 2), src(Reg::Input, 1, 0)});
    c.op(Op::IF, {src(Reg::Temp, 2, 0)}, 1u << 18);
    c.op(Op::DISCARD, {src(Reg::Temp, 1, 0)});
    c.op(Op::ENDIF);
    c.op(Op::LOOP);
    c.op(Op::MUL, {dst(Reg::Output, 0), src(Reg::Temp, 0), src(Reg::Temp, 1)}, 0x2000);
    c.op(Op::BREAK);
    c.op(Op::ENDLOOP);
    c.op(Op::MOV, {dst(Reg::Output, 0, 8), src(Reg::Input, 2)});
    c.op(Op::RET);
    return container({
        {"ISGN", signature(6, {{"TEXCOORD", 0, 0, 3, 0, 3}, {"COLOR", 0, 1, 1, 0, 1},
                               {"SV_Position", 0, 2, 15, 1, 3}})},
        {"OSGN", signature(6, {{"SV_Target", 0, 0, 15, 0, 3}})},
        {"SHEX", c.finish()},
    });
}

// Writes one constant color; used for GPU readback of a background-prepared function.
std::vector<uint8_t> prewarm_fixture_constant_ps(float r, float g, float b) {
    Code c(0);
    c.op(Op::DCL_OUTPUT, {dst(Reg::Output, 0)});
    c.op(Op::MOV, {dst(Reg::Output, 0), imm4(std::bit_cast<uint32_t>(r), std::bit_cast<uint32_t>(g),
                                             std::bit_cast<uint32_t>(b), std::bit_cast<uint32_t>(1.0f))});
    c.op(Op::RET);
    return container({
        {"ISGN", signature(6, {})},
        {"OSGN", signature(6, {{"SV_Target", 0, 0, 15, 0, 3}})},
        {"SHEX", c.finish()},
    });
}

std::vector<uint8_t> prewarm_fixture_vs() { return vertex_shader(); }
std::vector<uint8_t> prewarm_fixture_cs() { return compute_shader(); }
