// Submit offscreen D3D11 calls through the same context entry points as the game.
// Each triangle covers one sample, so readback detects stale bindings or missed draws.
#include "d3d11_context.mm"
#include <chrono>

static void call(GuestRet (*fn)(SHIM_PARAMS), Bo3MetalContext &c,
                 uint64_t a = 0, uint64_t b = 0, uint64_t d = 0, uint64_t e = 0, uint64_t f = 0) {
    fn(nullptr, 0, (uintptr_t)&c, a, b, d, e, f, {}, {}, {}, {}, {}, {}, {}, {});
}

static double median(std::vector<double> &v) {
    std::sort(v.begin(), v.end());
    return v[v.size()/2];
}

// Exercise real setters, including the two halves of each stage's input table.
static bool check_hazards() {
    Bo3MetalContext c{};
    Bo3MetalTexture t{};
    t.res.dimension = BO3_D3D11_RESOURCE_DIMENSION_TEXTURE2D;
    Bo3MetalSRV a{}, b{};
    Bo3MetalRTV r{};
    Bo3MetalDSV read{}, write{};
    Bo3MetalUAV u{};
    a.resource = b.resource = r.resource = read.resource = write.resource = u.resource = &t.res;
    b.mip0 = 1;
    read.desc.Flags = BO3_D3D11_DSV_READ_ONLY_DEPTH;
    for (auto obj : {&a.com, &b.com, &r.com, &read.com, &write.com, &u.com}) obj->add_ref();
    Bo3MetalSRV *inputs[] = {&b, &a};
    auto output = &r;
    auto compute = &u;
    for (int repeat = 0; repeat < 2; ++repeat) {
        call(ctx_vs_set_srv, c, 63, 2, (uintptr_t)inputs);
        call(ctx_ps_set_srv, c, 126, 2, (uintptr_t)inputs);
        call(ctx_cs_set_srv, c, 0, 2, (uintptr_t)inputs);
    }
    call(ctx_om_set_rts, c, 1, (uintptr_t)&output);
    call(ctx_om_set_rts, c, 1, (uintptr_t)&output);
    if (c.vs_srv[64] || c.ps_srv[127] || c.cs_srv[1] || c.vs_srv[63] != &b ||
        c.ps_srv[126] != &b || c.cs_srv[0] != &b || r.com.refcount != 2) return false;
    // The incoming conflict must also clear a previously valid input.
    call(ctx_ps_set_srv, c, 126, 1, (uintptr_t)&inputs[1]);
    if (c.ps_srv[126] || c.rtvs[0] != &r) return false;
    call(ctx_om_set_rts, c, 0, 0, (uintptr_t)&read);
    call(ctx_ps_set_srv, c, 127, 1, (uintptr_t)&inputs[1]);
    call(ctx_om_set_rts, c, 0, 0, (uintptr_t)&read);
    if (c.ps_srv[127] != &a) return false;
    call(ctx_om_set_rts, c, 0, 0, (uintptr_t)&write);
    if (c.ps_srv[127]) return false;
    call(ctx_om_set_rts, c);
    call(ctx_ps_set_srv, c, 127, 1, (uintptr_t)&inputs[1]);
    call(ctx_cs_set_uav, c, 63, 1, (uintptr_t)&compute);
    if (c.ps_srv[127] || c.cs_uav[63] != &u || !c.srv_conflicts_with_outputs(&a) ||
        c.srv_conflicts_with_outputs(&b)) return false;
    call(ctx_om_set_rts, c, 1, (uintptr_t)&output);
    if (c.cs_uav[63]) return false;
    call(ctx_om_set_rts, c);
    if (c.srv_conflicts_with_outputs(&a)) return false;
    call(ctx_cs_set_uav, c, 63, 1, (uintptr_t)&compute);
    call(ctx_cs_set_uav, c, 63, 1);
    if (c.srv_conflicts_with_outputs(&a)) return false;
    call(ctx_cs_set_uav, c, 0, 1, (uintptr_t)&compute);
    call(ctx_clear_state, c);
    if (c.srv_conflicts_with_outputs(&a)) return false;

    // Removing many bits during a scan must keep all non-overlapping mips.
    Bo3MetalSRV *dense[128];
    for (int i = 0; i < 128; ++i) dense[i] = inputs[i % 2];
    call(ctx_vs_set_srv, c, 0, 128, (uintptr_t)dense);
    call(ctx_ps_set_srv, c, 0, 128, (uintptr_t)dense);
    call(ctx_cs_set_srv, c, 0, 128, (uintptr_t)dense);
    call(ctx_om_set_rts, c, 1, (uintptr_t)&output);
    for (int i = 0; i < 128; ++i) {
        auto expected = i % 2 ? nullptr : &b;
        if (c.vs_srv[i] != expected || c.ps_srv[i] != expected || c.cs_srv[i] != expected)
            return false;
    }
    call(ctx_clear_state, c);
    // Binding again after ClearState must find no stale occupied slots.
    call(ctx_om_set_rts, c, 1, (uintptr_t)&output);
    call(ctx_om_set_rts, c);
    // An otherwise identical OMSetRenderTargets still drops OM UAVs.
    u.com.add_ref();
    c.om_uavs[0] = &u;
    c.om_dirty = false;
    call(ctx_om_set_rts, c);
    return !c.om_uavs[0] && c.om_dirty && u.com.refcount == 1 && r.com.refcount == 1 &&
           a.com.refcount == 1 && b.com.refcount == 1 && read.com.refcount == 1 && write.com.refcount == 1;
}

