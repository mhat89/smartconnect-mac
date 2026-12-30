//! Input packets from the phone (svc 202 `touchDataChannel`) -> synthetic Mac input.
//!
//! The phone sends small binary little-endian packets (layout in
//! `docs/protocol/phone-as-display.md`): touch 128 B, mouse 48 B, keyboard 32 B,
//! pen 56 B. `Translator` turns them into pointer/key actions (tap = left click,
//! drag past a threshold = left drag, hold >= 600 ms = right click, two fingers =
//! scroll), and `InputState` executes those actions with CGEvents posted to the
//! session event tap. Posting synthetic events needs Accessibility permission for
//! this app (the same grant Cross Control uses); `trusted()` reports it.

use std::ffi::{c_int, c_void};
use std::ptr;

// ---------------------------------------------------------------------------------------------
// macOS FFI (CoreGraphics / ApplicationServices, linked from build.rs)

#[repr(C)]
#[derive(Clone, Copy)]
struct CGPoint {
    x: f64,
    y: f64,
}

#[repr(C)]
#[derive(Clone, Copy)]
struct CGSize {
    width: f64,
    height: f64,
}

#[repr(C)]
#[derive(Clone, Copy)]
struct CGRect {
    origin: CGPoint,
    size: CGSize,
}

unsafe extern "C" {
    fn CGMainDisplayID() -> u32;
    fn CGGetActiveDisplayList(max_displays: u32, displays: *mut u32, count: *mut u32) -> c_int;
    fn CGDisplayBounds(display: u32) -> CGRect;
    fn CGEventCreateMouseEvent(source: *const c_void, kind: u32, point: CGPoint, button: u32) -> *mut c_void;
    fn CGEventCreateKeyboardEvent(source: *const c_void, keycode: u16, down: bool) -> *mut c_void;
    fn CGEventCreateScrollWheelEvent(source: *const c_void, unit: u32, wheel_count: u32, ...) -> *mut c_void;
    fn CGEventSetFlags(event: *mut c_void, flags: u64);
    fn CGEventPost(tap_location: u32, event: *mut c_void);
    fn CFRelease(value: *const c_void);
    fn AXIsProcessTrusted() -> bool;
}

/// CGEventType values (CGEventTypes.h).
const EV_LEFT_DOWN: u32 = 1;
const EV_LEFT_UP: u32 = 2;
const EV_RIGHT_DOWN: u32 = 3;
const EV_RIGHT_UP: u32 = 4;
const EV_MOUSE_MOVED: u32 = 5;
const EV_LEFT_DRAGGED: u32 = 6;
const EV_RIGHT_DRAGGED: u32 = 7;
/// kCGSessionEventTap.
const TAP_SESSION: u32 = 1;
/// CGMouseButton.
const BTN_LEFT: u32 = 0;
const BTN_RIGHT: u32 = 1;
const BTN_MIDDLE: u32 = 2;
/// CGEventFlags for the modifiers.
const FLAG_SHIFT: u64 = 1 << 17;
const FLAG_CONTROL: u64 = 1 << 18;
const FLAG_ALT: u64 = 1 << 19;
const FLAG_CMD: u64 = 1 << 20;

/// The display's bounds in global (points) coordinates, for `display_index`
/// (0 = main display, matching the AVFoundation capture-screen index).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub w: f64,
    pub h: f64,
}

pub fn target_rect(display_index: u32) -> Rect {
    unsafe {
        let main = CGMainDisplayID();
        let pick = |id: u32| {
            let b = CGDisplayBounds(id);
            Rect { x: b.origin.x, y: b.origin.y, w: b.size.width, h: b.size.height }
        };
        if display_index == 0 {
            return pick(main);
        }
        let mut displays = [0u32; 16];
        let mut count: u32 = 0;
        if CGGetActiveDisplayList(16, displays.as_mut_ptr(), &mut count) == 0 && display_index < count {
            return pick(displays[display_index as usize]);
        }
        pick(main)
    }
}

pub fn trusted() -> bool {
    unsafe { AXIsProcessTrusted() }
}

/// Number of active displays (the capture-screen indexes run 0..count).
pub fn display_count() -> u32 {
    unsafe {
        let mut count: u32 = 0;
        CGGetActiveDisplayList(0, ptr::null_mut(), &mut count);
        count
    }
}

