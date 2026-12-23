// Exercise the renderer's actual binding path without the game or a swap chain.
#include "d3d11_context.mm"
#include <chrono>
#include <cstdio>

enum class ClearPath { Attach, Flush, Filter };

static bool check_layers(id<MTLDevice> dev, bool mixed, bool depth = false, ClearPath path = ClearPath::Attach) {
    const bool flush = path != ClearPath::Attach;
    Bo3MetalDevice device{};
    device.mtl_queue = [dev newCommandQueue];
    device.default_dss_nodepth = [dev newDepthStencilStateWithDescriptor:[MTLDepthStencilDescriptor new]];
    device.default_dss = device.default_dss_nodepth;
    Bo3MetalContext c{};
    c.device = &device;
    c.perf_on = true;
    auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                width:256 height:256 mipmapped:NO];
    if (depth) td.pixelFormat = MTLPixelFormatDepth32Float;
    td.textureType = MTLTextureType2DArray;
    td.arrayLength = 5;
    td.usage = MTLTextureUsageRenderTarget;
    td.storageMode = MTLStorageModePrivate;
    Bo3MetalTexture t{};
    t.res.dimension = BO3_D3D11_RESOURCE_DIMENSION_TEXTURE2D;
    t.mtl_tex = [dev newTextureWithDescriptor:td];
    Bo3MetalRTV rtv{};
    rtv.resource = &t.res;
    rtv.mtl_format = td.pixelFormat;
    rtv.array_slice = 1;
    rtv.array_size = 4;
    Bo3MetalDSV dsv{};
    if (depth) {
        dsv.resource = &t.res;
        dsv.array_slice = 1;
        dsv.array_size = 4;
        c.dsv = &dsv;
    } else {
        c.rtvs[0] = &rtv;
        c.rtv_count = 1;
    }
    for (unsigned layer : {4u, 2u, 1u, 3u}) {
        Bo3TexPendingClear pc{};
        pc.slice = layer;
        pc.aspects = BO3_ASPECT_COLOR_DEPTH;
        pc.is_color = !depth;
        pc.depth = mixed && layer == 3 ? 0.5f : 1.0f;
        pc.fmt = td.pixelFormat;
        pc.color[mixed && layer == 3 ? 1 : 0] = 1;
        c.record_clear(&t, pc);
    }
    if (path == ClearPath::Filter) {
        // Clear the odd-colored slice first. The remaining runs must not
        // bridge the hole and overwrite it on the subsequent full drain.
        Bo3SubRange range;
        range.res = &t.res;
        range.sl0 = 3;
        range.sl_cnt = 1;
        c.materialize_clears(&t, &range);
        if (t.pending_clears.size() != 3 || c.perf_clr_materialized != 1) return false;
    }
    if (flush) {
        c.materialize_all_clears();
        if (c.perf_clr_materialized != 4) return false;
    } else if (!c.ensure_render_pass()) {
        return false;
    }
    if (!t.pending_clears.empty() || !c.pending_clear_texs.empty()) return false;
    c.end_active_encoder();
    constexpr int bytes = 256 * 256 * 4;
    auto readback = [dev newBufferWithLength:4 * bytes options:MTLResourceStorageModeShared];
    auto blit = [c.cmd_buf blitCommandEncoder];
    for (unsigned layer = 1; layer <= 4; ++layer)
        [blit copyFromTexture:t.mtl_tex sourceSlice:layer sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
                   sourceSize:MTLSizeMake(256,256,1) toBuffer:readback destinationOffset:(layer-1)*bytes
        destinationBytesPerRow:1024 destinationBytesPerImage:bytes];
    [blit endEncoding];
    [c.cmd_buf commit];
    [c.cmd_buf waitUntilCompleted];
    if (c.cmd_buf.status != MTLCommandBufferStatusCompleted) return false;
    for (unsigned layer = 1; layer <= 4; ++layer) {
        bool alternate = mixed && layer == 3;
        auto pixels = static_cast<const uint32_t *>(readback.contents) + (layer-1)*256*256;
        uint32_t expected = depth ? (alternate ? 0x3f000000u : 0x3f800000u) : (alternate ? 0xff00u : 0xffu);
        for (int i = 0; i < 256 * 256; ++i)
            if (pixels[i] != expected) return false;
    }
#ifndef BENCH_BASELINE
    if (c.pass_splits != (mixed ? (flush ? 3 : 4) : 1)) return false;
    if (c.perf_load_bytes + c.perf_store_bytes != (mixed && !flush ? 12u : 4u) * bytes) return false;
