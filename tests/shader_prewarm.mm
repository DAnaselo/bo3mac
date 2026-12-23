// Background shader and pipeline preparation: correctness, lifetime and first-draw stall benchmarks.
// Run through tests/shader_prewarm.sh, which compares processes with and without it and supplies a
// stand-in Generic.metallib (tests/shader_prewarm_library.py) with materials of the family "lib".
// Materials of any other family need a DXBC translation, like those of Workshop maps.
#include "d3d11_context.mm"
#include "pipeline_recipes.h"
#include "shader_prewarm_fixtures.h"
#include <algorithm>
#include <chrono>
#include <cstdio>
#include <random>
#include <string>
#include <thread>

using Clock = std::chrono::steady_clock;
static double ms_since(Clock::time_point t0) {
    return std::chrono::duration<double, std::milli>(Clock::now() - t0).count();
}
static double median(std::vector<double> v) {
    std::sort(v.begin(), v.end());
    return v.empty() ? 0 : v[v.size() / 2];
}
[[noreturn]] static void fail(const char *what) {
    fprintf(stderr, "FAILED: %s\n", what);
    fflush(stderr);
    _exit(1);
}
static void check(bool ok, const char *what) { if (!ok) fail(what); }

static Bo3MetalDevice *g_device;
static float g_salt; // makes every custom shader new to Metal's compiler cache

static std::string shader_name(const char *family, int i) { // the game's naming scheme
    char buf[96];
    snprintf(buf, sizeof(buf), "%s_hlsl_%08x_%08X__GEN", family, i, i);
    return buf;
}
static Bo3MetalShader *make(Bo3ShaderStage stage, const std::vector<uint8_t> &dxbc, const std::string &name) {
    return bo3_shader_cache_create(g_device, stage, dxbc.data(), dxbc.size(), name.c_str());
}

struct Material { Bo3MetalShader *vs, *ps; };
static Material create_material(const char *family, int i) { // vertex shader first, as the game does
    const std::string name = shader_name(family, i);
    Bo3MetalShader *vs = make(BO3_STAGE_VS, prewarm_fixture_vs(), name);
    return {vs, make(BO3_STAGE_PS, prewarm_fixture_sampling_ps(g_salt + i * 0.0001f), name)};
}
static void release(const Material &m) { m.vs->com.release(); m.ps->com.release(); }
static bool compiled(const Material &m) { return m.vs->compiled.load() && m.ps->compiled.load(); }

static MTLRenderPipelineDescriptor *draw_state(const Material &m, MTLPixelFormat format) {
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = m.vs->mtl_fn;
    d.fragmentFunction = m.ps->mtl_fn;
    MTLVertexDescriptor *v = [MTLVertexDescriptor new];
    for (int i = 0; i < 31; i++) {
        if (!(m.vs->vs_input_mask & (1u << i))) continue;
        v.attributes[i].format = m.vs->vs_input_fmt[i];
        v.attributes[i].offset = 16 * i;
        v.attributes[i].bufferIndex = 30;
        v.layouts[30].stride = 16 * (i + 1);
    }
    d.vertexDescriptor = v;
    d.colorAttachments[0].pixelFormat = format;
    d.colorAttachments[0].blendingEnabled = YES;
    d.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    d.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    return d;
}
constexpr MTLPixelFormat kUsual = MTLPixelFormatRGBA8Unorm_sRGB, kUnseen = MTLPixelFormatRGB10A2Unorm;