/// Bounds of the display with this CG display ID, if currently active.
pub fn display_bounds_for_id(id: u32) -> Option<Rect> {
    unsafe {
        let mut displays = [0u32; 16];
        let mut count: u32 = 0;
        if CGGetActiveDisplayList(16, displays.as_mut_ptr(), &mut count) != 0 {
            return None;
        }
        if !displays[..count as usize].contains(&id) {
            return None;
        }
        let b = CGDisplayBounds(id);
        Some(Rect { x: b.origin.x, y: b.origin.y, w: b.size.width, h: b.size.height })
    }
}

/// Index of the display with this CG display ID, if currently active.
pub fn display_index_for_id(id: u32) -> Option<u32> {
    unsafe {
        let mut displays = [0u32; 16];
        let mut count: u32 = 0;
        if CGGetActiveDisplayList(16, displays.as_mut_ptr(), &mut count) != 0 {
            return None;
        }
        displays[..count as usize].iter().position(|d| *d == id).map(|i| i as u32)
    }
}

// ---------------------------------------------------------------------------------------------
// Packet decoding

#[derive(Debug, Clone, PartialEq)]
pub struct TouchPoint {
    pub x: i32,
    pub y: i32,
    pub flags: u16,
    pub id: u16,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Packet {
    Touch { x: i32, y: i32, res_x: i32, res_y: i32, flags: u16, time_ms: i32, points: Vec<TouchPoint> },
    Mouse { dx: f32, dy: f32, wheel: f32, flags: i32 },
    Key { android_code: i32, flags: i32 },
    Pen { x: i32, y: i32, res_x: i32, res_y: i32, flags: u16 },
}

fn i32_at(b: &[u8], off: usize) -> Option<i32> {
    b.get(off..off + 4).map(|s| i32::from_le_bytes(s.try_into().unwrap()))
}
fn u16_at(b: &[u8], off: usize) -> Option<u16> {
    b.get(off..off + 2).map(|s| u16::from_le_bytes(s.try_into().unwrap()))
}
fn f32_at(b: &[u8], off: usize) -> Option<f32> {
    b.get(off..off + 4).map(|s| f32::from_le_bytes(s.try_into().unwrap()))
}

pub fn decode(b: &[u8]) -> Option<Packet> {
    let ty = i32_at(b, 0)?;
    Some(match ty {
        0 => {
            let count = i32_at(b, 32).unwrap_or(0).clamp(0, 7) as usize;
            let mut points = Vec::new();
            for n in 0..count {
                let o = 36 + 12 * n;
                let (Some(x), Some(y), Some(flags), Some(id)) = (i32_at(b, o), i32_at(b, o + 4), u16_at(b, o + 8), u16_at(b, o + 10)) else {
                    break;
                };
                points.push(TouchPoint { x, y, flags, id });
            }
            Packet::Touch {
                x: i32_at(b, 8)?,
                y: i32_at(b, 12)?,
                res_x: i32_at(b, 16)?,
                res_y: i32_at(b, 20)?,
                flags: u16_at(b, 24)?,
                time_ms: i32_at(b, 28)?,
                points,
            }
        }
        1 => Packet::Key { android_code: i32_at(b, 8)?, flags: i32_at(b, 16)? },
        2 => Packet::Mouse { dx: f32_at(b, 8)?, dy: f32_at(b, 12)?, flags: i32_at(b, 24)?, wheel: f32_at(b, 28)? },
        3 => Packet::Pen {
            x: i32_at(b, 8)?,
            y: i32_at(b, 12)?,
            res_x: i32_at(b, 16)?,
            res_y: i32_at(b, 20)?,
            flags: u16_at(b, 24)?,
        },
        _ => return None,
    })
}

// ---------------------------------------------------------------------------------------------
// Translation: packets -> Mac actions

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Action {
    MoveAbs(f64, f64),
    MoveRel(f64, f64),
    Button(u32, bool), // CGMouseButton, down
    Wheel(i32),        // discrete lines, + = up (CG convention)
    FingerScroll(Option<(f64, f64)>),
    MacKey { code: u16, down: bool, flags: u64 },
}

const DRAG_THRESHOLD: f64 = 12.0; // phone px
const LONG_PRESS_MS: i64 = 600;

#[derive(Clone, Copy, Debug, PartialEq)]
enum TouchMode {
    Idle,
    Pending { sx: f64, sy: f64, t0: i64 },
    Drag,
    Scroll { cx: f64, cy: f64 },
}

pub struct Translator {
    target: Rect,
    touch: TouchMode,
    pen_down: bool,
    mods: u64,
}

impl Translator {
    pub fn new(target: Rect) -> Self {
        Self { target, touch: TouchMode::Idle, pen_down: false, mods: 0 }
    }