#endif
    printf("%s %s %s clears: %llu pass(es), %llu logical bytes loaded + stored\n",
           path == ClearPath::Filter ? "filtered" : flush ? "flushed" : "attached",
           depth ? "depth" : "color", mixed ? "mixed" : "uniform",
           c.pass_splits, c.perf_load_bytes + c.perf_store_bytes);
    return true;
}

#ifndef BENCH_BASELINE
// A repeated first slot must not hide a later change or a shorter array.
static bool check_raster_arrays() {
    Bo3MetalContext c{};
    Bo3D3D11_VIEWPORT vp[2] = {{0, 0, 32, 16, 0, 1}, {1, 1, 8, 8, 0, 1}};
    Bo3RECT rect[2] = {{0, 0, 32, 16}, {1, 1, 9, 9}};
    for (unsigned n : {2u, 2u, 1u, 0u}) {
        ctx_rs_set_viewports(nullptr, 0, (uintptr_t)&c, n, (uintptr_t)vp, 0, 0, 0,
                             {}, {}, {}, {}, {}, {}, {}, {});
        ctx_rs_set_scissors(nullptr, 0, (uintptr_t)&c, n, (uintptr_t)rect, 0, 0, 0,
                            {}, {}, {}, {}, {}, {}, {}, {});
        if (c.viewport_count != n || c.scissor_count != n ||
            memcmp(c.viewports, vp, n * sizeof(*vp)) || memcmp(c.scissors, rect, n * sizeof(*rect)))
            return false;
        vp[1].Width++;
        rect[1].right++;
    }
    return true;
}

// With no RTV or DSV, the viewport or first texture UAV defines the raster area.
static bool check_attachmentless_pass(id<MTLDevice> dev) {
    Bo3MetalDevice device{};
    device.mtl_queue = [dev newCommandQueue];
    device.default_dss_nodepth = [dev newDepthStencilStateWithDescriptor:[MTLDepthStencilDescriptor new]];
    Bo3MetalContext c{};
    c.device = &device;
    Bo3MetalUAV uav{};
    auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                width:32 height:16 mipmapped:NO];
    td.usage = MTLTextureUsageShaderWrite;
    uav.mtl_tex = [dev newTextureWithDescriptor:td];
    c.om_uavs[0] = &uav;
    if (!c.ensure_render_pass() || c.pass_w != 32 || c.pass_h != 16) return false;
    Bo3D3D11_VIEWPORT vp{0, 0, 64, 48, 0, 1};
    auto setViewport = [&](unsigned n) {
        ctx_rs_set_viewports(nullptr, 0, (uintptr_t)&c, n, (uintptr_t)&vp, 0, 0, 0,
                             {}, {}, {}, {}, {}, {}, {}, {});
    };
    setViewport(1);
    bool resized = c.ensure_render_pass() && c.pass_w == 64 && c.pass_h == 48;
    auto passes = c.pass_splits;
    setViewport(1);
    bool reused = c.ensure_render_pass() && c.pass_splits == passes;
    vp.TopLeftX = 0.25f;
    setViewport(1);
    bool fractional = c.ensure_render_pass() && c.pass_w == 65;
    setViewport(0);
    bool restored = c.ensure_render_pass() && c.pass_w == 32 && c.pass_h == 16;
    td.width = 80;
    Bo3MetalUAV larger{};
    larger.mtl_tex = [dev newTextureWithDescriptor:td];
    c.om_uavs[0] = &larger;
    c.om_dirty = true;
    bool rebound = c.ensure_render_pass() && c.pass_w == 80;
    c.om_uavs[0] = nullptr;
    c.om_dirty = true;
    bool ended = !c.ensure_render_pass() && !c.render_enc;
    c.end_active_encoder();
    [c.cmd_buf commit];
    [c.cmd_buf waitUntilCompleted];
    printf("UAV-only pass: resize=%d reuse=%d restore=%d rebind=%d end=%d\n",
           resized, reused, restored, rebound, ended);
    return resized && reused && fractional && restored && rebound && ended &&
           c.cmd_buf.status == MTLCommandBufferStatusCompleted;
}
#endif

