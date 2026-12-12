// What the loader needs to know about a cartridge image: its byte order, region and CIC chip. No
// hardware access, so tb/tb_rom_format.cpp can test it on the build machine.
#ifndef ROM_FORMAT_H
#define ROM_FORMAT_H

#include <stddef.h>
#include <stdint.h>
#include <string.h>

enum { kRomHeaderBytes = 0x1000, kCountryOffset = 0x3E };
enum { kRegionNtsc = 0, kRegionPal = 1, kRegionMpal = 2 };

// The first four bytes of a ROM are 80 37 12 40 in the byte order the console reads.
typedef enum { ROM_Z64, ROM_V64, ROM_N64, ROM_UNKNOWN } rom_order;

static inline rom_order rom_detect_order(const uint8_t *head) {
    static const uint8_t kMagic[3][4] = {{0x80, 0x37, 0x12, 0x40},   // .z64
                                         {0x37, 0x80, 0x40, 0x12},   // .v64: 16 bit words swapped
                                         {0x40, 0x12, 0x37, 0x80}};  // .n64: 32 bit words swapped
    for (int order = ROM_Z64; order <= ROM_N64; ++order)
        if (memcmp(head, kMagic[order], 4) == 0) return (rom_order)order;
    return ROM_UNKNOWN;
}

// Rewrites `size` bytes (a multiple of 4) in place as .z64.
static inline void rom_to_z64(uint8_t *data, size_t size, rom_order order) {
    for (size_t i = 0; i + 3 < size; i += 4) {
        uint8_t *w = data + i;
        uint8_t t;
        if (order == ROM_V64) {
            t = w[0], w[0] = w[1], w[1] = t;
            t = w[2], w[2] = w[3], w[3] = t;
        } else if (order == ROM_N64) {
            t = w[0], w[0] = w[3], w[3] = t;
            t = w[1], w[1] = w[2], w[2] = t;
        }
    }
}

// The header's country code, in .z64 order, as the region the core's SYS register takes.
static inline unsigned rom_region(const uint8_t *z64) {
    const uint8_t country = z64[kCountryOffset];
    if (country == 'B') return kRegionMpal;
    return country != 0 && strchr("DFHILPSUWXY", country) != NULL ? kRegionPal : kRegionNtsc;
}

static inline uint32_t rom_crc32(const uint8_t *data, size_t size) {
    uint32_t crc = 0xFFFFFFFFu;
    for (size_t i = 0; i < size; ++i) {
        crc ^= data[i];
        for (int bit = 0; bit < 8; ++bit) crc = (crc >> 1) ^ (0xEDB88320u & (0u - (crc & 1u)));
    }
    return ~crc;
}

// The core's CICTYPE codes (PIF.vhd); a PAL game has the 7xxx chip that goes with the 6xxx one.
enum { kCicUnknown = -1 };

// The CIC that goes with a boot code of this CRC-32 in a game of this region, or kCicUnknown. The CRC
// values are from memory of the emulators' tables and have not been checked against a ROM yet.
static inline int cic_for_boot_crc(uint32_t crc, unsigned region) {
    static const struct {
        uint32_t crc;
        int ntsc, pal;
    } kBootCode[] = {
        {0x6170A4A1u, 0, 3},  // 6101 / 7102
        {0x90BB6CB5u, 1, 2},  // 6102 / 7101
        {0x0B050EE0u, 4, 5},  // 6103 / 7103
        {0x98BC2C86u, 6, 7},  // 6105 / 7105
        {0xACC8580Au, 8, 9},  // 6106 / 7106
    };
    for (size_t i = 0; i < sizeof kBootCode / sizeof kBootCode[0]; ++i)
        if (kBootCode[i].crc == crc) return region == kRegionNtsc ? kBootCode[i].ntsc : kBootCode[i].pal;
    return kCicUnknown;
}

// The boot code is bytes 0x40 to 0xFFF of the image.
enum { kBootCodeOffset = 0x40 };

// The CIC of a game (.z64 order) from its boot code and region, or kCicUnknown.
static inline int rom_cic(const uint8_t *z64, size_t size) {
    if (size < kRomHeaderBytes) return kCicUnknown;
    return cic_for_boot_crc(rom_crc32(z64 + kBootCodeOffset, kRomHeaderBytes - kBootCodeOffset), rom_region(z64));
}

// SYS register (rtl/r2/r2_n64_pkg.sv): cartridge present, expansion pak fitted, four pads, no saves.
static inline uint32_t sys_word(unsigned cic, unsigned region) {
    return (1u << 12) | (1u << 6) | (cic << 2) | region;
}

#endif
