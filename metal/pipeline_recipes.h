#pragma once
// Pipeline recipes: the render states each family of shaders is drawn with.
//
// Metal compiles a pipeline for one exact combination of vertex shader, pixel shader, render state and
// vertex layout, but D3D11 reveals that combination only at the draw, so a new material used to stall
// its first frame. BO3 names shaders after the technique they implement ("gbuffer_lit",
// "effect_simple", ...). A family is nearly always drawn in the same state, and the vertex layout
// follows from the inputs the vertex shader reads. Remembering both lets background workers compile
// the pipelines of a newly loaded material before its first draw. Draws never use a predicted
// pipeline: they build their own as always and find Metal's compiler cache warm. A wrong prediction
// therefore costs background time only.
#import <Metal/Metal.h>
#include <string>

// "fs_main_gbuffer_lit_hlsl_0931d23c_076CCB0E__GEN" -> "gbuffer_lit"
std::string bo3_shader_family(const std::string &function_name);

// Adds recipes in text form (see pipeline_recipes.mm). Malformed lines are ignored. Metal aborts on
// values that never belonged to a working pipeline, so only pass text this module produced.
void bo3_recipes_add_builtin(void);
void bo3_recipes_add_saved(const std::string &text);

// Remembers the state and layout of a pipeline that was just built for a draw. Returns false if both
// were known already. *new_state tells whether the family had not been drawn in this state before.
bool bo3_recipes_learn(const std::string &family, MTLRenderPipelineDescriptor *drawn, bool *new_state);

bool bo3_recipes_known(const std::string &family); // drawn before, in any session

// Descriptors of the pipelines this pair will probably be drawn with, most likely first. A family that
// was never drawn borrows the states of those with the most similar name; without any it is empty.
NSArray<MTLRenderPipelineDescriptor *> *bo3_recipes_predict(const std::string &family, id<MTLFunction> vs,
                                                            id<MTLFunction> fs, size_t max_count);

// Everything learned that is not built in, as text for bo3_recipes_add_saved().
std::string bo3_recipes_save(void);
