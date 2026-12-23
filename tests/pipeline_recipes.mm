// Unit tests of metal/pipeline_recipes.mm, run by tests/shader_prewarm.sh as "shader_prewarm recipes".
// This file takes the place of the module in that program, to reach its internals.
#include "../metal/pipeline_recipes.mm"
#include <cstdio>
#include <random>
#include <set>

static void check(bool ok, const char *what) {
    if (ok) return;
    fprintf(stderr, "FAILED: %s\n", what);
    exit(1);
}
static void forget() { g_states.clear(); g_layouts.clear(); }
static std::set<std::string> lines_of(const std::string &text) {
    std::set<std::string> lines;
    std::istringstream in(text);
    for (std::string line; std::getline(in, line);) if (line.find(" : ") != std::string::npos) lines.insert(line);
    return lines;
}

static id<MTLDevice> g_dev;
static id<MTLFunction> g_fs;

// A vertex shader that reads exactly these inputs ("0:31,1:39": attribute and Metal vertex format).
static id<MTLFunction> vertex_shader(const std::string &inputs) {
    std::string fields, uses;
    std::istringstream in(inputs == "none" ? "" : inputs);
    for (std::string item; std::getline(in, item, ',');) {
        int index = 0, format = 0;
        sscanf(item.c_str(), "%d:%d", &index, &format);
        const bool f = format >= MTLVertexFormatFloat && format <= MTLVertexFormatFloat4;
        const bool u = format >= MTLVertexFormatUInt && format <= MTLVertexFormatUInt4;
        const int size = format - (f ? MTLVertexFormatFloat : u ? MTLVertexFormatUInt : MTLVertexFormatInt) + 1;
        const std::string type = (f ? "float" : u ? "uint" : "int") + (size > 1 ? std::to_string(size) : "");
        fields += type + " a" + std::to_string(index) + " [[attribute(" + std::to_string(index) + ")]];\n";
        uses += " + float(in.a" + std::to_string(index) + (size > 1 ? ".x)" : ")");
    }
    const std::string source = "#include <metal_stdlib>\nusing namespace metal;\nstruct In { " + fields + " };\n" +
        (fields.empty() ? "vertex float4 v() { return 0; }" : "vertex float4 v(In in [[stage_in]]) { return float4(0" + uses + "); }");
    NSError *err = nil;
    id<MTLLibrary> lib = [g_dev newLibraryWithSource:@(source.c_str()) options:nil error:&err];
    if (!lib) { fprintf(stderr, "%s\n%s\n", source.c_str(), err.localizedDescription.UTF8String); exit(1); }
    return [lib newFunctionWithName:@"v"];
}

static MTLRenderPipelineDescriptor *drawn(id<MTLFunction> vs, MTLPixelFormat format, uint32_t stride) {
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = vs;
    d.fragmentFunction = g_fs;
    d.colorAttachments[1].pixelFormat = format;
    d.colorAttachments[1].blendingEnabled = YES;
    d.colorAttachments[1].sourceRGBBlendFactor = MTLBlendFactorDestinationColor;
    d.colorAttachments[1].alphaBlendOperation = MTLBlendOperationMax;
    d.colorAttachments[1].writeMask = MTLColorWriteMaskRed | MTLColorWriteMaskAlpha;
    d.depthAttachmentPixelFormat = d.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
    d.rasterSampleCount = 4;
    d.alphaToCoverageEnabled = YES;
    MTLVertexDescriptor *v = [MTLVertexDescriptor new];
    v.attributes[0].format = MTLVertexFormatHalf4;
    v.attributes[0].offset = 8;
    v.attributes[0].bufferIndex = 30;
    v.attributes[2].format = MTLVertexFormatUChar4;
    v.attributes[2].bufferIndex = 14;
    v.layouts[30].stride = stride;
    v.layouts[14].stride = 16;
    v.layouts[14].stepFunction = MTLVertexStepFunctionConstant;
    v.layouts[14].stepRate = 0;
    d.vertexDescriptor = v;
    return d;
}
static bool same(MTLRenderPipelineDescriptor *a, MTLRenderPipelineDescriptor *b) {
    return a.vertexFunction == b.vertexFunction && a.fragmentFunction == b.fragmentFunction &&
           read_state(a) == read_state(b) && read_layout(a.vertexDescriptor) == read_layout(b.vertexDescriptor);
}

static void test_names() {
    check(bo3_shader_family("fs_main_gbuffer_lit_hlsl_0931d23c_076CCB0E__GEN") == "gbuffer_lit", "usual name");
    check(bo3_shader_family("vs_main_shaderworks_sw4_2d_fx_99b5970f_6AD7F191__GEN") == "shaderworks_sw4_2d_fx", "effect name");
    check(bo3_shader_family("fs_main_floatz_noarray") == "floatz_noarray", "name without hashes");
    check(bo3_shader_family("fs_main_x__GEN") == "x", "short name");
    check(bo3_shader_family("odd") == "odd" && bo3_shader_family("").empty(), "no name");
}