    fn map(&self, x: i32, y: i32, rx: i32, ry: i32) -> (f64, f64) {
        let fx = if rx > 0 { (x as f64 / rx as f64).clamp(0.0, 1.0) } else { 0.5 };
        let fy = if ry > 0 { (y as f64 / ry as f64).clamp(0.0, 1.0) } else { 0.5 };
        (
            self.target.x + (fx * self.target.w).min(self.target.w - 1.0),
            self.target.y + (fy * self.target.h).min(self.target.h - 1.0),
        )
    }

    fn scale(&self, rx: i32) -> f64 {
        if rx > 0 { self.target.w / rx as f64 } else { 1.0 }
    }

    pub fn translate(&mut self, p: &Packet) -> Vec<Action> {
        let mut out = Vec::new();
        match p {
            Packet::Touch { x, y, res_x, res_y, flags, time_ms, points } => {
                let n = points.len().max(1);
                let t = *time_ms as i64;
                let (px, py) = self.map(*x, *y, *res_x, *res_y);
                let centroid = if points.is_empty() {
                    (*x as f64, *y as f64)
                } else {
                    let k = points.len() as f64;
                    (
                        points.iter().map(|p| p.x as f64).sum::<f64>() / k,
                        points.iter().map(|p| p.y as f64).sum::<f64>() / k,
                    )
                };
                match flags {
                    1 => {
                        if self.touch == TouchMode::Drag {
                            out.push(Action::Button(BTN_LEFT, false));
                        }
                        out.push(Action::MoveAbs(px, py));
                        self.touch = if n >= 2 {
                            TouchMode::Scroll { cx: centroid.0, cy: centroid.1 }
                        } else {
                            TouchMode::Pending { sx: *x as f64, sy: *y as f64, t0: t }
                        };
                    }
                    3 => {
                        if n >= 2 {
                            match self.touch {
                                TouchMode::Scroll { cx: lx, cy: ly } => {
                                    let s = self.scale(*res_x);
                                    let (dx, dy) = ((lx - centroid.0) * s, (ly - centroid.1) * s);
                                    if dx != 0.0 || dy != 0.0 {
                                        out.push(Action::FingerScroll(Some((dx, dy))));
                                    }
                                }
                                TouchMode::Drag => out.push(Action::Button(BTN_LEFT, false)),
                                _ => {}
                            }
                            self.touch = TouchMode::Scroll { cx: centroid.0, cy: centroid.1 };
                        } else {
                            match self.touch {
                                TouchMode::Pending { sx, sy, .. } => {
                                    let d = ((*x as f64 - sx).powi(2) + (*y as f64 - sy).powi(2)).sqrt();
                                    if d > DRAG_THRESHOLD {
                                        out.push(Action::Button(BTN_LEFT, true));
                                        out.push(Action::MoveAbs(px, py));
                                        self.touch = TouchMode::Drag;
                                    }
                                }
                                TouchMode::Drag | TouchMode::Idle => out.push(Action::MoveAbs(px, py)),
                                TouchMode::Scroll { .. } => {}
                            }
                        }
                    }
                    5 => {
                        match self.touch {
                            TouchMode::Pending { t0, .. } => {
                                let btn = if t - t0 >= LONG_PRESS_MS { BTN_RIGHT } else { BTN_LEFT };
                                out.push(Action::MoveAbs(px, py));
                                out.push(Action::Button(btn, true));
                                out.push(Action::Button(btn, false));
                            }
                            TouchMode::Drag => {
                                out.push(Action::MoveAbs(px, py));
                                out.push(Action::Button(BTN_LEFT, false));
                            }
                            TouchMode::Scroll { .. } => out.push(Action::FingerScroll(None)),
                            TouchMode::Idle => {}
                        }
                        self.touch = TouchMode::Idle;
                    }
                    _ => {}
                }
            }
            Packet::Pen { x, y, res_x, res_y, flags } => {
                let (px, py) = self.map(*x, *y, *res_x, *res_y);
                match flags {
                    1 => {
                        out.push(Action::MoveAbs(px, py));
                        if !self.pen_down {
                            out.push(Action::Button(BTN_LEFT, true));
                        }
                        self.pen_down = true;
                    }
                    2 | 8 => out.push(Action::MoveAbs(px, py)),
                    4 | 32 => {
                        out.push(Action::MoveAbs(px, py));
                        if self.pen_down {
                            out.push(Action::Button(BTN_LEFT, false));
                        }
                        self.pen_down = false;
                    }
                    _ => {}
                }
            }
            Packet::Mouse { dx, dy, flags, wheel } => {
                if *dx != 0.0 || *dy != 0.0 {
                    out.push(Action::MoveRel(*dx as f64, *dy as f64));
                }
                for (bit, btn, down) in [
                    (2, BTN_LEFT, true),
                    (4, BTN_LEFT, false),
                    (8, BTN_RIGHT, true),
                    (16, BTN_RIGHT, false),
                    (32, BTN_MIDDLE, true),
                    (64, BTN_MIDDLE, false),
                ] {
                    if flags & bit != 0 {
                        out.push(Action::Button(btn, down));
                    }
                }
                if flags & 2048 != 0 && *wheel != 0.0 {
                    let steps = wheel.round() as i32;
                    out.push(Action::Wheel(if steps == 0 { wheel.signum() as i32 } else { steps }));
                }
            }
            Packet::Key { android_code, flags } => {
                if let Some(action) = self.key_action(*android_code, *flags) {
                    out.push(action);
                }
            }
        }
        out
    }