// A material's first draw, as the render thread does it. Returns how long it blocked.
static double first_draw(const Material &m, MTLPixelFormat format = kUsual, bool learn = true) {
    @autoreleasepool {
        const auto t0 = Clock::now();
        check(bo3_shader_ensure_compiled(m.vs) && bo3_shader_ensure_compiled(m.ps), "shader preparation");
        MTLRenderPipelineDescriptor *d = draw_state(m, format);
        NSError *err = nil;
        id<MTLRenderPipelineState> pso = bo3_pso_create_render(g_device->mtl_dev, d, &err, false);
        const double ms = ms_since(t0);
        if (!pso) fail(err.localizedDescription.UTF8String);
        if (learn) bo3_pipeline_learn(m.ps, d);
        return ms;
    }
}
static Bo3ShaderStallStats stats() { Bo3ShaderStallStats s = {}; bo3_shader_stall_take(&s); return s; }
static uint64_t work_done() { const Bo3ShaderStallStats s = stats(); return s.prewarm_done + s.prewarm_skipped + s.prewarm_pipelines; }
// The compiler service shares the efficiency cores with everything else that runs, so waiting has no
// overall limit. It fails when the workers have finished nothing for two minutes.
template <class Ready> static void wait_until(Ready ready, const char *what) {
    auto t0 = Clock::now();
    for (uint64_t last = work_done(); !ready(); usleep(500)) {
        if (const uint64_t now = work_done(); now != last) { last = now; t0 = Clock::now(); }
        check(ms_since(t0) < 120000, what);
    }
}
static void wait_idle() { wait_until([] { return bo3_shader_prewarm_wait_idle(1000); }, "background work never finished"); }
// How many pipelines are prepared for a material like this one.
static uint64_t predictions(const Material &m, const char *family) {
    return bo3_recipes_predict(family, m.vs->mtl_fn, m.ps->mtl_fn, SIZE_MAX).count;
}

static uint64_t digest_of(const Bo3MetalShader *sh, uint64_t h) {
    check(sh->name == sh->mtl_fn.name.UTF8String, "every shader has its own function");
    auto add = [&](const void *p, size_t n) {
        for (size_t i = 0; i < n; i++) { h ^= ((const uint8_t *)p)[i]; h *= 1099511628211ULL; }
    };
    add(&sh->valid, sizeof(sh->valid));
    add(&sh->bindings, sizeof(sh->bindings));
    add(&sh->vs_input_mask, sizeof(sh->vs_input_mask));
    add(sh->vs_input_fmt, sizeof(sh->vs_input_fmt));
    return h;
}

// Draw one pixel with a prepared constant-color shader, in a state its family was never drawn in.
static bool readback(Bo3MetalShader *ps, const float want[3]) {
    id<MTLDevice> dev = g_device->mtl_dev;
    id<MTLLibrary> lib = [dev newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\n"
                                                    "vertex float4 tri(uint id [[vertex_id]]) {\n"
                                                    "  float2 p = float2((id << 1) & 2, id & 2);\n"
                                                    "  return float4(p * 2 - 1, 0, 1); }\n"
                                           options:nil error:nil];
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [lib newFunctionWithName:@"tri"];
    d.fragmentFunction = ps->mtl_fn;
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Float;
    id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:d error:nil];
    if (!pso) return false;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float
                                                                                  width:1 height:1 mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget;
    td.storageMode = MTLStorageModeShared;
    id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = tex;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLCommandBuffer> cb = [g_device->mtl_queue commandBuffer];
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
    [enc setRenderPipelineState:pso];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    float px[4] = {};
    [tex getBytes:px bytesPerRow:sizeof(px) fromRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0];
    return px[0] == want[0] && px[1] == want[1] && px[2] == want[2] && px[3] == 1.0f;
}