// Isolate the CPU cost of switching outputs with eight unrelated pixel inputs.
static bool measure_target_switches() {
    Bo3MetalContext c{};
    Bo3MetalTexture textures[10]{};
    Bo3MetalSRV views[8]{};
    Bo3MetalSRV *inputs[8];
    Bo3MetalRTV targets[2]{};
    for (auto &t : textures) t.res.dimension = BO3_D3D11_RESOURCE_DIMENSION_TEXTURE2D;
    for (int i = 0; i < 8; ++i) {
        views[i].com.add_ref();
        views[i].resource = &textures[i].res;
        inputs[i] = &views[i];
    }
    for (int i = 0; i < 2; ++i) {
        targets[i].com.add_ref();
        targets[i].resource = &textures[8 + i].res;
    }
    call(ctx_ps_set_srv, c, 0, 8, (uintptr_t)inputs);
    using Clock = std::chrono::steady_clock;
    std::vector<double> cpu;
    for (int trial = 0; trial < 23; ++trial) {
        auto start = Clock::now();
        for (int i = 0; i < 4096; ++i) {
            auto output = &targets[i % 2];
            call(ctx_om_set_rts, c, 1, (uintptr_t)&output);
        }
        auto elapsed = Clock::now() - start;
        if (trial >= 2) cpu.push_back(std::chrono::duration<double, std::milli>(elapsed).count());
        if (c.rtvs[0] != &targets[1] || targets[0].com.refcount != 1 || targets[1].com.refcount != 2)
            return false;
        for (int i = 0; i < 8; ++i) if (c.ps_srv[i] != inputs[i]) return false;
    }
    call(ctx_clear_state, c);
    printf("target-switch-only cpu=%.4f\n", median(cpu));
    return true;
}

// Reuse one index buffer with a 16-bit and a 32-bit triangle. Each row
// changes index format, byte offset, viewport origin and scissor together.
struct IndexedState {
    Bo3MetalBuffer indices{};
    Bo3MetalRasterizerState raster{};
    Bo3MetalDepthStencilState depth{};
    Bo3MetalSamplerState samplers[2]{};

