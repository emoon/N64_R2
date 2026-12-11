// Reference for what the block RAM wrappers store: one flat little-endian bit array.
// A port that is `width` bits wide sees word `addr` as bits [addr*width, (addr+1)*width).
#pragma once

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <random>
#include <vector>

class RamModel {
public:
    explicit RamModel(uint64_t bits) : bits_(bits, 0) {}

    uint64_t read(uint64_t addr, unsigned width) const {
        uint64_t value = 0;
        for (unsigned i = 0; i < width; i++)
            value |= uint64_t(bits_.at(addr * width + i)) << i;
        return value;
    }

    void write(uint64_t addr, unsigned width, uint64_t data) {
        for (unsigned i = 0; i < width; i++)
            bits_.at(addr * width + i) = (data >> i) & 1;
    }

private:
    std::vector<uint8_t> bits_;
};

// Half-open bit range [lo, hi) of the flat array.
struct BitRange {
    uint64_t lo, hi;
    bool overlaps(const BitRange& other) const { return lo < other.hi && other.lo < hi; }
};

inline uint64_t mask_bits(unsigned width) {
    return width >= 64 ? ~uint64_t(0) : (uint64_t(1) << width) - 1;
}

// The bits of a word that the byte enables `be` let through.
inline uint64_t byte_mask(unsigned be) {
    uint64_t mask = 0;
    for (unsigned k = 0; k < 8; k++) mask |= ((be >> k) & 1) ? uint64_t(0xff) << (8 * k) : 0;
    return mask;
}

struct Rng {
    std::mt19937_64 gen{0x4e3634};
    uint64_t bits(unsigned width) { return gen() & mask_bits(width); }
    bool chance(unsigned percent) { return gen() % 100 < percent; }
};

#define TB_CHECK(cond, ...)                                  \
    do {                                                     \
        if (!(cond)) {                                       \
            std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
            std::fprintf(stderr, __VA_ARGS__);               \
            std::fprintf(stderr, "\n");                      \
            std::exit(1);                                    \
        }                                                    \
    } while (0)