// Custom materials: a level creates them, then draws them. Checks that background preparation changes
// nothing but the timing, and that shaders released while queued are handled.
static void run_custom(int count, bool prewarm) {
    const Material known = create_material("bench", 9999);
    first_draw(known); // the family has been seen on screen

    std::vector<Material> level;
    for (int i = 0; i < count; i++) level.push_back(create_material("bench", i));
    const float color[3] = {0.25f, 0.5f, 0.75f};
    Bo3MetalShader *constant = make(BO3_STAGE_PS, prewarm_fixture_constant_ps(color[0], color[1], color[2]),
                                    shader_name("bench", 5000));
    Bo3MetalShader *cs = make(BO3_STAGE_CS, prewarm_fixture_cs(), "bench_cs");
    if (prewarm) wait_idle();
    const Bo3ShaderStallStats before = stats();
    double total = 0;
    for (const Material &m : level) total += first_draw(m);
    const Bo3ShaderStallStats after = stats();
    check(before.shader_count == 2 && after.shader_count == (prewarm ? 2 : 2 + 2 * level.size()) &&
          after.pso_count == 1 + level.size(), "only what the game thread builds itself counts as a stall");
    check(bo3_shader_ensure_compiled(constant) && bo3_shader_ensure_compiled(cs), "fixtures");
    check(cs->cs_pso != nil, "compute pipeline built with its shader");
    check(readback(constant, color), "readback");

    uint64_t digest = 14695981039346656037ULL;
    for (const Material &m : level) digest = digest_of(m.ps, digest_of(m.vs, digest));
    digest = digest_of(cs, digest_of(constant, digest));

    for (int i = 0; i < 4; i++) { // two threads prepare the same shader, a third uses it the moment it is marked ready
        const Material m = create_material("bench", 7000 + i);
        std::thread a([&] { bo3_shader_ensure_compiled(m.ps); }), b([&] { bo3_shader_ensure_compiled(m.ps); });
        while (!m.ps->compiled.load()) {}
        check(m.ps->valid && m.ps->mtl_fn, "a shader is complete once it is marked ready");
        a.join();
        b.join();
        release(m);
    }
    std::vector<Bo3MetalShader *> kept;
    for (int i = 0; i < 48; i++) { // released before, while or after a worker or the render thread prepares them
        const Material m = create_material("bench", 6000 + i);
        if (i % 2) bo3_shader_ensure_compiled(i % 4 == 1 ? m.ps : m.vs);
        m.vs->com.release();
        if (i % 8) m.ps->com.release(); else kept.push_back(m.ps); // outlives its vertex shader
    }
    wait_idle();
    const Bo3ShaderStallStats end = stats();
    check(end.prewarm_queued == end.prewarm_done + end.prewarm_skipped, "every queued shader is accounted for");
    check(prewarm == (end.prewarm_queued != 0), "BO3MAC_SHADER_PREWARM is respected");
    printf("materials=%d first_draw_ms=%.3f stall_ms=%.3f max_block_ms=%.3f\ndigest=%016llx\n", count, total,
           (double)(after.shader_ns + after.pso_ns - before.shader_ns - before.pso_ns) / 1e6,
           (double)after.max_ns / 1e6, (unsigned long long)digest);
    for (Bo3MetalShader *ps : kept) ps->com.release();
    for (const Material &m : level) release(m);
    release(known);
    constant->com.release();
    cs->com.release();
    // Left are the device's own reference, the test's, and the last vertex shader, waiting for its pixel shader.
    check(g_device->internal_refs.load() == (prewarm ? 3 : 2), "no other shader outlives the game's references");
}

static bool reflected(const char *stage, int i) { // a function of the library, whether the game has created it or not
    Bo3BindingMap map;
    return bo3_refl_cache_lookup((stage + shader_name("lib", i)).c_str(), &map);
}