int main() {
    @autoreleasepool {
        auto dev = MTLCreateSystemDefaultDevice();
        if (!dev) return 1;
#ifndef BENCH_BASELINE
        if (!check_attachmentless_pass(dev)) return 25;
#endif
        Bo3MetalDevice device{};
        device.mtl_dev = dev;
        Bo3MetalContext warm{};
        warm.device = &device;

#ifndef BENCH_BASELINE
        if (!check_raster_arrays()) return 27;
        uint64_t intervals[1000];
        for (int i = 0; i < 1000; ++i) intervals[i] = i % 100 ? 1000 : 5000;
        if (fabs(present_low_fps(intervals) * perf_ticks_to_ms(5000) - 1000) > 0.001) return 14;
        Bo3MetalRasterizerState rs{};
        warm.rs_state = &rs;
        warm.pass_w = warm.pass_h = 32;
        rs.desc.ScissorEnable = true;
        if (warm.clipped_scissor().width) return 16;
        warm.scissor_count = 1;
        warm.scissors[0] = {-2, 5, 40, 20};
        auto rect = warm.clipped_scissor();
        if (rect.x || rect.y != 5 || rect.width != 32 || rect.height != 15) return 17;
        warm.scissors[0] = {33, 0, 40, 32};
        if (warm.clipped_scissor().width) return 18;
        warm.scissor_count = 0;
        rs.desc.ScissorEnable = false;
        if (warm.clipped_scissor().width != 32) return 19;
        auto held = dispatch_group_create();
        dispatch_group_enter(held);
        warm.present_job = held;
        if (warm.join_pipeline_job(warm.present_job, true) || warm.present_job != held) return 20;
        dispatch_group_leave(held);
        if (!warm.join_pipeline_job(warm.present_job, true) || warm.present_job) return 21;
#endif
        auto begin = std::chrono::steady_clock::now();
#ifndef BENCH_BASELINE
        prewarm_fixed_pipelines(&warm);
        warm.join_pipeline_job(warm.present_job);
        warm.join_pipeline_job(warm.clear_job);
        if (!warm.blit_present_pso || !warm.clear_uav_psos_init) return 13;
#endif
        if (!ensure_blit_present_pso(&warm)) return 5;
        warm.ensure_clear_uav_psos();
        if (!warm.byte_copy_pso || !warm.clear_uav_buf_pso || !warm.clear_uav_bytes_pso) return 6;
        for (int i = 0; i < 3; ++i)
            if (!warm.clear_uav_1d_pso[i] || !warm.clear_uav_1d_arr_pso[i] ||
                !warm.clear_uav_2d_pso[i] || !warm.clear_uav_2d_arr_pso[i] ||
                !warm.clear_uav_3d_pso[i]) return 7;
        printf("Fixed pipeline creation: %.2f ms\n",
               std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - begin).count());
        if (!check_layers(dev, false) || !check_layers(dev, true)) return 4;
        if (!check_layers(dev, false, true) || !check_layers(dev, true, true)) return 22;
        for (bool depth : {false, true}) {
            for (bool mixed : {false, true})
                if (!check_layers(dev, mixed, depth, ClearPath::Flush)) return 26;
            if (!check_layers(dev, true, depth, ClearPath::Filter)) return 27;
        }
        auto queue = [dev newCommandQueue];
        auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                    width:16 height:16 mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        auto rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = [dev newTextureWithDescriptor:td];
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        Bo3MetalContext c{};
        Bo3MetalTexture textures[9]{};
        Bo3MetalSRV views[9]{};
        Bo3MetalSamplerState sampler{};
        sampler.com.add_ref();
        sampler.mtl_smp = [dev newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
        Bo3BindingMap map;
        bo3_binding_map_init(&map);
        for (int i = 0; i < 9; i++) {
            views[i].resource = &textures[i].res;
            views[i].mtl_tex = [dev newTextureWithDescriptor:td];
            views[i].mip_cnt = views[i].slice_cnt = 1;
            views[i].com.add_ref(); // test owns one reference
            if (i == 8) continue;
            auto input = &views[i];
            set_srvs_checked(&c, c.ps_srv, i, 1, &input);
            sampler.com.add_ref();
            c.ps_smp[i] = &sampler;
            map.srv[i] = map.smp[i] = i;
            map.srv_expect[i] = BO3_TEX_2D;
            map.srv_mask_lo |= 1u << i;
            map.smp_mask |= 1u << i;
        }
        Bo3StageSel sel{};
        sel.bindings = &map;
        // Exercise high SRV slots, binding-map changes, hazard unbinds and encoder resets.
        c.device = &device;
        device.dummy_tex_2d[0] = [dev newTextureWithDescriptor:td];
        auto check = [queue commandBuffer];
        c.render_enc = [check renderCommandEncoderWithDescriptor:rp];
        c.reset_enc_state_cache();
        Bo3BindingMap high = map;
        high.srv_mask_lo = 0;
        high.srv_mask_hi = 1ull << 63;
        high.srv[127] = 0;
        high.srv_expect[127] = BO3_TEX_2D;
        auto v = &views[8];
        set_srvs_checked(&c, c.ps_srv, 127, 1, &v);
        sel.bindings = &high;
        c.bind_stage_resources(BO3_STAGE_PS, sel);
        if (c.enc_ps_tex[0] != v->mtl_tex) return 8;
        c.unbind_srvs_overlapping(whole_range(v->resource));
        c.bind_stage_resources(BO3_STAGE_PS, sel);
        if (c.enc_ps_tex[0] != device.dummy_tex_2d[0]) return 9;
        sel.bindings = &map;
        c.bind_stage_resources(BO3_STAGE_PS, sel);
        if (c.enc_ps_tex[0] != views[0].mtl_tex) return 10;
        // A sampler-only change must break reuse even with all textures clean.
        auto set_sampler = [&](Bo3MetalSamplerState *state) {
            ctx_ps_set_samplers(nullptr, 0, (uintptr_t)&c, 0, 1, (uintptr_t)&state, 0, 0,
                                {}, {}, {}, {}, {}, {}, {}, {});
            c.bind_stage_resources(BO3_STAGE_PS, sel);
        };
        auto linear = [MTLSamplerDescriptor new];
        linear.minFilter = MTLSamplerMinMagFilterLinear;
        device.dummy_sampler = [dev newSamplerStateWithDescriptor:linear];
        set_sampler(nullptr);
        if (c.enc_ps_samp[0] != device.dummy_sampler) return 25;
        set_sampler(&sampler);
        if (c.enc_ps_samp[0] != sampler.mtl_smp) return 26;
        set_srvs_checked(&c, c.ps_srv, 0, 1, &v);
        c.bind_stage_resources(BO3_STAGE_PS, sel);
        if (c.enc_ps_tex[0] != v->mtl_tex) return 15;
        v = &views[0];
        set_srvs_checked(&c, c.ps_srv, 0, 1, &v);
        for (int i = 0; i < 8; ++i) {
            sampler.com.add_ref();
            c.vs_smp[i] = &sampler;
        }
        set_srvs_checked(&c, c.vs_srv, 0, 1, &v);
        c.bind_stage_resources(BO3_STAGE_VS, sel);
        if (c.enc_vs_tex[0] != v->mtl_tex || c.enc_ps_tex[0] != views[8].mtl_tex) return 23;
        Bo3MetalSamplerState *pair[] = {&sampler, nullptr};
        ctx_vs_set_samplers(nullptr, 0, (uintptr_t)&c, 6, 2, (uintptr_t)pair, 0, 0,
                            {}, {}, {}, {}, {}, {}, {}, {});
        c.bind_stage_resources(BO3_STAGE_VS, sel);
        if (c.enc_vs_samp[6] != sampler.mtl_smp || c.enc_vs_samp[7] != device.dummy_sampler ||
            c.enc_ps_samp[7] != sampler.mtl_smp) return 28;
        set_srvs_checked(&c, c.vs_srv, 0, 1, nullptr);
        c.bind_stage_resources(BO3_STAGE_VS, sel);
        if (c.enc_vs_tex[0] != device.dummy_tex_2d[0]) return 24;
        [c.render_enc endEncoding];
        [check commit];
        [check waitUntilCompleted];
        if (check.status != MTLCommandBufferStatusCompleted) return 11;
        using Clock = std::chrono::steady_clock;
        printf("%s, CPU ns per pixel-stage bind (median)\n", dev.name.UTF8String);
        for (int interval : {0, 8, 1}) {
            std::vector<double> samples;
            for (int trial = 0; trial < 23; trial++) @autoreleasepool {
                auto cb = [queue commandBuffer];
                c.render_enc = [cb renderCommandEncoderWithDescriptor:rp];
                c.reset_enc_state_cache();
                constexpr int count = 4096;
                auto start = Clock::now();
                for (int i = 0; i < count; i++) {
                    if (interval && i % interval == 0) {
                        auto v = &views[(i / interval & 1) ? 0 : 8];
                        set_srvs_checked(&c, c.ps_srv, 0, 1, &v);
                    }
                    c.bind_stage_resources(BO3_STAGE_PS, sel);
                }
                auto elapsed = Clock::now() - start;
                if (c.enc_ps_samp[0] != sampler.mtl_smp) return 12;
                if (c.enc_ps_tex[0] != views[0].mtl_tex || c.enc_ps_tex[7] != views[7].mtl_tex) return 2;
                [c.render_enc endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
                if (cb.status != MTLCommandBufferStatusCompleted) return 3;
                if (trial >= 2) samples.push_back(std::chrono::duration<double, std::nano>(elapsed).count() / count);
            }
            std::sort(samples.begin(), samples.end());
            printf("change interval %d: %.2f\n", interval, samples[samples.size()/2]);
        }
    }
}
