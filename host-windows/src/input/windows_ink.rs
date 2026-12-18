//! Windows Ink pen injection (`InjectSyntheticPointerInput`) and `SendInput` shortcuts.

use std::mem::size_of;

use thiserror::Error;
use windows::Win32::Foundation::POINT;
use windows::Win32::UI::Controls::{
    CreateSyntheticPointerDevice, DestroySyntheticPointerDevice, HSYNTHETICPOINTERDEVICE,
    POINTER_FEEDBACK_INDIRECT, POINTER_TYPE_INFO, POINTER_TYPE_INFO_0,
};
use windows::Win32::UI::Input::KeyboardAndMouse::{
    SendInput, INPUT, INPUT_0, INPUT_KEYBOARD, INPUT_MOUSE, KEYBDINPUT, KEYEVENTF_KEYUP,
    KEYEVENTF_UNICODE, MOUSEEVENTF_ABSOLUTE, MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP,
    MOUSEEVENTF_MOVE, MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP, MOUSEEVENTF_VIRTUALDESK,
    MOUSEEVENTF_WHEEL, MOUSEINPUT, VIRTUAL_KEY, VK_CONTROL, VK_E, VK_MENU, VK_SHIFT, VK_Y, VK_Z,
};
use windows::Win32::UI::Input::Pointer::{
    InjectSyntheticPointerInput, POINTER_FLAG_DOWN, POINTER_FLAG_INCONTACT, POINTER_FLAG_INRANGE,
    POINTER_FLAG_UP, POINTER_FLAG_UPDATE, POINTER_INFO, POINTER_PEN_INFO,
};
use windows::Win32::UI::WindowsAndMessaging::{
    GetSystemMetrics, PEN_FLAG_BARREL, PEN_FLAG_ERASER, PEN_FLAG_INVERTED, PEN_MASK_PRESSURE,
    PEN_MASK_ROTATION, PEN_MASK_TILT_X, PEN_MASK_TILT_Y, PT_PEN, SM_CXVIRTUALSCREEN,
    SM_CYVIRTUALSCREEN, SM_XVIRTUALSCREEN, SM_YVIRTUALSCREEN,
};

use crate::protocol::{ActionEvent, ActionKind, MouseEvent, MouseKind, PenEvent};

/// Monitor bounding rectangle in Windows virtual desktop coordinates.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MonitorRect {
    pub left: i32,
    pub top: i32,
    pub width: i32,
    pub height: i32,
}

impl MonitorRect {
    /// Maps normalized `(0..=65535, 0..=65535)` pen coordinates to desktop pixels.
    #[must_use]
    pub fn map_normalized(self, x_norm: u16, y_norm: u16) -> (i32, i32) {
        let max_x = i64::from((self.width - 1).max(0));
        let max_y = i64::from((self.height - 1).max(0));
        let px = self.left + ((i64::from(x_norm) * max_x) / 65_535) as i32;
        let py = self.top + ((i64::from(y_norm) * max_y) / 65_535) as i32;
        (px, py)
    }
}

/// Configurable host action bound to Apple Pencil Pro Squeeze or Double-Tap.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PencilButtonMapping {
    RightClick,
    Undo,
    EraserKey,
    None,
}

/// Errors returned by the Windows Ink injector.
#[derive(Debug, Error)]
pub enum InputError {
    #[error("failed to create Windows Ink synthetic pen device: {0}")]
    CreateDevice(windows::core::Error),

    #[error("failed to inject Windows Ink pen input: {0}")]
    InjectPen(windows::core::Error),
}

/// Stateful Windows Ink synthetic pen injector.
pub struct WindowsInkInjector {
    device: HSYNTHETICPOINTERDEVICE,
    was_in_range: bool,
    was_in_contact: bool,
    last_pos: (i32, i32),
}

impl WindowsInkInjector {
    /// Creates a new Windows Ink `PT_PEN` synthetic pointer device.
    pub fn new() -> Result<Self, InputError> {
        // SAFETY: Win32 API call with valid enum constants; returned handle is destroyed in Drop.
        let device = unsafe { CreateSyntheticPointerDevice(PT_PEN, 1, POINTER_FEEDBACK_INDIRECT) }
            .map_err(InputError::CreateDevice)?;
        Ok(Self {
            device,
            was_in_range: false,
            was_in_contact: false,
            last_pos: (0, 0),
        })
    }