// Library materials: once the family was drawn, all others must be ready for their first draw, even
// those the game has not created yet. `teach` = false is the original behavior: nothing is predicted.
static void run_library(int count, bool teach) {
    std::vector<Material> materials = {create_material("lib", 0)};
    first_draw(materials[0], kUsual, teach);
    for (int i = 1; i < count / 2; i++) materials.push_back(create_material("lib", i));
    if (teach) wait_idle();
    for (int i = 0; teach && i < count; i++) {
        for (const char *stage : {"vs_main_", "fs_main_", "cs_main_"}) {
            if (stage[0] == 'c' && i > 0) continue; // there is one compute shader
            check(reflected(stage, i), "library fully reflected");
        }
    }
    for (int i = (int)materials.size(); i < count; i++) materials.push_back(create_material("lib", i));
    Bo3MetalShader *cs = make(BO3_STAGE_CS, prewarm_fixture_cs(), shader_name("lib", 0));
    std::vector<double> usual, unseen;
    for (int i = 1; i < count; i++) usual.push_back(first_draw(materials[i], kUsual, teach));
    for (int i = 1; i < count; i++) unseen.push_back(first_draw(materials[i], kUnseen, false));
    if (teach) { // drawn in a second state: the whole family gets the pipelines of both
        wait_idle();
        check(cs->compiled.load() && cs->cs_pso, "compute shaders come with their pipeline");
        const uint64_t built = stats().prewarm_pipelines;
        first_draw(materials[0], kUnseen);
        wait_idle();
        const uint64_t each = predictions(materials[0], "lib");
        check(each >= 2 && stats().prewarm_pipelines == built + count * each, "a new state is prepared for the whole family");
    }
    uint64_t digest = 14695981039346656037ULL;
    for (const Material &m : materials) {
        check(m.vs->from_generic_metallib && m.ps->from_generic_metallib, "library functions are used");
        digest = digest_of(m.ps, digest_of(m.vs, digest));
        release(m);
    }
    check(bo3_shader_ensure_compiled(cs) && cs->from_generic_metallib, "compute shader");
    digest = digest_of(cs, digest);
    cs->com.release();
    if (teach) check(median(usual) * 4 < median(unseen), "predicted pipelines are ready");
    printf("library first_draw_median_ms=%.3f first_draw_max_ms=%.3f unpredicted_state_median_ms=%.3f\ndigest=%016llx\n",
           median(usual), *std::max_element(usual.begin(), usual.end()), median(unseen), (unsigned long long)digest);
}

// Custom shaders wait until their family is drawn (most never are), then come with their pipelines.
static void run_parked() {
    std::vector<Material> level;
    for (int i = 0; i < 6; i++) level.push_back(create_material("workshop", i));
    release(create_material("workshop", 6)); // unloaded before its family is drawn
    wait_idle();
    for (const Material &m : level) check(!compiled(m), "a family that was never drawn is not translated");
    first_draw(level[0]);
    wait_idle();
    for (const Material &m : level) check(compiled(m) && m.ps->valid, "the family's other materials follow its first draw");
    const Bo3ShaderStallStats s = stats();
    const uint64_t each = predictions(level[0], "workshop");
    check(s.prewarm_done == 10 && s.prewarm_skipped == 4, "shaders already drawn or released are skipped");
    check(s.prewarm_pipelines == 5 * each, "their pipelines are built");
    // Depth passes have a vertex shader only, and pixel shaders may share one.
    Bo3MetalShader *lone = make(BO3_STAGE_VS, prewarm_fixture_vs(), shader_name("workshop", 7));
    level.push_back(create_material("workshop", 8));
    level.push_back({lone, make(BO3_STAGE_PS, prewarm_fixture_sampling_ps(g_salt + 0.0009f), shader_name("workshop", 9))});
    wait_idle();
    for (const Material &m : level) check(compiled(m), "shaders without a partner of their own are prepared");
    check(stats().prewarm_pipelines == 7 * each, "every pixel shader gets its pipelines");
    std::vector<double> ready, unseen;
    for (int i = 1; i < 6; i++) ready.push_back(first_draw(level[i], kUsual, false));
    for (int i = 1; i < 6; i++) unseen.push_back(first_draw(level[i], kUnseen, false));
    printf("parked: first draws took %.3f ms with predicted pipelines, %.3f ms without\n", median(ready), median(unseen));
    check(median(ready) * 4 < median(unseen), "their first draws find the pipelines ready");
    for (const Material &m : level) release(m);
    // Levels come and go: shaders the game has released must not pile up, parked or waiting for a worker.
    std::vector<Material> kept;
    const uint32_t before = g_device->internal_refs.load();
    for (const char *family : {"never_drawn", "workshop"}) {
        for (int i = 0; i < 3000; i++) {
            const Material m = create_material(family, 1000 + i);
            if (i % 500 == 0) kept.push_back(m); else release(m);
        }
        const uint32_t held = g_device->internal_refs.load() - before;
        printf("%s: %u shaders alive after 5988 of 6000 were released\n", family, held);
        check(held < 1200, "queued shaders are dropped once released");
    }
    first_draw(kept[0]);
    wait_idle();
    for (const Material &m : kept) check(compiled(m), "shaders the game still has are not dropped");
    const Bo3ShaderStallStats end = stats();
    check(end.prewarm_queued == end.prewarm_done + end.prewarm_skipped, "every queued shader is accounted for");
    for (const Material &m : kept) release(m);
}