    fn key_action(&mut self, android_code: i32, flags: i32) -> Option<Action> {
        let (code, mask) = android_to_mac(android_code)?;
        if flags & 32768 != 0 {
            // CapsLock-style toggle packet: one tap of the key.
            self.mods ^= mask;
            let f = self.mods;
            self.mods ^= mask;
            return Some(Action::MacKey { code, down: true, flags: f });
        }
        if code == 57 {
            return None; // CapsLock proper travels only as the toggle above
        }
        let down = flags & 2 == 0;
        if mask != 0 && down {
            self.mods |= mask;
        }
        let action = Action::MacKey { code, down, flags: self.mods | mask };
        if mask != 0 && !down {
            self.mods &= !mask;
        }
        Some(action)
    }
}

/// Android keycode -> (Mac virtual keycode, modifier flag mask for modifiers).
fn android_to_mac(code: i32) -> Option<(u16, u64)> {
    const LETTERS: [u16; 26] = [
        0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6,
    ]; // A..Z
    const DIGITS: [u16; 10] = [18, 19, 20, 21, 23, 22, 26, 28, 25, 29]; // 1..9,0
    Some(match code {
        29..=54 => (LETTERS[(code - 29) as usize], 0),
        7..=16 => (DIGITS[(code - 7) as usize], 0),
        62 => (49, 0),   // space
        61 => (48, 0),   // tab
        66 => (36, 0),   // enter/return
        111 => (53, 0),  // escape
        67 => (51, 0),   // backspace (delete)
        112 => (117, 0), // forward delete
        115 => (57, 0),  // caps lock
        19 => (126, 0),  // up
        20 => (125, 0),  // down
        21 => (123, 0),  // left
        22 => (124, 0),  // right
        59 => (56, FLAG_SHIFT),
        60 => (60, FLAG_SHIFT),
        113 => (59, FLAG_CONTROL),
        114 => (62, FLAG_CONTROL),
        57 => (58, FLAG_ALT),
        58 => (61, FLAG_ALT),
        125 => (55, FLAG_CMD),
        126 => (54, FLAG_CMD),
        69 => (27, 0), // -
        70 => (24, 0), // =
        71 => (33, 0), // [
        72 => (30, 0), // ]
        73 => (42, 0), // backslash
        74 => (41, 0), // ;
        75 => (39, 0), // '
        76 => (44, 0), // /
        55 => (43, 0), // ,
        56 => (47, 0), // .
        68 => (50, 0), // `
        131 => (122, 0),
        132 => (120, 0),
        133 => (99, 0),
        134 => (118, 0),
        135 => (96, 0),
        136 => (97, 0),
        137 => (98, 0),
        138 => (100, 0),
        139 => (101, 0),
        140 => (109, 0),
        141 => (103, 0),
        142 => (111, 0),
        _ => return None,
    })
}

// ---------------------------------------------------------------------------------------------
// Execution: actions -> CGEvents

pub struct InputState {
    translator: Translator,
    target: Rect,
    last: (f64, f64),
    left_down: bool,
    right_down: bool,
    middle_down: bool,
    touch_packets: u64,
    other_packets: u64,
    injected: u64,
}

impl InputState {
    pub fn new(display_index: u32) -> Self {
        let target = target_rect(display_index);
        Self {
            translator: Translator::new(target),
            target,
            last: (target.x + target.w / 2.0, target.y + target.h / 2.0),
            left_down: false,
            right_down: false,
            middle_down: false,
            touch_packets: 0,
            other_packets: 0,
            injected: 0,
        }
    }

