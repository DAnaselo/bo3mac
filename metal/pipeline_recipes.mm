// Pipeline recipes: see pipeline_recipes.h.
//
// Text form, one recipe per line, later lines are predicted first:
//   S <samples> <alpha to coverage> <depth format> <stencil format>
//     [<slot> <format> <blend> <src> <dst> <op> <src alpha> <dst alpha> <alpha op> <write mask>]...
//     : <family>...
//   L <attribute count> [<attribute> <format> <offset> <buffer>]...
//     [<buffer> <stride> <step function> <step rate>]... : <vertex inputs>...
// All numbers are Metal enumeration values, as read from a pipeline descriptor.
#include "pipeline_recipes.h"
#include "d3d11_metal.h"
#include "formats.h"
#include <algorithm>
#include <map>
#include <mutex>
#include <sstream>
#include <unordered_map>
#include <vector>

namespace {
using Numbers = std::vector<uint32_t>;
struct Recipe {
    Numbers numbers;
    bool builtin;
};
using Table = std::unordered_map<std::string, std::vector<Recipe>>; // most recently drawn first

constexpr size_t kStateHead = 4, kTargetSize = 10, kMaxTargets = 8;
constexpr size_t kMaxSlots = 31;    // vertex attributes and buffers
constexpr size_t kMaxPerKey = 16;   // the most seen in real sessions is 6
constexpr size_t kMaxRelated = 2;

// no_destroy: prewarm workers may still be predicting while exit() runs static destructors.
[[clang::no_destroy]] std::mutex g_mtx;
[[clang::no_destroy]] Table g_states;  // by shader family
[[clang::no_destroy]] Table g_layouts; // by vertex inputs

const char kBuiltin[] =
#include "pipeline_recipes.inc"
    ;

Numbers read_state(MTLRenderPipelineDescriptor *d) {
    Numbers n = {(uint32_t)d.rasterSampleCount, d.alphaToCoverageEnabled ? 1u : 0u,
                 (uint32_t)d.depthAttachmentPixelFormat, (uint32_t)d.stencilAttachmentPixelFormat};
    for (uint32_t i = 0; i < kMaxTargets; i++) {
        MTLRenderPipelineColorAttachmentDescriptor *c = d.colorAttachments[i];
        if (c.pixelFormat == MTLPixelFormatInvalid) continue;
        n.insert(n.end(), {i, (uint32_t)c.pixelFormat, c.blendingEnabled ? 1u : 0u,
                           (uint32_t)c.sourceRGBBlendFactor, (uint32_t)c.destinationRGBBlendFactor,
                           (uint32_t)c.rgbBlendOperation, (uint32_t)c.sourceAlphaBlendFactor,
                           (uint32_t)c.destinationAlphaBlendFactor, (uint32_t)c.alphaBlendOperation,
                           (uint32_t)c.writeMask});
    }
    return n;
}

void apply_state(const Numbers &n, MTLRenderPipelineDescriptor *d) {
    d.rasterSampleCount = n[0];
    d.alphaToCoverageEnabled = n[1] != 0;
    d.depthAttachmentPixelFormat = (MTLPixelFormat)n[2];
    d.stencilAttachmentPixelFormat = (MTLPixelFormat)n[3];
    for (size_t i = kStateHead; i < n.size(); i += kTargetSize) {
        MTLRenderPipelineColorAttachmentDescriptor *c = d.colorAttachments[n[i]];
        c.pixelFormat = (MTLPixelFormat)n[i + 1];
        c.blendingEnabled = n[i + 2] != 0;
        c.sourceRGBBlendFactor = (MTLBlendFactor)n[i + 3];
        c.destinationRGBBlendFactor = (MTLBlendFactor)n[i + 4];
        c.rgbBlendOperation = (MTLBlendOperation)n[i + 5];
        c.sourceAlphaBlendFactor = (MTLBlendFactor)n[i + 6];
        c.destinationAlphaBlendFactor = (MTLBlendFactor)n[i + 7];
        c.alphaBlendOperation = (MTLBlendOperation)n[i + 8];
        c.writeMask = (MTLColorWriteMask)n[i + 9];
    }
}

// Metal aborts on values it does not know, and recipes may come from a newer macOS than this one.
bool well_formed_state(const Numbers &n) {
    if (n.size() < kStateHead || (n.size() - kStateHead) % kTargetSize ||
        n.size() > kStateHead + kMaxTargets * kTargetSize) return false;
    if (n[0] != 1 && n[0] != 2 && n[0] != 4) return false;
    if (n[2] && n[2] != MTLPixelFormatDepth16Unorm && n[2] != MTLPixelFormatDepth32Float &&
        n[2] != MTLPixelFormatDepth32Float_Stencil8) return false;
    if (n[3] && (n[3] != MTLPixelFormatDepth32Float_Stencil8 || n[3] != n[2])) return false;
    for (size_t i = kStateHead; i < n.size(); i += kTargetSize) {
        if (n[i] >= kMaxTargets || !bo3_mtl_color_bytes_per_pixel((MTLPixelFormat)n[i + 1])) return false;
    }
    return true;
}

Numbers read_layout(MTLVertexDescriptor *v) {
    Numbers n = {0};
    if (!v) return n;
    uint32_t buffers = 0;
    for (uint32_t i = 0; i < kMaxSlots; i++) {
        MTLVertexAttributeDescriptor *a = v.attributes[i];
        if (a.format == MTLVertexFormatInvalid) continue;
        n.insert(n.end(), {i, (uint32_t)a.format, (uint32_t)a.offset, (uint32_t)a.bufferIndex});
        buffers |= 1u << a.bufferIndex;
        n[0]++;
    }
    for (uint32_t i = 0; i < kMaxSlots; i++) {
        if (!(buffers & (1u << i))) continue;
        MTLVertexBufferLayoutDescriptor *l = v.layouts[i];
        n.insert(n.end(), {i, (uint32_t)l.stride, (uint32_t)l.stepFunction, (uint32_t)l.stepRate});
    }
    return n;
}

MTLVertexDescriptor *make_layout(const Numbers &n) {
    if (n[0] == 0) return nil;
    MTLVertexDescriptor *v = [MTLVertexDescriptor new];
    for (size_t i = 0, p = 1; p < n.size(); i++, p += 4) {
        if (i < n[0]) {
            v.attributes[n[p]].format = (MTLVertexFormat)n[p + 1];
            v.attributes[n[p]].offset = n[p + 2];
            v.attributes[n[p]].bufferIndex = n[p + 3];
        } else {
            v.layouts[n[p]].stride = n[p + 1];
            v.layouts[n[p]].stepFunction = (MTLVertexStepFunction)n[p + 2];
            v.layouts[n[p]].stepRate = n[p + 3];
        }
    }
    return v;
}

bool known_vertex_format(uint32_t format) {
    uint32_t last = MTLVertexFormatHalf;
    if (@available(macOS 14.0, *)) last = 55; // MTLVertexFormatFloatRGB9E5
    return format && format <= last;
}

bool well_formed_layout(const Numbers &n) {
    if (n.empty() || (n.size() - 1) % 4 || n.size() > 1 + 8 * kMaxSlots) return false;
    const size_t records = (n.size() - 1) / 4;
    if (n[0] > kMaxSlots || n[0] > records || (n[0] == 0 && records)) return false;
    uint32_t used = 0, described = 0;
    for (size_t i = 0; i < records; i++) {
        const uint32_t *r = &n[1 + i * 4];
        if (r[0] >= kMaxSlots) return false;
        if (i < n[0]) {
            if (r[3] >= kMaxSlots || !known_vertex_format(r[1])) return false;
            used |= 1u << r[3];
        } else {
            if (r[1] == 0 || r[2] > MTLVertexStepFunctionPerInstance || (r[2] == MTLVertexStepFunctionConstant) != (r[3] == 0)) return false;
            described |= 1u << r[0];
        }
    }
    return used == described; // every buffer an attribute reads has a layout
}

// The vertex attributes a function reads, e.g. "0:31,1:29": attribute index and Metal vertex format.
std::string vertex_inputs(id<MTLFunction> vs, Numbers *packed) {
    uint32_t mask = 0;
    MTLVertexFormat formats[31];
    bo3_shader_cache_vs_inputs(vs, &mask, formats);
    std::string key;
    *packed = {0};
    for (uint32_t i = 0; i < kMaxSlots; i++) {
        if (!(mask & (1u << i))) continue;
        key += (key.empty() ? "" : ",") + std::to_string(i) + ":" + std::to_string((uint32_t)formats[i]);
        packed->insert(packed->end(), {i, (uint32_t)formats[i], 0, 30});
        (*packed)[0]++;
    }
    if (key.empty()) return "none";
    packed->insert(packed->end(), {30, 64, (uint32_t)MTLVertexStepFunctionPerVertex, 1});
    return key;
}

// Moves the recipe to the front; returns true if it was not there yet.
bool remember(Table &table, const std::string &key, const Numbers &numbers, bool builtin) {
    std::vector<Recipe> &known = table[key];
    auto it = std::find_if(known.begin(), known.end(), [&](const Recipe &r) { return r.numbers == numbers; });
    if (it != known.end()) {
        std::rotate(known.begin(), it, it + 1);
        return false;
    }
    if (known.size() == kMaxPerKey) known.pop_back();
    known.insert(known.begin(), Recipe{numbers, builtin});
    return true;
}

// States for a family that was never drawn: those its closest relatives have most often, going by the
// name ("gbuffer_lit_scroll" like "gbuffer_lit"). Right for about two families in three.
std::vector<Recipe> related_states(const std::string &family) {
    std::map<Numbers, int> votes;
    for (size_t end = family.rfind('_'); end != std::string::npos && end > 0 && votes.empty(); end = family.rfind('_', end - 1)) {
        const std::string stem = family.substr(0, end);
        for (const auto &[name, states] : g_states) {
            if (name.compare(0, end, stem) != 0 || (name.size() > end && name[end] != '_')) continue;
            for (const Recipe &r : states) votes[r.numbers]++;
        }
    }
    std::vector<Recipe> best;
    for (size_t n = 0; n < kMaxRelated && !votes.empty(); n++) {
        auto top = std::max_element(votes.begin(), votes.end(), [](auto &a, auto &b) { return a.second < b.second; });
        best.push_back({top->first, false});
        votes.erase(top);
    }
    return best;
}

void add_text(const std::string &text, bool builtin) {
    std::istringstream lines(text);
    std::lock_guard<std::mutex> lk(g_mtx);
    for (std::string line; std::getline(lines, line);) {
        const size_t colon = line.find(" : ");
        if (colon == std::string::npos || (line[0] != 'S' && line[0] != 'L')) continue;
        std::istringstream in(line.substr(1, colon - 1)), keys(line.substr(colon + 3));
        Numbers numbers;
        for (uint32_t v; in >> v;) numbers.push_back(v);
        const bool state = line[0] == 'S';
        if (!in.eof() || !(state ? well_formed_state(numbers) : well_formed_layout(numbers))) continue;
        for (std::string key; keys >> key;) remember(state ? g_states : g_layouts, key, numbers, builtin);
    }
}
} // namespace

