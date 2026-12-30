//! A virtual monitor created for an extend session (see `virtual_display.m`):
//! macOS treats it as a real second display, so the desktop extends onto the
//! phone exactly as if an HDMI dummy plug were attached. Dropped (released)
//! when the session ends.

use std::ffi::c_void;

unsafe extern "C" {
    fn sc_virtual_display_create(width: u32, height: u32, refresh_rate: f64) -> *mut c_void;
    fn sc_virtual_display_id(ptr: *const c_void) -> u32;
    fn sc_release_virtual_display(ptr: *mut c_void);
}

pub struct VirtualDisplay {
    ptr: *mut c_void,
}

impl VirtualDisplay {
    /// Creates a virtual display with one mode (`width`x`height` @ `fps`).
    pub fn create(width: u32, height: u32, fps: u32) -> Option<Self> {
        let ptr = unsafe { sc_virtual_display_create(width, height, fps as f64) };
        if ptr.is_null() {
            None
        } else {
            Some(Self { ptr })
        }
    }

    /// The CG display ID macOS assigned to this virtual display.
    pub fn display_id(&self) -> u32 {
        unsafe { sc_virtual_display_id(self.ptr) }
    }
}

impl Drop for VirtualDisplay {
    fn drop(&mut self) {
        unsafe { sc_release_virtual_display(self.ptr) };
    }
}