    explicit IndexedState(Bo3MetalDevice &device) {
        const uint32_t data[] = {0x00010000, 2, 0, 1, 2};
        indices.res.com.add_ref();
        indices.mtl_buf = [device.mtl_dev newBufferWithBytes:data length:sizeof(data)
                                                     options:MTLResourceStorageModeShared];
        indices.mtl_len = sizeof(data);
        raster.com.add_ref();
        raster.desc.ScissorEnable = true;
        raster.desc.DepthClipEnable = true;
        depth.com.add_ref();
        depth.mtl_dss_nodepth = device.default_dss_nodepth;
        auto desc = [MTLSamplerDescriptor new];
        for (int i = 0; i < 2; ++i) {
            desc.sAddressMode = i ? MTLSamplerAddressModeClampToEdge : MTLSamplerAddressModeRepeat;
            samplers[i].com.add_ref();
            samplers[i].mtl_smp = [device.mtl_dev newSamplerStateWithDescriptor:desc];
        }
    }

    void draw(Bo3MetalContext &c, int i, bool repeat) {
        const int row = i / 64, shift = row % 2;
        if (repeat || i % 64 == 0) {
            Bo3D3D11_VIEWPORT vp{0, (float)shift, 64, 64, 0, 1};
            Bo3RECT clip{0, row, 64, row + 1};
            call(ctx_rs_set_viewports, c, 1, (uintptr_t)&vp);
            call(ctx_rs_set_scissors, c, 1, (uintptr_t)&clip);
            call(ctx_ia_set_ib, c, (uintptr_t)&indices, shift ? 42 : 57, shift ? 8 : 0);
            call(ctx_om_set_ds, c, (uintptr_t)&depth, row);
        }
        if (repeat || i % 8 == 0) {
            auto sampler = &samplers[(i / 8) % 2];
            call(ctx_ps_set_samplers, c, 0, 1, (uintptr_t)&sampler);
        }
        call(ctx_draw_indexed, c, 3, 0, (i - shift * 64) * 3);
    }

    bool check_clipping(Bo3MetalContext &c, Bo3MetalTexture &target) {
        Bo3TexPendingClear clear{};
        clear.is_color = true;
        clear.aspects = BO3_ASPECT_COLOR_DEPTH;
        clear.fmt = target.mtl_tex.pixelFormat;
        c.record_clear(&target, clear);
        draw(c, 0, true);
        Bo3RECT outside{65, 0, 66, 1};
        call(ctx_rs_set_scissors, c, 1, (uintptr_t)&outside);
        draw(c, 1, false); // clipped out
        c.end_active_encoder();
        draw(c, 2, false); // still clipped on the new encoder
        call(ctx_rs_set_state, c);
        draw(c, 3, false); // disabling scissoring restores drawing
        call(ctx_rs_set_state, c, (uintptr_t)&raster);
        draw(c, 4, false); // clipped again
        draw(c, 5, true);  // a visible rectangle restores drawing
        c.end_active_encoder();
        auto cb = c.cmd_buf;
        c.cmd_buf = nil;
        [cb commit];
        [cb waitUntilCompleted];
        if (cb.status != MTLCommandBufferStatusCompleted) return false;
        uint32_t data[6]{};
        [target.mtl_tex getBytes:data bytesPerRow:sizeof(data) fromRegion:MTLRegionMake2D(0,0,6,1) mipmapLevel:0];
        return data[0] == 0xff0000ff && !data[1] && !data[2] && data[3] == data[0] && !data[4] && data[5] == data[0];
    }

    bool release(Bo3MetalContext &c) {
        call(ctx_rs_set_state, c);
        call(ctx_ia_set_ib, c);
        call(ctx_om_set_ds, c);
        call(ctx_ps_set_samplers, c, 0, 1);
        return indices.res.com.refcount == 1 && raster.com.refcount == 1 && depth.com.refcount == 1 &&
               samplers[0].com.refcount == 1 && samplers[1].com.refcount == 1;
    }
};