static void test_builtin() {
    forget();
    bo3_recipes_add_builtin();
    const std::set<std::string> lines = lines_of(kBuiltin);
    size_t expected = 0, states = 0, layouts = 0;
    for (const std::string &line : lines) {
        std::istringstream keys(line.substr(line.find(" : ") + 3));
        for (std::string key; keys >> key;) expected++;
    }
    for (const auto &e : g_states) states += e.second.size();
    for (const auto &e : g_layouts) layouts += e.second.size();
    check(states + layouts == expected && states > 0 && layouts > 0, "every built-in recipe is accepted");
    check(bo3_recipes_save().empty(), "built-in recipes are not saved");
    // Metal aborts on an invalid state, so build with each one. Mismatched outputs are plain errors.
    id<MTLFunction> plain = vertex_shader("none");
    size_t built = 0;
    for (const auto &e : g_states) {
        for (const Recipe &r : e.second) {
            MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
            d.vertexFunction = plain;
            d.fragmentFunction = g_fs;
            apply_state(r.numbers, d);
            check(read_state(d) == r.numbers, "state survives a round trip");
            built += [g_dev newRenderPipelineStateWithDescriptor:d error:nil] != nil;
        }
    }
    check(built == states, "every built-in state builds");
    for (const auto &e : g_layouts) {
        id<MTLFunction> vs = vertex_shader(e.first);
        Numbers packed;
        check(vertex_inputs(vs, &packed) == e.first, "vertex inputs are recognized");
        for (const Recipe &r : e.second) {
            MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
            d.vertexFunction = vs;
            d.vertexDescriptor = make_layout(r.numbers);
            d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
            check(read_layout(d.vertexDescriptor) == r.numbers, "layout survives a round trip");
            d.fragmentFunction = g_fs;
            check([g_dev newRenderPipelineStateWithDescriptor:d error:nil] != nil, "every built-in layout builds");
        }
    }
    printf("recipes: %zu built-in states and %zu layouts build\n", states, layouts);
}

static void test_learning() {
    forget();
    id<MTLFunction> vs = vertex_shader("0:31,2:36");
    check(bo3_recipes_predict("lit", vs, g_fs, 9).count == 0 && !bo3_recipes_known("lit"), "nothing known yet");
    MTLRenderPipelineDescriptor *first = drawn(vs, MTLPixelFormatRGBA16Float, 32);
    bool new_state = false;
    check(bo3_recipes_learn("lit", first, &new_state) && new_state && bo3_recipes_known("lit"), "learns");
    check(!bo3_recipes_learn("lit", first, &new_state) && !new_state, "learns only once");
    NSArray *p = bo3_recipes_predict("lit", vs, g_fs, 9);
    check(p.count == 1 && same(p[0], first), "predicts what was drawn");

    MTLRenderPipelineDescriptor *second = drawn(vs, MTLPixelFormatRGBA8Unorm, 48);
    check(bo3_recipes_learn("lit", second, &new_state) && new_state, "learns another state");
    p = bo3_recipes_predict("lit", vs, g_fs, 9);
    check(p.count == 4 && same(p[0], second), "most recent state and layout first");
    check(!bo3_recipes_learn("lit", first, &new_state) && same(bo3_recipes_predict("lit", vs, g_fs, 9)[0], first), "also when it was known");
    check(bo3_recipes_predict("lit", vs, g_fs, 1).count == 1, "respects the limit");
    check(bo3_recipes_predict("lit", vertex_shader("0:29"), g_fs, 1).count == 1, "unknown inputs get a default layout");

    // Unknown families borrow from the closest name, by whole words.
    bo3_recipes_learn("lit_glass", drawn(vs, MTLPixelFormatRGB10A2Unorm, 32), &new_state);
    p = bo3_recipes_predict("lit_glass_blue", vs, g_fs, 1);
    check(p.count == 1 && ((MTLRenderPipelineDescriptor *)p[0]).colorAttachments[1].pixelFormat == MTLPixelFormatRGB10A2Unorm, "closest relative");
    check(!bo3_recipes_known("lit_glass_blue"), "a borrowed state does not count as drawn");
    check(bo3_recipes_predict("lithium_x", vs, g_fs, 9).count == 0 && bo3_recipes_predict("sky", vs, g_fs, 9).count == 0 &&
          bo3_recipes_predict("", vs, g_fs, 9).count == 0 && bo3_recipes_predict("_", vs, g_fs, 9).count == 0, "no relative");

    const std::string saved = bo3_recipes_save();
    NSArray *before = bo3_recipes_predict("lit", vs, g_fs, 9);
    forget();
    bo3_recipes_add_saved(saved);
    check(lines_of(bo3_recipes_save()) == lines_of(saved) && lines_of(saved).size() == 5, "saves and loads");
    NSArray *after = bo3_recipes_predict("lit", vs, g_fs, 9);
    check(after.count == before.count, "same predictions after loading");
    for (NSUInteger i = 0; i < after.count; i++) check(same(before[i], after[i]), "same order after loading");

    for (uint32_t i = 1; i <= 20; i++) bo3_recipes_learn("busy", drawn(vs, MTLPixelFormatRGBA8Unorm, 32 + 16 * i), &new_state);
    for (uint32_t i = 1; i <= 20; i++) {
        MTLRenderPipelineDescriptor *d = drawn(vs, MTLPixelFormatRGBA8Unorm, 32);
        d.colorAttachments[1].writeMask = i % 16;
        d.colorAttachments[1].blendingEnabled = i < 16; // 20 different states
        bo3_recipes_learn("busy", d, &new_state);
    }
    check(g_states["busy"].size() == kMaxPerKey && g_layouts.begin()->second.size() == kMaxPerKey, "memory per family is limited");
    for (uint32_t i = 0; i < kMaxPerKey; i++) check(g_states["busy"][i].numbers.back() == (20 - i) % 16, "to the newest ones");
}