// Metal's compiler process can crash, which fails every build in progress. What a worker could not build
// is tried again by the draw, whose result is final. Unreadable bytecode stands in for the crash.
static void run_retry() {
    first_draw(create_material("retry", 9999));
    const std::vector<uint8_t> good = prewarm_fixture_sampling_ps(g_salt);
    std::vector<uint8_t> bad = good;
    const char tag[] = {'S', 'H', 'E', 'X'};
    *std::search(bad.begin(), bad.end(), tag, tag + 4) = 'X';
    std::vector<Material> materials;
    for (int i = 0; i < 2; i++) {
        const std::string name = shader_name("retry", i);
        Bo3MetalShader *vs = make(BO3_STAGE_VS, prewarm_fixture_vs(), name);
        materials.push_back({vs, make(BO3_STAGE_PS, bad, name)});
    }
    wait_idle();
    for (const Material &m : materials) check(m.vs->compiled && !m.ps->compiled, "a worker's failure is not final");
    materials[0].ps->dxbc_bytes = good; // the compiler is back
    first_draw(materials[0]);
    check(!bo3_shader_ensure_compiled(materials[1].ps) && materials[1].ps->compiled, "a draw's failure is final");
    for (const Material &m : materials) release(m);

    // A compute pipeline that can never be built must not be tried at every dispatch.
    Bo3MetalShader *cs = make(BO3_STAGE_CS, prewarm_fixture_cs(), "retry_cs");
    check(bo3_shader_ensure_compiled(cs), "compute fixture");
    id<MTLLibrary> lib = [g_device->mtl_dev newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\n"
                                                                  "kernel void big(device float *out [[buffer(0)]], uint i [[thread_position_in_grid]]) {\n"
                                                                  "  threadgroup float t[10000]; t[i] = i; out[i] = t[i / 2]; }\n"
                                                         options:nil error:nil];
    id<MTLFunction> too_big = [lib newFunctionWithName:@"big"], fits = cs->mtl_fn;
    check(too_big != nil, "oversized compute function");
    Bo3MetalContext *context = new Bo3MetalContext();
    context->device = g_device;
    context->cs = cs;
    cs->cs_pso = nil;
    cs->mtl_fn = too_big;
    const uint64_t before = stats().pso_count;
    for (int i = 0; i < 100; i++) check(!compute_pipeline(context), "oversized compute pipeline");
    check(stats().pso_count - before == 8, "a broken compute pipeline is tried less and less often");
    cs->mtl_fn = fits;
    int more = 0;
    while (!compute_pipeline(context) && more < 100) more++;
    check(more == 35, "a later try can succeed");
    cs->com.release();
    puts("retry: failed preparations are left to the draw, broken compute pipelines are tried less often");
}

// What one session learns is available to the next ones: "learn" saves at exit, "crash" while playing,
// "use" expects both and "damaged" finds a broken file. `library` is the size of the game's library.
static void run_saved(int library, const std::string &step) {
    const bool crash = step == "crash", expected = step == "use";
    if (crash || step == "learn") {
        const std::string file = std::string(getenv("BO3MAC_CACHE_DIR")) + "/pipeline_recipes_v1.txt";
        if (crash) unlink(file.c_str()); // loaded already, and always written as a whole
        const Material m = create_material(crash ? "saved" : "lib", 0);
        first_draw(m);
        release(m);
        wait_idle();
        if (!crash) return;
        wait_until([&] { bo3_shader_cache_on_present(); return access(file.c_str(), R_OK) == 0; }, "recipes are saved while playing");
        _exit(0);
    }
    check(bo3_recipes_known("saved") == expected && bo3_recipes_known("lib") == expected, "recipes of the earlier sessions");
    const Material m = create_material("saved", 1);
    wait_idle();
    check(compiled(m) == expected, "prepared without a draw in this session");
    Bo3PsoCacheStats cache;
    bo3_pso_cache_get_stats(&cache);
    check(cache.refl_loaded >= 2 * (uint64_t)library, "bindings found in the background are saved");
    if (expected) check(stats().prewarm_pipelines >= 1 + (uint64_t)library, "the library is prepared without a draw as well");
    release(m);
}

