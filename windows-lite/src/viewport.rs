//! Visibility checks for our standard, Unicode, word-wrapped Win32 EDIT controls.
//! No screenshots, accessibility services, content from other windows or persistent telemetry.
use crate::receipts::{BATCH, Body, Evidence, Lines, Rect, clear_of, same_pixel};
use std::{
    mem::{size_of, zeroed},
    ptr::null_mut,
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
};
use winapi::{
    shared::windef::{HWND, POINT, RECT},
    um::{
        dwmapi::{DWMWA_CLOAKED, DwmGetWindowAttribute},
        winuser::*,
    },
};

use windows_sys::Win32::System::{
    Power::{
        DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS, POWERBROADCAST_SETTING,
        PowerSettingRegisterNotification, PowerSettingUnregisterNotification,
    },
    RemoteDesktop::*,
    SystemServices::GUID_SESSION_DISPLAY_STATUS,
};
// Unknown, off and dim are all ineligible. A display transition also restarts dwell.
static DISPLAY: AtomicU64 = AtomicU64::new(0);
unsafe extern "system" fn display_event(
    _: *const std::ffi::c_void,
    kind: u32,
    setting: *const std::ffi::c_void,
) -> u32 {
    // This is a registered OS callback, NOT a pointer supplied to a window message.
    let on = unsafe {
        kind == PBT_POWERSETTINGCHANGE as u32 && !setting.is_null() && {
            let s = setting.cast::<POWERBROADCAST_SETTING>();
            (*s).DataLength == 4
                && std::ptr::read_unaligned(std::ptr::addr_of!((*s).Data).cast::<u32>()) == 1
        }
    };
    let _ = DISPLAY.fetch_update(Ordering::AcqRel, Ordering::Acquire, |v| {
        Some((v | 1).wrapping_add(1) | u64::from(on))
    });
    0
}
pub fn display() -> u64 {
    DISPLAY.load(Ordering::Acquire)
}
const TIMER: usize = 0x53722;
pub struct Notifications {
    main: HWND,
    clock: HWND,
    power: *mut std::ffi::c_void,
}
impl Notifications {
    pub fn start(main: HWND, clock: HWND) -> Option<Self> {
        unsafe {
            let mut recipient = DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS {
                Callback: Some(display_event),
                Context: null_mut(),
            };
            let mut power = null_mut();
            if WTSRegisterSessionNotification(main.cast(), NOTIFY_FOR_THIS_SESSION) == 0 {
                return None;
            }
            if PowerSettingRegisterNotification(
                &GUID_SESSION_DISPLAY_STATUS,
                windows_sys::Win32::UI::WindowsAndMessaging::DEVICE_NOTIFY_CALLBACK,
                (&mut recipient as *mut DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS).cast(),
                &mut power,
            ) != 0
            {
                WTSUnRegisterSessionNotification(main.cast());
                return None;
            }
            let registered = Self { main, clock, power };
            (SetTimer(clock, TIMER, 200, None) != 0).then_some(registered)
        }
    }
}
impl Drop for Notifications {
    fn drop(&mut self) {
        unsafe {
            KillTimer(self.clock, TIMER);
            PowerSettingUnregisterNotification(self.power as isize);
            WTSUnRegisterSessionNotification(self.main.cast());
        }
    }
}