std::string bo3_shader_family(const std::string &function_name) {
    std::string s = function_name.size() > 8 ? function_name.substr(8) : function_name; // "vs_main_", "fs_main_"
    if (const size_t at = s.find("_hlsl_"); at != std::string::npos) return s.substr(0, at);
    // Others end in "_<8 hex digits>_<8 hex digits>__GEN"
    auto drop = [&](size_t n) { if (s.size() > n) s.resize(s.size() - n); };
    if (s.size() > 5 && s.compare(s.size() - 5, 5, "__GEN") == 0) {
        drop(5);
        for (int i = 0; i < 2 && s.size() > 9 && s[s.size() - 9] == '_' &&
                        s.find_first_not_of("0123456789abcdefABCDEF", s.size() - 8) == std::string::npos; i++) drop(9);
    }
    return s;
}

void bo3_recipes_add_builtin(void) { add_text(kBuiltin, true); }
void bo3_recipes_add_saved(const std::string &text) { add_text(text, false); }

bool bo3_recipes_learn(const std::string &family, MTLRenderPipelineDescriptor *drawn, bool *new_state) {
    Numbers packed;
    const std::string inputs = vertex_inputs(drawn.vertexFunction, &packed);
    const Numbers state = read_state(drawn), layout = read_layout(drawn.vertexDescriptor);
    std::lock_guard<std::mutex> lk(g_mtx);
    *new_state = remember(g_states, family, state, false);
    return remember(g_layouts, inputs, layout, false) || *new_state;
}