    pub fn target(&self) -> Rect {
        self.target
    }

    pub fn counters(&self) -> (u64, u64, u64) {
        (self.touch_packets, self.other_packets, self.injected)
    }

    /// One raw SCTP payload from the phone's data channel.
    pub fn handle(&mut self, b: &[u8]) {
        if b.first() == Some(&3) && b.windows(16).any(|w| w == b"touchDataChannel") {
            return; // DCEP DATA_CHANNEL_OPEN, not input
        }
        let Some(packet) = decode(b) else { return };
        match packet {
            Packet::Touch { .. } => self.touch_packets += 1,
            _ => self.other_packets += 1,
        }
        let actions = self.translator.translate(&packet);
        for action in actions {
            self.injected += 1;
            self.execute(action);
        }
    }

    fn execute(&mut self, action: Action) {
            match action {
                Action::MoveAbs(x, y) => {
                    self.last = (x, y);
                    let kind = if self.left_down {
                        EV_LEFT_DRAGGED
                    } else if self.right_down {
                        EV_RIGHT_DRAGGED
                    } else {
                        EV_MOUSE_MOVED
                    };
                    post_mouse(kind, CGPoint { x, y }, BTN_LEFT);
                }
                Action::MoveRel(dx, dy) => {
                    let x = (self.last.0 + dx).clamp(self.target.x, self.target.x + self.target.w - 1.0);
                    let y = (self.last.1 + dy).clamp(self.target.y, self.target.y + self.target.h - 1.0);
                    self.last = (x, y);
                    let kind = if self.left_down {
                        EV_LEFT_DRAGGED
                    } else if self.right_down {
                        EV_RIGHT_DRAGGED
                    } else {
                        EV_MOUSE_MOVED
                    };
                    post_mouse(kind, CGPoint { x, y }, BTN_LEFT);
                }
                Action::Button(btn, down) => {
                    let (kind, point_btn) = match (btn, down) {
                        (BTN_LEFT, true) => (EV_LEFT_DOWN, BTN_LEFT),
                        (BTN_LEFT, false) => (EV_LEFT_UP, BTN_LEFT),
                        (BTN_RIGHT, true) => (EV_RIGHT_DOWN, BTN_RIGHT),
                        (BTN_RIGHT, false) => (EV_RIGHT_UP, BTN_RIGHT),
                        (_, true) => (3 + 2, BTN_MIDDLE), // placeholder replaced below
                        (_, false) => (4 + 2, BTN_MIDDLE),
                    };
                    // Middle button kinds are left+2 in the enum layout only for
                    // left/right; CGEventType has no middle kinds, so middle
                    // clicks ride the left kinds with the middle button number.
                    let kind = if btn == BTN_MIDDLE {
                        if down { EV_LEFT_DOWN } else { EV_LEFT_UP }
                    } else {
                        kind
                    };
                    match btn {
                        BTN_LEFT => self.left_down = down,
                        BTN_RIGHT => self.right_down = down,
                        _ => self.middle_down = down,
                    }
                    let _ = self.middle_down;
                    post_mouse(kind, CGPoint { x: self.last.0, y: self.last.1 }, point_btn);
                }
                Action::Wheel(steps) => post_wheel(1, steps, 0),
                Action::FingerScroll(Some((dx, dy))) => {
                    post_wheel(0, -(dy.round() as i32), -(dx.round() as i32));
                }
                Action::FingerScroll(None) => {}
                Action::MacKey { code, down, flags } => post_key(code, down, flags),
            }
    }
}

fn post_mouse(kind: u32, point: CGPoint, button: u32) {
    unsafe {
        let ev = CGEventCreateMouseEvent(ptr::null(), kind, point, button);
        if !ev.is_null() {
            CGEventPost(TAP_SESSION, ev);
            CFRelease(ev);
        }
    }
}

fn post_key(code: u16, down: bool, flags: u64) {
    unsafe {
        let ev = CGEventCreateKeyboardEvent(ptr::null(), code, down);
        if !ev.is_null() {
            if flags != 0 {
                CGEventSetFlags(ev, flags);
            }
            CGEventPost(TAP_SESSION, ev);
            CFRelease(ev);
        }
    }
}

/// `unit`: 0 = pixels, 1 = lines. The variadic tail is (delta_axis1, delta_axis2).
fn post_wheel(unit: u32, axis1: i32, axis2: i32) {
    unsafe {
        let ev = if axis2 == 0 {
            CGEventCreateScrollWheelEvent(ptr::null(), unit, 1, axis1)
        } else {
            CGEventCreateScrollWheelEvent(ptr::null(), unit, 2, axis1, axis2)
        };
        if !ev.is_null() {
            CGEventPost(TAP_SESSION, ev);
            CFRelease(ev);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn touch(x: i32, y: i32, flags: u16, t: i32, pts: &[(i32, i32)]) -> Vec<u8> {
        let mut b = vec![0u8; 128];
        b[0..4].copy_from_slice(&0i32.to_le_bytes());
        b[8..12].copy_from_slice(&x.to_le_bytes());
        b[12..16].copy_from_slice(&y.to_le_bytes());
        b[16..20].copy_from_slice(&1000i32.to_le_bytes());
        b[20..24].copy_from_slice(&500i32.to_le_bytes());
        b[24..26].copy_from_slice(&flags.to_le_bytes());
        b[28..32].copy_from_slice(&t.to_le_bytes());
        b[32..36].copy_from_slice(&(pts.len() as i32).to_le_bytes());
        for (n, (px, py)) in pts.iter().enumerate() {
            let o = 36 + 12 * n;
            b[o..o + 4].copy_from_slice(&px.to_le_bytes());
            b[o + 4..o + 8].copy_from_slice(&py.to_le_bytes());
            b[o + 8..o + 10].copy_from_slice(&3u16.to_le_bytes());
        }
        b
    }

    fn tr() -> Translator {
        Translator::new(Rect { x: 0.0, y: 0.0, w: 1000.0, h: 500.0 })
    }

    #[test]
    fn tap_is_left_click_at_mapped_point() {
        let mut t = tr();
        let down = decode(&touch(500, 250, 1, 100, &[(500, 250)])).unwrap();
        assert_eq!(t.translate(&down), vec![Action::MoveAbs(500.0, 250.0)]);
        let up = decode(&touch(500, 250, 5, 200, &[(500, 250)])).unwrap();
        assert_eq!(
            t.translate(&up),
            vec![Action::MoveAbs(500.0, 250.0), Action::Button(BTN_LEFT, true), Action::Button(BTN_LEFT, false)]
        );
    }

    #[test]
    fn long_press_is_right_click() {
        let mut t = tr();
        let _ = t.translate(&decode(&touch(100, 100, 1, 0, &[(100, 100)])).unwrap());
        let up = decode(&touch(100, 100, 5, 700, &[(100, 100)])).unwrap();
        let acts = t.translate(&up);
        assert!(acts.contains(&Action::Button(BTN_RIGHT, true)), "{acts:?}");
    }

    #[test]
    fn move_past_threshold_drags() {
        let mut t = tr();
        let _ = t.translate(&decode(&touch(100, 100, 1, 0, &[(100, 100)])).unwrap());
        let mv = decode(&touch(200, 100, 3, 50, &[(200, 100)])).unwrap();
        assert_eq!(
            t.translate(&mv),
            vec![Action::Button(BTN_LEFT, true), Action::MoveAbs(200.0, 100.0)]
        );
    }

    #[test]
    fn two_fingers_scroll() {
        let mut t = tr();
        let down = decode(&touch(500, 250, 1, 0, &[(400, 250), (600, 250)])).unwrap();
        let _ = t.translate(&down);
        let mv = decode(&touch(500, 240, 3, 50, &[(400, 240), (600, 240)])).unwrap();
        assert_eq!(t.translate(&mv), vec![Action::FingerScroll(Some((0.0, 10.0)))]);
    }
}