// Worst case for background work: the game has just created `backlog` custom materials it may never draw
// while the render thread needs 24 new ones right now. Prints how long each of those blocked it.
static void run_flood(int backlog) {
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    first_draw(create_material("flood", 9999));
    for (int i = 0; i < backlog; i++) create_material("flood", i);
    std::vector<double> ms;
    for (int i = 0; i < 24; i++) {
        ms.push_back(first_draw(create_material("demand", 5000 + i)));
        usleep(16000); // the rest of the frame
    }
    printf("urgent_median_ms=%.2f urgent_max_ms=%.2f\n", median(ms), *std::max_element(ms.begin(), ms.end()));
    fflush(stdout);
    _exit(0); // the remaining backlog is irrelevant here
}

// A new area with no loading time to get ahead: the game creates 200 library materials and at once
// draws 100 of them, in another order. Prints the total stall.
static void run_burst(bool teach) {
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    first_draw(create_material("lib", 200), kUsual, teach);
    std::vector<Material> area;
    for (int i = 0; i < 200; i++) area.push_back(create_material("lib", i));
    std::shuffle(area.begin(), area.end(), std::mt19937((unsigned)(g_salt * 1e6f)));
    double total = 0, worst = 0;
    for (int i = 0; i < 100; i++) {
        const double ms = first_draw(area[i], kUsual, teach);
        total += ms;
        worst = std::max(worst, ms);
    }
    printf("total_ms=%.1f worst_ms=%.2f\n", total, worst);
    fflush(stdout);
    _exit(0);
}

// The game quits through exit(), which runs static destructors, while workers are still busy.
// This object is constructed before the renderer's statics, so it is destroyed after them. It stands in
// for the rest of the process teardown (AppKit, audio, Metal itself), when a worker must not touch them.
static Clock::time_point g_quit;
static struct Teardown {
    ~Teardown() {
        if (g_quit == Clock::time_point{}) return;
        const bool gave_up = ms_since(g_quit) >= 500; // exit() waits no longer for a build that takes this long
        const uint64_t before = work_done();
        usleep(1000000);
        check(gave_up || work_done() == before, "workers have stopped before the process is torn down");
    }
} g_teardown;
static void run_quit(int library) { // library materials keep the workers busy, without any they translate
    first_draw(create_material("quit", 9999));
    for (int i = 0; i < 200; i++) create_material(i < library ? "lib" : "quit", i);
    usleep(110000 + (useconds_t)(g_salt * 100000)); // translations start after 100 ms; vary what exit() interrupts
    g_quit = Clock::now();
    exit(0);
}

// The queue's own hold on a shader must not show up in the AddRef/Release results the game sees.
static void run_refcount() {
    first_draw(create_material("ref", 9999));
    std::vector<Material> materials;
    for (int i = 0; i < 16; i++) materials.push_back(create_material(i % 2 ? "ref" : "parked", i));
    int wrong = 0;
    for (const Material &m : materials) {
        for (Bo3MetalShader *sh : {m.vs, m.ps}) {
            wrong += sh->com.add_ref() != 2;
            wrong += sh->com.release() != 1;
            wrong += sh->com.release() != 0;
        }
    }
    wait_idle();
    printf("refcount: %d of 96 AddRef/Release results visible to the game were wrong\n", wrong);
    check(wrong == 0, "reference counts");
}

