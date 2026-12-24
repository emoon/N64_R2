#![no_std]
#![feature(alloc_error_handler)]
#![feature(asm_experimental_arch)]
#![feature(step_trait)]
#![allow(dead_code)]
#![allow(unused_imports)]
#![allow(unused_variables)]
#![no_main]

extern crate alloc;

use core::arch::asm;
use spinning_top::Spinlock;

use crate::cop1::{set_fcsr, FCSR};
use crate::graphics::framebuffer_console::FramebufferConsole;
use crate::graphics::vi::Video;
use crate::memory_map::MemoryMap;
use crate::rsp::spmem::SPMEM;

mod allocator;
mod assembler;
mod cop0;
mod cop1;
mod emux;
mod exception_handler;
mod graphics;
mod hwtests;
mod isviewer;
mod math;
mod memory_map;
mod mi;
mod panic;
mod pi;
mod print;
mod rdp;
mod rsp;
mod sc64;
mod text_out;
mod uncached_memory;

pub static VIDEO: Spinlock<Video> = Spinlock::new(Video::new());
pub static mut IPL3_TV_TYPE: u8 = 0;

#[no_mangle]
unsafe extern "C" fn entrypoint() -> ! {
    unsafe {
        asm!(
            "move $26, $zero",
            "move $27, $zero",
            options(nomem, nostack)
        );
    }

    let memory_size = SPMEM::read(0) as usize;
    let elf_header_offset = ((SPMEM::read(12) >> 16) << 8) as usize;
    unsafe {
        IPL3_TV_TYPE = SPMEM::read_u8(9);
    }
    MemoryMap::init(memory_size, elf_header_offset);

    set_fcsr(
        FCSR::DEFAULT
            .with_flush_denorm_to_zero(true)
            .with_enable_invalid_operation(true),
    );

    mi::clear_interrupt_mask();
    allocator::init_allocator();
    main();

    loop {}
}

fn main() {
    exception_handler::install_exception_handlers();
    emux::xioctl_fast();
    let video_init = VIDEO.lock();
    video_init.init(unsafe { IPL3_TV_TYPE });
    video_init.alloc_framebuffer();
    drop(video_init);

    hwtests::run_all();

    render_console();
    emux::xioctl_exit();
}

pub fn render_console() {
    let Some(video) = VIDEO.try_lock() else {
        return;
    };
    let Some(console) = FramebufferConsole::instance().try_lock() else {
        return;
    };
    {
        let Some(mut backbuffer) = video.framebuffers().backbuffer().try_lock() else {
            return;
        };
        let Some(image) = backbuffer.as_mut() else {
            return;
        };
        console.render(image);
    }
    video.swap_buffers();
}