// A buffer that is not discarded again leaves the upload ring for its own Metal buffer. Copies the GPU has
// not run yet must still read the contents from before the discard, and later ones those from after it.
static bool check_ring_expiry(Bo3MetalDevice &device) {
    Bo3MetalContext c{};
    c.device = &device;
    c.com.add_ref();
    c.upload_ring.init(device.mtl_dev);
    Bo3MetalBuffer b{};
    b.res.dimension = BO3_D3D11_RESOURCE_DIMENSION_BUFFER;
    b.res.com.add_ref();
    b.is_dynamic = true;
    constexpr uint32_t bytes = 4096;
    b.desc.ByteWidth = bytes;
    auto shared = [&](size_t size) {
        return [device.mtl_dev newBufferWithLength:size options:MTLResourceStorageModeShared];
    };
    b.mtl_buf = shared(bytes);
    b.mtl_len = bytes;
    memset(b.mtl_buf.contents, 1, bytes);
    id<MTLBuffer> seen = shared(3 * bytes);
    auto copy = [&](int part) {
        c.touch_buf(&b);
        c.encode_buffer_copy(b.cur_buf(), b.cur_base(), seen, part * bytes, bytes);
    };
    id<MTLSharedEvent> gate = [device.mtl_dev newSharedEvent];
    bool ok = true;
    for (int round = 1; round <= 4; ++round) {
        const bool gpu_behind = round % 2;
        if (gpu_behind) {
            c.ensure_cmd_buf();
            [c.cmd_buf encodeWaitForEvent:gate value:round];
        }
        copy(0);
        Bo3D3D11_MAPPED_SUBRESOURCE map{};
        call(ctx_map, c, (uintptr_t)&b, 0, BO3_D3D11_MAP_WRITE_DISCARD, 0, (uintptr_t)&map);
        memset(map.pData, round + 1, bytes);
        call(ctx_unmap, c, (uintptr_t)&b);
        copy(1);
        auto cb = c.commit_pending_locked(SPLIT_OTH, true);
        if (!gpu_behind) [cb waitUntilCompleted];
        const uint64_t completed = gpu_behind ? c.completed_fence.load() : c.submitted_fence.load();
        for (int i = 0; i < Bo3UploadRing::FRAMES; ++i) c.upload_ring.advance_frame(device.mtl_dev, completed, ^{});
        ok &= !b.dyn_buf;
        gate.signaledValue = round;
        copy(2);
        cb = c.commit_pending_locked(SPLIT_OTH, true);
        [cb waitUntilCompleted];
        ok &= cb.status == MTLCommandBufferStatusCompleted;
        const uint8_t *data = (const uint8_t *)seen.contents;
        for (uint32_t i = 0; i < 3 * bytes; ++i) ok &= data[i] == round + (i >= bytes);
    }
    while (c.com.refcount != 1) usleep(100); // the last completion handler still uses the context
    c.upload_ring.release_all();
    return ok && b.res.com.refcount == 1;
}