// The order of the work, exact with one worker: shaders found in the game's metallib come first, then
// speculative translations even when those were queued earlier, the newest one first, then the rest of
// the metallib. (BO3MAC_SHADER_PREWARM_THREADS=1, a library of 16 materials)
static void run_tiers() {
    first_draw(create_material("translate", 9999));
    std::vector<Material> translate, matched;
    for (int i = 0; i < 10; i++) translate.push_back(create_material("translate", i));
    for (int i = 0; i < 10; i++) matched.push_back(create_material("lib", i));
    auto done = [](const std::vector<Material> &v) { return std::count_if(v.begin(), v.end(), compiled); };
    auto rest = [] { long n = 0; for (int i = 10; i < 16; i++) n += reflected("fs_main_", i); return n; };
    const long started = done(translate) + 1, started_rest = rest() + 1; // one job may be under way
    long early = 0;
    wait_until([&] {
        const long now = done(translate);
        if (done(matched) == 10) return true;
        early = now; // these came before the last library match
        return false;
    }, "library matches are prepared");
    for (const Material &m : matched) check(m.ps->valid && m.ps->from_generic_metallib, "library match used");
    check(early <= started, "translations wait for library matches");
    const auto t0 = Clock::now();
    wait_until([&] { return done(translate) > started; }, "translations follow");
    const double each_ms = ms_since(t0) / (done(translate) - early);
    check(compiled(translate.back()), "the newest translation comes first");

    // No guess may start while a game thread waits for a shader, here for as long as five translations take.
    const Material slow = create_material("demand", 0);
    std::atomic<bool> held{false};
    std::thread other([&] {
        std::lock_guard<std::mutex> lk(slow.vs->compile_mtx);
        held = true;
        usleep((useconds_t)(1000 * std::max(300.0, 5 * each_ms)));
    });
    while (!held) usleep(100);
    const long before = done(translate);
    bo3_shader_ensure_compiled(slow.vs);
    const long during = done(translate) - before;
    other.join();
    check(during <= 2, "translations pause while a game thread is building"); // one under way, one just starting

    wait_until([&] {
        const long now = rest();
        if (compiled(translate.front())) return true;
        check(now <= started_rest, "the rest of the library waits for translations");
        return false;
    }, "every translation is prepared");
    wait_idle();
    for (const Material &m : translate) check(compiled(m) && m.ps->valid, "no translation is lost");
    check(rest() == 6, "the rest of the library is prepared as well");
    printf("tiers: %ld of 10 translations came before the last library match, %ld during a stall of five\n", early, during);
}

void run_recipes(); // tests/pipeline_recipes.mm

int main(int argc, char **argv) {
    @autoreleasepool {
        const bool prewarm = !(getenv("BO3MAC_SHADER_PREWARM") && strcmp(getenv("BO3MAC_SHADER_PREWARM"), "0") == 0);
        const bool teach = !getenv("NO_RECIPES");
        const std::string mode = argc > 1 ? argv[1] : "custom";
        const int n = argc > 2 ? atoi(argv[2]) : 24;
        g_salt = argc > 3 ? (float)atof(argv[3]) : 0.25f;
        if (mode == "recipes") { run_recipes(); return 0; }
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) fail("no Metal device");
        g_device = new Bo3MetalDevice{};
        g_device->add_internal_ref(); // the test's own reference keeps the device alive
        g_device->mtl_dev = dev;
        g_device->mtl_queue = [dev newCommandQueue];
        bo3_shader_cache_init(dev);
        if (mode == "custom") run_custom(n, prewarm);
        else if (mode == "library") run_library(n, teach);
        else if (mode == "parked") run_parked();
        else if (mode == "saved") run_saved(n, argc > 4 ? argv[4] : "learn");
        else if (mode == "flood") run_flood(n);
        else if (mode == "burst") run_burst(teach);
        else if (mode == "quit") run_quit(n);
        else if (mode == "refcount") run_refcount();
        else if (mode == "retry") run_retry();
        else if (mode == "tiers") run_tiers();
        else fail("unknown mode");
    }
    return 0;
}
