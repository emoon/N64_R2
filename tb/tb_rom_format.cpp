// Test of tools/r2_host/rom_format.h: byte order, region, CIC lookup and the SYS word of a ROM image.
#include <cstring>
#include <vector>

#include "../tools/r2_host/rom_format.h"
#include "ram_model.h"

namespace {

const uint8_t kZ64Head[4] = {0x80, 0x37, 0x12, 0x40};

void test_byte_order() {
    const uint8_t v64[4] = {0x37, 0x80, 0x40, 0x12};
    const uint8_t n64[4] = {0x40, 0x12, 0x37, 0x80};
    const uint8_t junk[4] = {1, 2, 3, 4};
    TB_CHECK(rom_detect_order(kZ64Head) == ROM_Z64, "z64 magic");
    TB_CHECK(rom_detect_order(v64) == ROM_V64, "v64 magic");
    TB_CHECK(rom_detect_order(n64) == ROM_N64, "n64 magic");
    TB_CHECK(rom_detect_order(junk) == ROM_UNKNOWN, "no magic");

    // two words, so a swap that spills into the next word shows
    uint8_t a[8] = {0x37, 0x80, 0x40, 0x12, 0x01, 0x02, 0x03, 0x04};
    rom_to_z64(a, sizeof a, ROM_V64);
    const uint8_t want_v[8] = {0x80, 0x37, 0x12, 0x40, 0x02, 0x01, 0x04, 0x03};
    TB_CHECK(memcmp(a, want_v, sizeof a) == 0, "v64 to z64");

    uint8_t b[8] = {0x40, 0x12, 0x37, 0x80, 0x01, 0x02, 0x03, 0x04};
    rom_to_z64(b, sizeof b, ROM_N64);
    const uint8_t want_n[8] = {0x80, 0x37, 0x12, 0x40, 0x04, 0x03, 0x02, 0x01};
    TB_CHECK(memcmp(b, want_n, sizeof b) == 0, "n64 to z64");

    uint8_t c[8] = {1, 2, 3, 4, 5, 6, 7, 8};
    rom_to_z64(c, sizeof c, ROM_Z64);
    const uint8_t want_c[8] = {1, 2, 3, 4, 5, 6, 7, 8};
    TB_CHECK(memcmp(c, want_c, sizeof c) == 0, "z64 stays");
}

unsigned region_of(char country) {
    std::vector<uint8_t> rom(kRomHeaderBytes, 0);
    rom[kCountryOffset] = (uint8_t)country;
    return rom_region(rom.data());
}

void test_region() {
    TB_CHECK(region_of('E') == kRegionNtsc && region_of('J') == kRegionNtsc && region_of('A') == kRegionNtsc, "NTSC countries");
    for (const char* c = "DFHILPSUWXY"; *c != '\0'; ++c) TB_CHECK(region_of(*c) == kRegionPal, "country %c is PAL", *c);
    TB_CHECK(region_of('B') == kRegionMpal, "Brazil is MPAL");
    TB_CHECK(region_of('\0') == kRegionNtsc, "no country code");
}

// The boot code CRCs with the core's CICTYPE code of the NTSC chip and of its PAL counterpart.
const struct {
    uint32_t crc;
    int ntsc, pal;
} kCicRows[] = {
    {0x6170A4A1u, 0, 3},  // 6101 / 7102
    {0x90BB6CB5u, 1, 2},  // 6102 / 7101
    {0x0B050EE0u, 4, 5},  // 6103 / 7103
    {0x98BC2C86u, 6, 7},  // 6105 / 7105
    {0xACC8580Au, 8, 9},  // 6106 / 7106
};

void test_cic_table() {
    for (const auto& row : kCicRows) {
        TB_CHECK(cic_for_boot_crc(row.crc, kRegionNtsc) == row.ntsc, "crc %08x NTSC", row.crc);
        TB_CHECK(cic_for_boot_crc(row.crc, kRegionPal) == row.pal, "crc %08x PAL", row.crc);
        TB_CHECK(cic_for_boot_crc(row.crc, kRegionMpal) == row.pal, "crc %08x MPAL", row.crc);
        TB_CHECK(cic_for_boot_crc(row.crc ^ 1u, kRegionNtsc) == kCicUnknown, "crc %08x with a bit changed", row.crc);
    }
    TB_CHECK(cic_for_boot_crc(0, kRegionNtsc) == kCicUnknown && cic_for_boot_crc(0, kRegionPal) == kCicUnknown, "CRC 0 is no boot code");
}

// The CRC register one zero bit earlier.
uint32_t crc_step_back(uint32_t crc) {
    return (crc & 0x80000000u) != 0u ? ((crc ^ 0xEDB88320u) << 1) | 1u : crc << 1;
}

// Sets the last four bytes of `data` so that rom_crc32 of all of it is `want`.
void force_crc32(uint8_t* data, size_t size, uint32_t want) {
    uint32_t last = ~want;  // the register after the last byte
    for (int bit = 0; bit < 32; ++bit) last = crc_step_back(last);
    const uint32_t word = last ^ ~rom_crc32(data, size - 4);
    for (int i = 0; i < 4; ++i) data[size - 4 + i] = (uint8_t)(word >> (8 * i));
}

// rom_cic takes the CRC of bytes 0x40 to 0xFFF and nothing else. The CRCs in kCicRows below are written out on
// purpose, not read from rom_format.h: the test would compare the table with itself.
void test_cic_crc_range() {
    std::vector<uint8_t> rom(kRomHeaderBytes + 16, 0);
    for (size_t i = 0; i < rom.size(); ++i) rom[i] = (uint8_t)(i * 7 + 3);
    rom[kCountryOffset] = 'E';
    force_crc32(rom.data() + kBootCodeOffset, kRomHeaderBytes - kBootCodeOffset, kCicRows[1].crc);
    TB_CHECK(rom_cic(rom.data(), rom.size()) == kCicRows[1].ntsc, "forged 6102 boot code, NTSC: %d", rom_cic(rom.data(), rom.size()));
    rom[kCountryOffset] = 'P';
    TB_CHECK(rom_cic(rom.data(), rom.size()) == kCicRows[1].pal, "forged 6102 boot code, PAL: %d", rom_cic(rom.data(), rom.size()));
    rom[kCountryOffset] = 'E';

    const size_t outside[] = {0, kBootCodeOffset - 1, kRomHeaderBytes}, inside[] = {kBootCodeOffset, 0x800, kRomHeaderBytes - 1};
    for (size_t at : outside) {
        rom[at] ^= 0x10;
        TB_CHECK(rom_cic(rom.data(), rom.size()) == kCicRows[1].ntsc, "byte 0x%zx is outside the boot code", at);
        rom[at] ^= 0x10;
    }
    for (size_t at : inside) {
        rom[at] ^= 0x10;
        TB_CHECK(rom_cic(rom.data(), rom.size()) == kCicUnknown, "byte 0x%zx is part of the boot code", at);
        rom[at] ^= 0x10;
    }
}

void test_cic_and_sys() {
    TB_CHECK(rom_crc32((const uint8_t*)"123456789", 9) == 0xCBF43926u, "CRC-32 check value");
    std::vector<uint8_t> rom(kRomHeaderBytes, 0);
    TB_CHECK(rom_cic(rom.data(), rom.size()) == kCicUnknown, "unknown boot code");
    TB_CHECK(rom_cic(rom.data(), 100) == kCicUnknown, "too short for a boot code");
    // cartridge present [12], expansion pak [6], cic [5:2], region [1:0]
    TB_CHECK(sys_word(6, kRegionPal) == (0x1000u | 0x40u | 6u << 2 | 1u), "SYS word %08x", sys_word(6, kRegionPal));
}

}  // namespace

int main() {
    test_byte_order();
    test_region();
    test_cic_table();
    test_cic_crc_range();
    test_cic_and_sys();
    return 0;
}