bool bo3_recipes_known(const std::string &family) {
    std::lock_guard<std::mutex> lk(g_mtx);
    return g_states.count(family) != 0;
}

NSArray<MTLRenderPipelineDescriptor *> *bo3_recipes_predict(const std::string &family, id<MTLFunction> vs,
                                                            id<MTLFunction> fs, size_t max_count) {
    Numbers packed;
    const std::string inputs = vertex_inputs(vs, &packed);
    std::vector<Recipe> states, layouts;
    {
        std::lock_guard<std::mutex> lk(g_mtx);
        if (auto it = g_states.find(family); it != g_states.end()) states = it->second;
        else states = related_states(family);
        if (auto it = g_layouts.find(inputs); it != g_layouts.end()) layouts = it->second;
    }
    // Unknown inputs: any layout that supplies them. It still compiles the expensive pixel shader.
    if (layouts.empty()) layouts.push_back({packed, false});
    NSMutableArray<MTLRenderPipelineDescriptor *> *out = [NSMutableArray array];
    for (const Recipe &state : states) {
        for (const Recipe &layout : layouts) {
            if (out.count >= max_count) return out;
            MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
            d.vertexFunction = vs;
            d.fragmentFunction = fs;
            d.vertexDescriptor = make_layout(layout.numbers);
            apply_state(state.numbers, d);
            [out addObject:d];
        }
    }
    return out;
}

std::string bo3_recipes_save(void) {
    std::string out;
    std::lock_guard<std::mutex> lk(g_mtx);
    for (const auto &[table, kind] : {std::pair(&g_states, 'S'), std::pair(&g_layouts, 'L')}) {
        for (const auto &[key, recipes] : *table) {
            for (auto r = recipes.rbegin(); r != recipes.rend(); ++r) { // the first one is loaded last
                if (r->builtin) continue;
                out += kind;
                for (uint32_t n : r->numbers) out += " " + std::to_string(n);
                out += " : " + key + "\n";
            }
        }
    }
    return out;
}