// Lines that are cut off, edited or random must be ignored or yield usable descriptors, never crash.
static void test_malformed() {
    forget();
    for (const char *text : {"", "\n\n", "S", "S : ", "S : lit", "S 1 0 0 : lit", "S 1 0 0 0 9 70 0 1 0 0 1 0 0 15 : lit",
                             "S 1 0 0 0 0 70 0 1 0 0 1 0 0 : lit", "S 1 0 0 x : lit", "S 1 0 0 0", "L : 0:31", "L 1 : 0:31",
                             "L 1 0 31 0 30 : 0:31", "L 1 0 31 0 99 99 16 1 1 : 0:31", "L 99 0 31 0 30 30 16 1 1 : 0:31",
                             "L 0 30 16 1 1 : none", "L 4000000000 0 31 0 30 : 0:31", "X 1 2 3 : lit",
                             // Well-formed, but Metal would abort: samples, depth, stencil and colour formats...
                             "S 3 0 0 0 : lit", "S 1 0 255 255 : lit", "S 1 0 252 260 : lit", "S 1 0 252 252 : lit",
                             "S 1 0 0 0 0 54321 0 1 0 0 1 0 0 15 : lit", "S 1 0 0 0 0 252 0 1 0 0 1 0 0 15 : lit",
                             // ...vertex format, stride, step function and step rate.
                             "L 1 0 200 0 30 30 16 1 1 : 0:31", "L 1 0 0 0 30 30 16 1 1 : 0:31", "L 1 0 31 0 30 30 0 1 1 : 0:31",
                             "L 1 0 31 0 30 30 16 9 1 : 0:31", "L 1 0 31 0 30 30 16 1 0 : 0:31", "L 1 0 31 0 30 30 16 0 1 : 0:31"}) {
        add_text(text, false);
        check(g_states.empty() && g_layouts.empty(), text);
    }

    id<MTLFunction> vs = vertex_shader("0:31,1:39");
    const std::string good = kBuiltin;
    std::mt19937 rng(7);
    const std::string bytes = "0123456789 :\nSL-x";
    size_t accepted = 0;
    for (int round = 0; round < 300; round++) {
        std::string text = good;
        for (int n = 1 + (int)(rng() % 60); n > 0; n--) {
            const size_t at = rng() % text.size();
            switch (rng() % 3) {
                case 0: text[at] = bytes[rng() % bytes.size()]; break;
                case 1: text.erase(at, 1 + rng() % 9); break;
                default: text.insert(at, 1, bytes[rng() % bytes.size()]);
            }
        }
        forget();
        bo3_recipes_add_saved(text);
        for (const auto &e : Table(g_states)) accepted += bo3_recipes_predict(e.first, vs, g_fs, 9).count;
    }
    check(accepted > 1000, "intact lines of a damaged text still count");
}

void run_recipes() {
    @autoreleasepool {
        g_dev = MTLCreateSystemDefaultDevice();
        NSError *err = nil;
        id<MTLLibrary> lib = [g_dev newLibraryWithSource:
            @"#include <metal_stdlib>\nusing namespace metal;\nstruct Out { float4 a [[color(0)]]; float4 b [[color(1)]];"
             "float4 c [[color(2)]]; float4 d [[color(3)]]; };\nfragment Out f() { return {1, 1, 1, 1}; }" options:nil error:&err];
        g_fs = [lib newFunctionWithName:@"f"];
        check(g_fs != nil, "fixture");
        test_names();
        test_builtin();
        test_learning();
        test_malformed();
        puts("recipes: names, learning, saving and malformed input passed");
    }
}
