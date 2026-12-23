#pragma once
#include <cstdint>
#include <vector>

std::vector<uint8_t> prewarm_fixture_sampling_ps(float salt);
std::vector<uint8_t> prewarm_fixture_constant_ps(float r, float g, float b);
std::vector<uint8_t> prewarm_fixture_vs();
std::vector<uint8_t> prewarm_fixture_cs();
