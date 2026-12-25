use crate::cop0;
use crate::memory_map::MemoryMap;
use crate::println;
use crate::IPL3_TV_TYPE;

pub mod ai;
pub mod cpu_fpu_cache;
pub mod pi;
pub mod rsp_rdp;
pub mod si_pif;
pub mod vi;

#[inline(always)]
pub unsafe fn mmio_rd(addr: u32) -> u32 {
    unsafe { (MemoryMap::addr32_to_usize(addr) as *const u32).read_volatile() }
}

#[inline(always)]
pub unsafe fn mmio_wr(addr: u32, val: u32) {
    unsafe { (MemoryMap::addr32_to_usize(addr) as *mut u32).write_volatile(val) }
}

#[inline(always)]
pub fn c0_count() -> u32 {
    cop0::count()
}

#[inline(always)]
pub fn mi_intr() -> u32 {
    unsafe { mmio_rd(0xA430_0008) }
}

pub fn spin_ticks(ticks: u32) {
    let start = c0_count();
    while c0_count().wrapping_sub(start) < ticks {}
}

#[inline]
pub fn crc32_step(mut crc: u32, byte: u8) -> u32 {
    crc ^= byte as u32;
    for _ in 0..8 {
        let mask = (crc & 1).wrapping_neg();
        crc = (crc >> 1) ^ (0xEDB8_8320 & mask);
    }
    crc
}

pub fn crc32(data: &[u8]) -> u32 {
    let mut crc = 0xFFFF_FFFFu32;
    for &b in data {
        crc = crc32_step(crc, b);
    }
    !crc
}

pub fn run_all() {
    let mi_ver = unsafe { mmio_rd(0xA430_0004) };
    let tv = unsafe { IPL3_TV_TYPE };
    println!("=== N64_R2_HWTEST v1 ===");
    println!(
        "SYS: mem={} tv={} mi_ver={:#010x} prid={:#010x} config={:#010x}",
        MemoryMap::memory_size(),
        tv,
        mi_ver,
        cop0::previd(),
        cop0::config(),
    );

    rsp_rdp::test_rdp_nosync_env();
    vi::run();
    ai::run();
    pi::run();
    si_pif::run_safe();
    cpu_fpu_cache::run();
    rsp_rdp::run();

    // Flush on-screen console before tail probes that may wedge broken RTL FSMs or CPU pipelines.
    crate::render_console();

    // Tail tests that may wedge broken RTL FSMs or real silicon (kept last after all safe logs flush)
    println!("--- TAIL_HAZARD_TESTS ---");
    si_pif::run_tail_no_pak_read();
    si_pif::run_tail_pak_probes();
    cpu_fpu_cache::run_tail_tlb_duplicate_ts();
    cpu_fpu_cache::run_tail_invalid_cop1_fmt();

    // Emit DONE before the unmapped bus probe: 0xA490_0000 hangs both unfixed memorymux.vhd
    // and real N64 silicon, so r2_test_runner must see the DONE marker before the bus freezes.
    println!("=== N64_R2_HWTEST DONE ===");
    crate::render_console();
    vi::run_tail_unmapped_bus();
}