    /// Injects a [`PenEvent`] mapped onto `monitor`.
    pub fn inject_pen(&mut self, event: PenEvent, monitor: MonitorRect) -> Result<(), InputError> {
        let in_range = (event.flags & PenEvent::FLAG_IN_RANGE) != 0;
        let in_contact = (event.flags & PenEvent::FLAG_IN_CONTACT) != 0;
        let pos = monitor.map_normalized(event.x_norm, event.y_norm);
        self.last_pos = pos;

        // If pen leaves range directly from contact, emit UP first so apps close the stroke cleanly.
        if !in_range && self.was_in_contact {
            self.send_pen_frame(pos, event, POINTER_FLAG_INRANGE | POINTER_FLAG_UP)?;
            self.was_in_contact = false;
        }

        let pointer_flags = match (self.was_in_contact, in_contact, in_range) {
            (false, true, _) => POINTER_FLAG_INRANGE | POINTER_FLAG_INCONTACT | POINTER_FLAG_DOWN,
            (true, true, _) => POINTER_FLAG_INRANGE | POINTER_FLAG_INCONTACT | POINTER_FLAG_UPDATE,
            (true, false, true) => POINTER_FLAG_INRANGE | POINTER_FLAG_UP,
            (false, false, true) => POINTER_FLAG_INRANGE | POINTER_FLAG_UPDATE,
            (_, false, false) => {
                if !self.was_in_range {
                    return Ok(());
                }
                POINTER_FLAG_UPDATE
            }
        };

        self.send_pen_frame(pos, event, pointer_flags)?;
        self.was_in_range = in_range || in_contact;
        self.was_in_contact = in_contact;
        Ok(())
    }

    /// Cleanly releases any active pen stroke (e.g. when USB disconnects mid-stroke).
    pub fn reset(&mut self) {
        if self.was_in_contact {
            let dummy = PenEvent {
                seq: 0,
                timestamp_us: 0,
                flags: 0,
                x_norm: 0,
                y_norm: 0,
                pressure: 0,
                tilt_x: 0,
                tilt_y: 0,
                twist: 0,
            };
            let _ =
                self.send_pen_frame(self.last_pos, dummy, POINTER_FLAG_INRANGE | POINTER_FLAG_UP);
            let _ = self.send_pen_frame(self.last_pos, dummy, POINTER_FLAG_UPDATE);
        } else if self.was_in_range {
            let dummy = PenEvent {
                seq: 0,
                timestamp_us: 0,
                flags: 0,
                x_norm: 0,
                y_norm: 0,
                pressure: 0,
                tilt_x: 0,
                tilt_y: 0,
                twist: 0,
            };
            let _ = self.send_pen_frame(self.last_pos, dummy, POINTER_FLAG_UPDATE);
        }
        self.was_in_contact = false;
        self.was_in_range = false;
    }

    fn send_pen_frame(
        &self,
        pos: (i32, i32),
        event: PenEvent,
        pointer_flags: windows::Win32::UI::Input::Pointer::POINTER_FLAGS,
    ) -> Result<(), InputError> {
        let mut pen_flags = 0u32;
        if (event.flags & PenEvent::FLAG_BARREL) != 0 {
            pen_flags |= PEN_FLAG_BARREL;
        }
        if (event.flags & PenEvent::FLAG_ERASER) != 0 {
            pen_flags |= PEN_FLAG_ERASER;
        }
        if (event.flags & PenEvent::FLAG_INVERTED) != 0 {
            pen_flags |= PEN_FLAG_INVERTED;
        }

        let pen_info = POINTER_PEN_INFO {
            pointerInfo: POINTER_INFO {
                pointerType: PT_PEN,
                pointerId: 1,
                pointerFlags: pointer_flags,
                ptPixelLocation: POINT { x: pos.0, y: pos.1 },
                ..Default::default()
            },
            penFlags: pen_flags,
            penMask: PEN_MASK_PRESSURE | PEN_MASK_TILT_X | PEN_MASK_TILT_Y | PEN_MASK_ROTATION,
            pressure: u32::from(event.pressure.min(1024)),
            rotation: u32::from(event.twist % 360),
            tiltX: i32::from(event.tilt_x.clamp(-90, 90)),
            tiltY: i32::from(event.tilt_y.clamp(-90, 90)),
        };

        let info = POINTER_TYPE_INFO {
            r#type: PT_PEN,
            Anonymous: POINTER_TYPE_INFO_0 { penInfo: pen_info },
        };

        // SAFETY: `self.device` is a valid synthetic pen handle and `info` has initialized `penInfo`.
        unsafe { InjectSyntheticPointerInput(self.device, &[info]) }.map_err(InputError::InjectPen)
    }
}

impl Drop for WindowsInkInjector {
    fn drop(&mut self) {
        self.reset();
        // SAFETY: Destroys the handle created in `new`.
        unsafe {
            DestroySyntheticPointerDevice(self.device);
        }
    }
}

