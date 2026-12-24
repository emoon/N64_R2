use core::sync::atomic::{AtomicU8, AtomicUsize, Ordering};

const UNK: u8 = 0;
const NONE: u8 = 1;
const EMUX: u8 = 2;
const ISV: u8 = 3;
const SC64: u8 = 4;

static BACK: AtomicU8 = AtomicU8::new(UNK);

fn backend() -> u8 {
    match BACK.load(Ordering::Relaxed) {
        UNK => {}
        b => return b,
    }
    let b = if crate::emux::emux_log_supported() {
        EMUX
    } else if crate::isviewer::detect() {
        ISV
    } else if crate::sc64::detect() {
        SC64
    } else {
        NONE
    };
    BACK.store(b, Ordering::Relaxed);
    b
}

// Placed at 3.0 MiB .. 3.5 MiB so it fits inside 4 MiB Jumper Pak RAM AND 8 MiB N64_R2 RAM.
// On Replay 2, read back with: /root/rdram_log_dump 0x00300000
const RDRAM_LOG_BASE: usize = 0xFFFF_FFFF_A030_0000;
const RDRAM_LOG_MAGIC: u32 = 0x4E36_4C47; // "N6LG"
const RDRAM_LOG_CAP: usize = 512 * 1024 - 8;
static RDRAM_LOG_POS: AtomicUsize = AtomicUsize::new(0);

fn rdram_log_out(s: &str) {
    let bytes = s.as_bytes();
    let pos = RDRAM_LOG_POS.fetch_add(bytes.len(), Ordering::Relaxed);
    unsafe {
        if pos == 0 {
            (RDRAM_LOG_BASE as *mut u32).write_volatile(RDRAM_LOG_MAGIC);
        }
        let dst = (RDRAM_LOG_BASE + 8) as *mut u8;
        let max_n = RDRAM_LOG_CAP.saturating_sub(pos).min(bytes.len());
        for i in 0..max_n {
            dst.add(pos + i).write_volatile(bytes[i]);
        }
        ((RDRAM_LOG_BASE + 4) as *mut u32).write_volatile((pos + max_n) as u32);
    }
}

pub fn text_out(s: &str) {
    rdram_log_out(s);
    match backend() {
        EMUX => {
            let _ = crate::emux::text_out(s);
        }
        ISV => crate::isviewer::text_out(s),
        SC64 => crate::sc64::text_out(s),
        _ => {}
    }
}