int main() {
    @autoreleasepool {
        if (!check_hazards()) { fprintf(stderr, "Binding hazard check failed\n"); return 6; }
        Bo3MetalDevice device{};
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) return 1;
        device.mtl_dev = dev;
        device.mtl_queue = [dev newCommandQueue];
        device.default_dss_nodepth = [dev newDepthStencilStateWithDescriptor:[MTLDepthStencilDescriptor new]];
        if (!check_ring_expiry(device)) { fprintf(stderr, "Upload ring expiry check failed\n"); return 13; }
        NSError *err = nil;
        auto lib = [dev newLibraryWithSource:@R"(
#include <metal_stdlib>
using namespace metal;
vertex float4 grid(uint id [[vertex_id]]) {
    uint i = id / 3;
    float2 pos = float2(i % 64, i / 64);
    pos += (id % 3 == 2) ? float2(.5, 1) : float2(id % 3, 0);
    return float4(pos * float2(1.0/32, -1.0/32) + float2(-1, 1), 0, 1);
}
fragment float4 color(texture2d<float, access::read> tex [[texture(0)]]) {
    return tex.read(uint2(0));
}
fragment float4 otherColor(texture2d<float, access::read> tex [[texture(0)]]) {
    return tex.read(uint2(1, 0));
}
fragment float4 sampled(texture2d<float> tex [[texture(0)]], sampler s [[sampler(0)]]) {
    return tex.sample(s, float2(1.25, .5));
}
)" options:nil error:&err];
        if (!lib) { NSLog(@"%@", err); return 2; }

        Bo3MetalShader vs{}, ps{}, sampled{}, other{};
        vs.mtl_fn = [lib newFunctionWithName:@"grid"];
        ps.mtl_fn = [lib newFunctionWithName:@"color"];
        vs.unique_id = 1;
        ps.unique_id = 2;
        vs.stage = BO3_STAGE_VS;
        ps.stage = BO3_STAGE_PS;
        vs.valid = ps.valid = true;
        vs.compiled = ps.compiled = true;
        bo3_binding_map_init(&vs.bindings);
        bo3_binding_map_init(&ps.bindings);
        ps.bindings.srv_mask_lo = 1;
        ps.bindings.srv[0] = 0;
        ps.bindings.srv_expect[0] = BO3_TEX_2D;
        sampled.mtl_fn = [lib newFunctionWithName:@"sampled"];
        sampled.unique_id = 3;
        sampled.stage = BO3_STAGE_PS;
        sampled.valid = sampled.compiled = true;
        sampled.bindings = ps.bindings;
        sampled.bindings.smp_mask = 1;
        sampled.bindings.smp[0] = 0;
        other.mtl_fn = [lib newFunctionWithName:@"otherColor"];
        other.unique_id = 4;
        other.stage = BO3_STAGE_PS;
        other.valid = other.compiled = true;
        other.bindings = ps.bindings;
        for (auto s : {&ps, &sampled, &other}) s->com.add_ref();
        IndexedState indexed(device);

        constexpr int pixels = 64 * 64;
        constexpr uint32_t colors[] = {0xff0000ff, 0xff00ff00};
        Bo3MetalTexture input[2]{}, target{};
        Bo3MetalSRV views[2]{};
        auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                    width:2 height:1 mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModeShared;
        for (int i = 0; i < 2; ++i) {
            input[i].res.dimension = BO3_D3D11_RESOURCE_DIMENSION_TEXTURE2D;
            input[i].mtl_tex = [dev newTextureWithDescriptor:td];
            const uint32_t texels[] = {colors[i], colors[1 - i]};
            [input[i].mtl_tex replaceRegion:MTLRegionMake2D(0,0,2,1) mipmapLevel:0
                                  withBytes:texels bytesPerRow:8];
            views[i].com.add_ref();
            views[i].resource = &input[i].res;
            views[i].mtl_tex = input[i].mtl_tex;
            views[i].mip_cnt = views[i].slice_cnt = 1;
        }
        td.width = td.height = 64;
        td.usage = MTLTextureUsageRenderTarget;
        target.res.dimension = BO3_D3D11_RESOURCE_DIMENSION_TEXTURE2D;
        target.mtl_tex = [dev newTextureWithDescriptor:td];
        Bo3MetalRTV rtv{};
        rtv.com.add_ref();
        rtv.resource = &target.res;
        rtv.array_size = 1;
        rtv.mtl_format = td.pixelFormat;
        auto output = &rtv;
        Bo3MetalContext c{};
        c.device = &device;
        c.vs = &vs;
        call(ctx_ps_set_shader, c, (uintptr_t)&ps);
        c.topology = BO3_D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST;
        using Clock = std::chrono::steady_clock;
        printf("%s, 4096 operations per batch, median ms\n", dev.name.UTF8String);
        if (!measure_target_switches()) return 7;
        enum { Fixed, TextureChange, TextureRebind, TargetRebind, PipelineSwitch, IndexedChange, IndexedRebind };
        const char *labels[] = {"draw-only", "texture-change", "texture-rebind", "target-rebind",
                                "pipeline-switch", "indexed-change", "indexed-rebind"};
        for (int mode = 0; mode < (int)std::size(labels); ++mode) {
            if (mode == PipelineSwitch) {
                auto view = &views[0];
                call(ctx_ps_set_srv, c, 0, 1, (uintptr_t)&view);
            }
            if (mode == IndexedChange) {
                call(ctx_ps_set_shader, c, (uintptr_t)&sampled);
                call(ctx_rs_set_state, c, (uintptr_t)&indexed.raster);
            }
            std::vector<double> cpu, gpu;
            // Start the GPU before sampling the first mode. Two batches alone
            // left first-mode GPU medians dependent on process launch order.
            const int warmup = mode == Fixed ? 128 : 2;
            for (int trial = -warmup; trial < 21; ++trial) @autoreleasepool {
                Bo3TexPendingClear clear{};
                clear.is_color = true;
                clear.aspects = BO3_ASPECT_COLOR_DEPTH;
                clear.fmt = td.pixelFormat;
                c.record_clear(&target, clear);
                auto start = Clock::now();
                for (int i = 0; i < pixels; ++i) {
                    if (mode >= IndexedChange) {
                        indexed.draw(c, i, mode == IndexedRebind);
                        continue;
                    }
                    if (i == 0 || mode == TargetRebind)
                        call(ctx_om_set_rts, c, 1, (uintptr_t)&output);
                    if (mode == PipelineSwitch) {
                        call(ctx_ps_set_shader, c, (uintptr_t)(i % 2 ? &other : &ps));
                    } else if (!i || mode >= TextureRebind || (mode == TextureChange && i % 8 == 0)) {
                        auto inputView = &views[mode == Fixed ? 0 : (i / 8) % 2];
                        call(ctx_ps_set_srv, c, 0, 1, (uintptr_t)&inputView);
                    }
                    call(ctx_draw, c, 3, i * 3);
                }
                if (mode >= IndexedChange && c.enc_stencil_ref != 63) return 8;
                if (mode == PipelineSwitch && c.pso_cache.size() != 2) return 11;
                c.end_active_encoder();
                auto elapsed = Clock::now() - start;
                auto cb = c.cmd_buf;
                c.cmd_buf = nil;
                [cb commit];
                [cb waitUntilCompleted];
                if (cb.status != MTLCommandBufferStatusCompleted) return 3;
                uint32_t data[pixels];
                [target.mtl_tex getBytes:data bytesPerRow:256 fromRegion:MTLRegionMake2D(0,0,64,64) mipmapLevel:0];
                for (int i = 0; i < pixels; ++i) {
                    const int color = mode == Fixed ? 0 : (mode == PipelineSwitch ? i % 2 : (i / 8) % 2);
                    if (data[i] != colors[color]) {
                        fprintf(stderr, "mode %d trial %d pixel %d got %08x\n", mode, trial, i, data[i]);
                        return 4;
                    }
                }
                if (trial >= 0) {
                    cpu.push_back(std::chrono::duration<double, std::milli>(elapsed).count());
                    gpu.push_back((cb.GPUEndTime - cb.GPUStartTime) * 1000);
                }
            }
            printf("%s cpu=%.4f gpu=%.4f\n", labels[mode], median(cpu), median(gpu));
        }
        if (!indexed.check_clipping(c, target)) { fprintf(stderr, "Clipping check failed\n"); return 10; }
        if (!indexed.release(c)) return 9;
        call(ctx_ps_set_shader, c);
        for (auto s : {&ps, &sampled, &other}) if (s->com.refcount != 1) return 12;
        call(ctx_om_set_rts, c);
        call(ctx_ps_set_srv, c, 0, 1);
        if (rtv.com.refcount != 1 || views[0].com.refcount != 1 || views[1].com.refcount != 1) return 5;
    }
}