/// Executes an [`ActionEvent`] via Win32 `SendInput`.
pub fn inject_action(
    event: ActionEvent,
    squeeze_mapping: PencilButtonMapping,
    double_tap_mapping: PencilButtonMapping,
) {
    match event.kind {
        ActionKind::Squeeze => execute_button_mapping(squeeze_mapping),
        ActionKind::DoubleTap => execute_button_mapping(double_tap_mapping),
        ActionKind::KeyDown => send_key_state(event.modifiers, VIRTUAL_KEY(event.vk_code), false),
        ActionKind::KeyUp => send_key_state(event.modifiers, VIRTUAL_KEY(event.vk_code), true),
        ActionKind::KeyTap => send_combo(event.modifiers, VIRTUAL_KEY(event.vk_code)),
        ActionKind::RightClick => send_right_click(),
        ActionKind::Undo => send_combo(ActionEvent::MOD_CTRL, VK_Z),
        ActionKind::Redo => send_combo(ActionEvent::MOD_CTRL, VK_Y),
        ActionKind::UnicodeChar => send_unicode_char(event.vk_code),
    }
}

fn execute_button_mapping(mapping: PencilButtonMapping) {
    match mapping {
        PencilButtonMapping::RightClick => send_right_click(),
        PencilButtonMapping::Undo => send_combo(ActionEvent::MOD_CTRL, VK_Z),
        PencilButtonMapping::EraserKey => send_combo(0, VK_E),
        PencilButtonMapping::None => {}
    }
}

fn make_key_input(vk: VIRTUAL_KEY, key_up: bool) -> INPUT {
    INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 {
            ki: KEYBDINPUT {
                wVk: vk,
                dwFlags: if key_up {
                    KEYEVENTF_KEYUP
                } else {
                    Default::default()
                },
                ..Default::default()
            },
        },
    }
}

fn send_key_state(modifiers: u8, vk: VIRTUAL_KEY, key_up: bool) {
    let mut seq = Vec::with_capacity(4);
    if key_up {
        if vk.0 != 0 {
            seq.push(make_key_input(vk, true));
        }
        if (modifiers & ActionEvent::MOD_ALT) != 0 {
            seq.push(make_key_input(VK_MENU, true));
        }
        if (modifiers & ActionEvent::MOD_SHIFT) != 0 {
            seq.push(make_key_input(VK_SHIFT, true));
        }
        if (modifiers & ActionEvent::MOD_CTRL) != 0 {
            seq.push(make_key_input(VK_CONTROL, true));
        }
    } else {
        if (modifiers & ActionEvent::MOD_CTRL) != 0 {
            seq.push(make_key_input(VK_CONTROL, false));
        }
        if (modifiers & ActionEvent::MOD_SHIFT) != 0 {
            seq.push(make_key_input(VK_SHIFT, false));
        }
        if (modifiers & ActionEvent::MOD_ALT) != 0 {
            seq.push(make_key_input(VK_MENU, false));
        }
        if vk.0 != 0 {
            seq.push(make_key_input(vk, false));
        }
    }

    if !seq.is_empty() {
        // SAFETY: Standard Win32 SendInput with valid INPUT struct slice.
        unsafe {
            let _ = SendInput(&seq, size_of::<INPUT>() as i32);
        }
    }
}

fn send_combo(modifiers: u8, vk: VIRTUAL_KEY) {
    let mut seq = Vec::with_capacity(8);
    if (modifiers & ActionEvent::MOD_CTRL) != 0 {
        seq.push(make_key_input(VK_CONTROL, false));
    }
    if (modifiers & ActionEvent::MOD_SHIFT) != 0 {
        seq.push(make_key_input(VK_SHIFT, false));
    }
    if (modifiers & ActionEvent::MOD_ALT) != 0 {
        seq.push(make_key_input(VK_MENU, false));
    }

    seq.push(make_key_input(vk, false));
    seq.push(make_key_input(vk, true));

    if (modifiers & ActionEvent::MOD_ALT) != 0 {
        seq.push(make_key_input(VK_MENU, true));
    }
    if (modifiers & ActionEvent::MOD_SHIFT) != 0 {
        seq.push(make_key_input(VK_SHIFT, true));
    }
    if (modifiers & ActionEvent::MOD_CTRL) != 0 {
        seq.push(make_key_input(VK_CONTROL, true));
    }

    // SAFETY: Standard Win32 SendInput with valid INPUT struct slice.
    unsafe {
        let _ = SendInput(&seq, size_of::<INPUT>() as i32);
    }
}