// Only the UI thread passes a stack RECT to EM_GETRECT. The worker asks the UI for
// two packed scalar replies; a hung UI or destroyed HWND cannot leave a dangling pointer.
const FORMAT_POINT: u32 = WM_APP + 0x534;
pub const WATCH_ID: usize = 0x53721;
pub fn timer(
    handle: &nwg::ControlHandle,
    tick: impl Fn() + 'static,
) -> Result<nwg::RawEventHandler, nwg::NwgError> {
    nwg::bind_raw_event_handler(handle, WATCH_ID, move |_, msg, id, _| {
        if msg == WM_TIMER && id == TIMER {
            tick();
            Some(0)
        } else {
            None
        }
    })
}
pub fn watch(
    handle: &nwg::ControlHandle,
    epoch: Arc<AtomicU64>,
    content: Option<Arc<AtomicU64>>,
    child: Option<HWND>,
) -> Result<nwg::RawEventHandler, nwg::NwgError> {
    nwg::bind_raw_event_handler(handle, WATCH_ID, move |_, msg, which, _| {
        if msg == FORMAT_POINT
            && let Some(edit) = child
        {
            return Some(unsafe {
                let mut r: RECT = zeroed();
                SendMessageW(edit, EM_GETRECT.into(), 0, (&mut r as *mut RECT) as isize);
                let (x, y) = if which == 0 {
                    (r.left, r.top)
                } else {
                    (r.right, r.bottom)
                };
                if !(0..=32766).contains(&x) || !(0..=32766).contains(&y) {
                    -1
                } else {
                    ((y << 16) | x) as isize
                }
            });
        }
        let em = u16::try_from(msg).ok();
        if let Some(rev) = &content
            && (matches!(
                msg,
                WM_SETTEXT | WM_CLEAR | WM_PASTE | WM_CUT | WM_UNDO | WM_CHAR
            ) || matches!(em, Some(EM_REPLACESEL | EM_UNDO | EM_FMTLINES)))
        {
            rev.fetch_add(1, Ordering::AcqRel);
            epoch.fetch_add(1, Ordering::AcqRel);
        }
        if matches!(
            msg,
            WM_ACTIVATE
                | WM_ACTIVATEAPP
                | WM_SHOWWINDOW
                | WM_WINDOWPOSCHANGING
                | WM_SIZE
                | WM_DPICHANGED
                | WM_STYLECHANGING
                | WM_SETFONT
                | WM_ENABLE
                | WM_VSCROLL
                | WM_HSCROLL
                | WM_MOUSEWHEEL
                | WM_MOUSEHWHEEL
                | WM_KEYDOWN
                | WM_LBUTTONDOWN
                | WM_CAPTURECHANGED
                | WM_ENTERSIZEMOVE
                | WM_ENTERMENULOOP
                | WM_DESTROY
                | WM_POWERBROADCAST
                | WM_WTSSESSION_CHANGE
                | WM_SETTEXT
                | WM_SETREDRAW
                | WM_DISPLAYCHANGE
                | WM_WINDOWPOSCHANGED
        ) || matches!(
            em,
            Some(
                EM_LINESCROLL
                    | EM_SCROLL
                    | EM_SCROLLCARET
                    | EM_SETRECT
                    | EM_SETRECTNP
                    | EM_SETMARGINS
                    | EM_SETSEL
            )
        ) {
            epoch.fetch_add(1, Ordering::AcqRel);
        }
        None
    })
}
fn rect(r: RECT) -> Rect {
    Rect {
        left: r.left,
        top: r.top,
        right: r.right,
        bottom: r.bottom,
    }
}
fn unpack(v: usize) -> Option<(i32, i32)> {
    ((v as u32) != u32::MAX).then_some((v as u16 as i16 as i32, (v >> 16) as u16 as i16 as i32))
}
fn send(w: HWND, msg: impl Into<u32>, wp: usize, lp: isize) -> Option<usize> {
    unsafe {
        let mut out = 0;
        (SendMessageTimeoutW(
            w,
            msg.into(),
            wp,
            lp,
            SMTO_BLOCK | SMTO_ABORTIFHUNG | SMTO_ERRORONEXIT,
            40,
            &mut out,
        ) != 0)
            .then_some(out)
    }
}
fn hit(w: HWND, p: (i32, i32)) -> Option<usize> {
    let (x, y) = p;
    if !(0..32767).contains(&x) || !(0..32767).contains(&y) {
        return None;
    }
    let v = send(w, EM_CHARFROMPOS, 0, ((y << 16) | x) as isize)?;
    ((v as u32) != u32::MAX).then_some(v & 0xffff)
}
fn screen(w: HWND, r: Rect) -> Option<Rect> {
    unsafe {
        let mut a = POINT {
            x: r.left,
            y: r.top,
        };
        let mut b = POINT {
            x: r.right,
            y: r.bottom,
        };
        (ClientToScreen(w, &mut a) != 0 && ClientToScreen(w, &mut b) != 0).then_some(Rect {
            left: a.x,
            top: a.y,
            right: b.x,
            bottom: b.y,
        })
    }
}
fn client(w: HWND) -> Option<Rect> {
    unsafe {
        let mut r = zeroed();
        (GetClientRect(w, &mut r) != 0).then_some(rect(r))
    }
}
fn cloaked(w: HWND) -> Option<bool> {
    unsafe {
        let mut value = 0u32;
        (DwmGetWindowAttribute(w, DWMWA_CLOAKED, (&mut value as *mut u32).cast(), 4) == 0)
            .then_some(value != 0)
    }
}
fn active_desktop(w: HWND) -> bool {
    unsafe {
        let mut pid = 0;
        let tid = GetWindowThreadProcessId(w, &mut pid);
        if tid == 0 || pid != std::process::id() {
            return false;
        }
        let mut receives = 0i32;
        let mut len = 0;
        if GetUserObjectInformationW(
            GetThreadDesktop(tid) as _,
            UOI_IO as i32,
            (&mut receives as *mut i32).cast(),
            4,
            &mut len,
        ) == 0
            || len != 4
            || receives == 0
        {
            return false;
        }
        let mut buf = null_mut();
        let mut bytes = 0;
        if WTSQuerySessionInformationW(
            WTS_CURRENT_SERVER_HANDLE,
            WTS_CURRENT_SESSION,
            WTSConnectState,
            &mut buf,
            &mut bytes,
        ) == 0
            || buf.is_null()
        {
            return false;
        }
        let active = bytes == 4 && std::ptr::read_unaligned(buf.cast::<i32>()) == WTSActive;
        WTSFreeMemory(buf.cast());
        let mut info: GUITHREADINFO = zeroed();
        info.cbSize = size_of::<GUITHREADINFO>() as u32;
        active
            && GetGUIThreadInfo(tid, &mut info) != 0
            && info.hwndActive == w
            && info.hwndCapture.is_null()
            && (info.flags
                & (GUI_INMENUMODE | GUI_INMOVESIZE | GUI_POPUPMENUMODE | GUI_SYSTEMMENUMODE))
                == 0
    }
}
// WindowFromPoint alone skips disabled/transparent/static controls. Veto every
// intersecting visible covering rectangle, including thin overlays between sample points.
fn clear_above(target: HWND, parent: HWND, area: Rect) -> bool {
    unsafe {
        let mut w = GetTopWindow(parent);
        for _ in 0..256 {
            if w == target {
                return true;
            }
            if w.is_null() || IsWindow(w) == 0 {
                return false;
            }
            if IsWindowVisible(w) != 0 && IsIconic(w) == 0 {
                let mut r = zeroed();
                let bounds = (GetWindowRect(w, &mut r) != 0).then_some(rect(r));
                if !(clear_of(area, [bounds]) || parent.is_null() && cloaked(w) == Some(true)) {
                    return false;
                }
            }
            w = GetWindow(w, GW_HWNDNEXT);
        }
        false
    }
}
#[derive(Clone, Copy)]
pub struct Surface {
    pub owner: usize,
    pub top: usize,
    pub edit: usize,
}
impl Surface {
    pub fn foreground(self) -> bool {
        unsafe { GetForegroundWindow() as usize == self.top }
    }
    fn frame(self) -> Option<(Rect, Rect)> {
        unsafe {
            let (owner, w, edit) = (self.owner as HWND, self.top as HWND, self.edit as HWND);
            if display() & 1 == 0
                || !self.foreground()
                || GetAncestor(edit, GA_PARENT) != w
                || IsWindowVisible(owner) == 0
                || IsIconic(owner) != 0
                || IsIconic(w) != 0
                || IsWindowVisible(edit) == 0
                || IsWindowEnabled(w) == 0
                || IsWindowEnabled(edit) == 0
                || cloaked(w) != Some(false)
                || !active_desktop(w)
                || GetUpdateRect(edit, null_mut(), 0) != 0
            {
                return None;
            }
            let style = GetWindowLongW(edit, GWL_STYLE) as u32;
            if IsWindowUnicode(edit) == 0
                || style & ES_MULTILINE == 0
                || style & (WS_HSCROLL | ES_AUTOHSCROLL) != 0
            {
                return None;
            }
            let (left, top) = unpack(send(w, FORMAT_POINT, 0, 0)?)?;
            let (right, bottom) = unpack(send(w, FORMAT_POINT, 1, 0)?)?;
            let format = Rect {
                left,
                top,
                right,
                bottom,
            };
            if !client(edit)?.contains(format) {
                return None;
            }
            let area = screen(edit, format)?;
            if !screen(w, client(w)?)?.contains(area) {
                return None;
            }
            let native = RECT {
                left: area.left,
                top: area.top,
                right: area.right,
                bottom: area.bottom,
            };
            let mon = MonitorFromRect(&native, MONITOR_DEFAULTTONULL);
            let mut info: MONITORINFO = zeroed();
            info.cbSize = size_of::<MONITORINFO>() as u32;
            if mon.is_null()
                || GetMonitorInfoW(mon, &mut info) == 0
                || !rect(info.rcMonitor).contains(area)
                || !clear_above(w, null_mut(), area)
                || !clear_above(edit, w, area)
            {
                return None;
            }
            for (x, y) in [
                (area.left, area.top),
                (area.right - 1, area.top),
                (area.left, area.bottom - 1),
                (area.right - 1, area.bottom - 1),
                ((area.left + area.right) / 2, (area.top + area.bottom) / 2),
            ] {
                let mut p = POINT { x, y };
                let physical = (LogicalToPhysicalPointForPerMonitorDPI(edit, &mut p) != 0)
                    .then_some((p.x, p.y));
                if !same_pixel((x, y), physical)
                    || WindowFromPhysicalPoint(p) != edit
                    || WindowFromPoint(POINT { x, y }) != edit
                {
                    return None;
                }
            }
            Some((area, format))
        }
    }
    pub fn sample(self, len: usize, spans: &[Body]) -> Option<Evidence> {
        if spans.is_empty() || len >= u16::MAX as usize {
            return None;
        }
        let (screen, format) = self.frame()?;
        let w = self.edit as HWND;
        if send(w, WM_GETTEXTLENGTH, 0, 0)? != len {
            return None;
        }
        let first_line = send(w, EM_GETFIRSTVISIBLELINE, 0, 0)?;
        let lower = send(w, EM_LINEINDEX, first_line, 0)?;
        let upper = hit(w, (format.right - 1, format.bottom - 1))?;
        let pos = |n| unpack(send(w, EM_POSFROMCHAR, n, 0)?);
        let mut bodies = Vec::new();
        for b in spans
            .iter()
            .filter(|b| lower <= b.start && b.end <= upper && b.end + 2 < len)
        {
            let first = pos(b.start)?;
            let end = pos(b.end)?;
            let next = pos(b.end + 2)?;
            if first.1 < format.top || end.1 >= format.bottom || next.1 > format.bottom {
                continue;
            }
            let first_hit = hit(w, first)?;
            let end_hit = hit(w, end)?;
            let evidence = Lines {
                first,
                end,
                next,
                first_hit,
                end_hit,
            };
            if evidence.complete(b, format) {
                bodies.push((b.clone(), evidence));
                if bodies.len() == BATCH {
                    break;
                }
            }
        }
        (!bodies.is_empty() && self.frame() == Some((screen, format))).then_some(Evidence {
            edit: self.edit,
            screen,
            format,
            first_line,
            bodies,
        })
    }
}