fn send_unicode_char(utf16_unit: u16) {
    if utf16_unit == 0 {
        return;
    }
    let inputs = [
        INPUT {
            r#type: INPUT_KEYBOARD,
            Anonymous: INPUT_0 {
                ki: KEYBDINPUT {
                    wVk: VIRTUAL_KEY(0),
                    wScan: utf16_unit,
                    dwFlags: KEYEVENTF_UNICODE,
                    ..Default::default()
                },
            },
        },
        INPUT {
            r#type: INPUT_KEYBOARD,
            Anonymous: INPUT_0 {
                ki: KEYBDINPUT {
                    wVk: VIRTUAL_KEY(0),
                    wScan: utf16_unit,
                    dwFlags: KEYEVENTF_UNICODE | KEYEVENTF_KEYUP,
                    ..Default::default()
                },
            },
        },
    ];
    // SAFETY: Standard Win32 SendInput with valid keyboard INPUT structs.
    unsafe {
        let _ = SendInput(&inputs, size_of::<INPUT>() as i32);
    }
}

/// Injects a direct touch-to-mouse or scroll [`MouseEvent`] mapped onto `monitor`.
pub fn inject_mouse(event: MouseEvent, monitor: MonitorRect) {
    let (px, py) = monitor.map_normalized(event.x_norm, event.y_norm);
    let (abs_x, abs_y) = desktop_pixel_to_virtual_abs(px, py);
    let move_flags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK;

    let make_mouse = |dx: i32, dy: i32, mouse_data: u32, flags| INPUT {
        r#type: INPUT_MOUSE,
        Anonymous: INPUT_0 {
            mi: MOUSEINPUT {
                dx,
                dy,
                mouseData: mouse_data,
                dwFlags: flags,
                ..Default::default()
            },
        },
    };

    let mut inputs = Vec::with_capacity(2);
    match event.kind {
        MouseKind::Move => {
            inputs.push(make_mouse(abs_x, abs_y, 0, move_flags));
        }
        MouseKind::LeftDown => {
            inputs.push(make_mouse(
                abs_x,
                abs_y,
                0,
                move_flags | MOUSEEVENTF_LEFTDOWN,
            ));
        }
        MouseKind::LeftUp => {
            inputs.push(make_mouse(abs_x, abs_y, 0, move_flags | MOUSEEVENTF_LEFTUP));
        }
        MouseKind::RightClick => {
            inputs.push(make_mouse(
                abs_x,
                abs_y,
                0,
                move_flags | MOUSEEVENTF_RIGHTDOWN,
            ));
            inputs.push(make_mouse(
                abs_x,
                abs_y,
                0,
                move_flags | MOUSEEVENTF_RIGHTUP,
            ));
        }
        MouseKind::Wheel => {
            inputs.push(make_mouse(abs_x, abs_y, 0, move_flags));
            inputs.push(make_mouse(
                0,
                0,
                i32::from(event.wheel_delta) as u32,
                MOUSEEVENTF_WHEEL,
            ));
        }
    }

    if !inputs.is_empty() {
        // SAFETY: Standard Win32 SendInput with valid mouse INPUT structs.
        unsafe {
            let _ = SendInput(&inputs, size_of::<INPUT>() as i32);
        }
    }
}

fn desktop_pixel_to_virtual_abs(px: i32, py: i32) -> (i32, i32) {
    // SAFETY: Standard Win32 read-only screen metric queries.
    let (vx, vy, vw, vh) = unsafe {
        (
            GetSystemMetrics(SM_XVIRTUALSCREEN),
            GetSystemMetrics(SM_YVIRTUALSCREEN),
            GetSystemMetrics(SM_CXVIRTUALSCREEN).max(1),
            GetSystemMetrics(SM_CYVIRTUALSCREEN).max(1),
        )
    };
    let abs_x = (((i64::from(px - vx) * 65_535) + i64::from(vw / 2)) / i64::from(vw))
        .clamp(0, 65_535) as i32;
    let abs_y = (((i64::from(py - vy) * 65_535) + i64::from(vh / 2)) / i64::from(vh))
        .clamp(0, 65_535) as i32;
    (abs_x, abs_y)
}

fn send_right_click() {
    let inputs = [
        INPUT {
            r#type: INPUT_MOUSE,
            Anonymous: INPUT_0 {
                mi: MOUSEINPUT {
                    dwFlags: MOUSEEVENTF_RIGHTDOWN,
                    ..Default::default()
                },
            },
        },
        INPUT {
            r#type: INPUT_MOUSE,
            Anonymous: INPUT_0 {
                mi: MOUSEINPUT {
                    dwFlags: MOUSEEVENTF_RIGHTUP,
                    ..Default::default()
                },
            },
        },
    ];
    // SAFETY: Standard Win32 SendInput with valid mouse INPUT structs.
    unsafe {
        let _ = SendInput(&inputs, size_of::<INPUT>() as i32);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn monitor_rect_should_map_corners_accurately() {
        let rect = MonitorRect {
            left: 1920,
            top: 0,
            width: 2560,
            height: 1440,
        };
        assert_eq!(rect.map_normalized(0, 0), (1920, 0));
        assert_eq!(rect.map_normalized(65_535, 65_535), (1920 + 2559, 1439));
    }
}
