use crate::wide;
use std::{cell::RefCell, ptr::null_mut};
use windows_sys::Win32::{
    Foundation::*,
    Graphics::{Dwm::*, Gdi::*},
    System::Registry::*,
    UI::{Accessibility::*, Controls::*, WindowsAndMessaging::*},
};

thread_local! {
    pub static VIEW: RefCell<View> = RefCell::new(View::default());
}

pub const LIST: u16 = 100;
pub const REFRESH: u16 = 102;
pub const DELETE: u16 = 103;
pub const MARGIN: i32 = 16;
pub const LIST_TOP: i32 = 68;
pub const ROW_HEIGHT: i32 = 30;
pub const FOOTER: i32 = 58;

#[derive(Default)]
pub struct View {
    pub rows: Vec<Line>,
    pub status: String,
    pub summary: Option<(usize, usize)>,
    pub chosen: usize,
    pub detail: bool,
    pub show_columns: bool,
    pub show_footer: bool,
    pub hovered_button: HWND,
    pub dpi: u32,
    font: HFONT,
    heading: HFONT,
    caption: HFONT,
    brush: HBRUSH,
    theme: Theme,
}

pub struct Line {
    pub path: String,
    pub role: String,
    pub ready: bool,
    pub checked: bool,
}

#[derive(Default)]
struct Theme {
    dark: bool,
    high_contrast: bool,
    surface: u32,
    text: u32,
    quiet: u32,
    edge: u32,
    rule: u32,
    selected: u32,
    button: u32,
    accent: u32,
    accent_text: u32,
}

const fn rgb(r: u32, g: u32, b: u32) -> u32 {
    r | (g << 8) | (b << 16)
}

fn mix(a: u32, b: u32, weight: u32) -> u32 {
    [0, 8, 16].into_iter().fold(0, |color, shift| {
        let blend = (((a >> shift) & 255) * (100 - weight) + ((b >> shift) & 255) * weight) / 100;
        color | (blend << shift)
    })
}

fn is_light(color: u32) -> bool {
    let channel = |shift: u32| {
        let value = f64::from((color >> shift) & 255) / 255.0;
        if value <= 0.04045 {
            value / 12.92
        } else {
            ((value + 0.055) / 1.055).powf(2.4)
        }
    };
    channel(0) * 0.2126 + channel(8) * 0.7152 + channel(16) * 0.0722 > 0.179
}

impl Theme {
    unsafe fn read() -> Self {
        let mut light = 1u32;
        let mut len = 4;
        RegGetValueW(
            HKEY_CURRENT_USER,
            windows_sys::w!("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize"),
            windows_sys::w!("SystemUsesLightTheme"),
            RRF_RT_REG_DWORD,
            null_mut(),
            (&mut light as *mut u32).cast(),
            &mut len,
        );
        let mut hc = HIGHCONTRASTW {
            cbSize: size_of::<HIGHCONTRASTW>() as u32,
            ..Default::default()
        };
        SystemParametersInfoW(
            SPI_GETHIGHCONTRAST,
            hc.cbSize,
            (&mut hc as *mut HIGHCONTRASTW).cast(),
            0,
        );
        if hc.dwFlags & HCF_HIGHCONTRASTON != 0 {
            return Self {
                high_contrast: true,
                surface: GetSysColor(COLOR_WINDOW),
                text: GetSysColor(COLOR_WINDOWTEXT),
                quiet: GetSysColor(COLOR_WINDOWTEXT),
                edge: GetSysColor(COLOR_WINDOWTEXT),
                rule: GetSysColor(COLOR_WINDOWTEXT),
                selected: GetSysColor(COLOR_WINDOW),
                button: GetSysColor(COLOR_BTNFACE),
                accent: GetSysColor(COLOR_HIGHLIGHT),
                accent_text: GetSysColor(COLOR_HIGHLIGHTTEXT),
                ..Default::default()
            };
        }
        let dark = light == 0;
        let (surface, text, quiet) = if dark {
            (rgb(32, 32, 32), rgb(250, 250, 250), rgb(181, 181, 181))
        } else {
            (rgb(249, 249, 249), rgb(24, 24, 24), rgb(92, 92, 92))
        };
        let mut argb = 0;
        let mut opaque = 0;
        let accent = if DwmGetColorizationColor(&mut argb, &mut opaque) >= 0 {
            let native = rgb((argb >> 16) & 255, (argb >> 8) & 255, argb & 255);
            mix(native, text, if dark { 24 } else { 9 })
        } else {
            GetSysColor(COLOR_HIGHLIGHT)
        };
        Self {
            dark,
            high_contrast: false,
            surface,
            text,
            quiet,
            edge: mix(surface, text, 18),
            rule: mix(surface, text, 11),
            selected: mix(surface, text, if dark { 8 } else { 6 }),
            button: mix(surface, text, if dark { 7 } else { 4 }),
            accent,
            accent_text: if is_light(accent) { 0 } else { 0xffffff },
        }
    }
}

pub fn scale(dpi: u32, value: i32) -> i32 {
    (value * dpi as i32 + 48) / 96
}

impl View {
    pub unsafe fn configure(&mut self, hwnd: HWND, dpi: u32) {
        self.dpi = dpi;
        self.theme = Theme::read();
        DeleteObject(self.brush);
        DeleteObject(self.font);
        DeleteObject(self.heading);
        DeleteObject(self.caption);
        self.brush = CreateSolidBrush(self.theme.surface);
        self.font = font(dpi, 12, FW_NORMAL);
        self.heading = font(dpi, 16, FW_BOLD);
        self.caption = font(dpi, 11, FW_NORMAL);
        let dark = i32::from(self.theme.dark);
        let corners = DWMWCP_ROUND;
        let border = if self.theme.high_contrast {
            self.theme.edge
        } else {
            DWMWA_COLOR_DEFAULT
        };
        DwmSetWindowAttribute(
            hwnd,
            DWMWA_USE_IMMERSIVE_DARK_MODE as u32,
            (&dark as *const i32).cast(),
            4,
        );
        DwmSetWindowAttribute(
            hwnd,
            DWMWA_WINDOW_CORNER_PREFERENCE as u32,
            (&corners as *const i32).cast(),
            4,
        );
        DwmSetWindowAttribute(
            hwnd,
            DWMWA_BORDER_COLOR as u32,
            (&border as *const u32).cast(),
            4,
        );
    }

    pub fn font(&self) -> HFONT {
        self.font
    }

    pub unsafe fn control_color(&self, dc: HDC) -> HBRUSH {
        SetTextColor(dc, self.theme.text);
        SetBkColor(dc, self.theme.surface);
        self.brush
    }

    pub unsafe fn frame(&self, dc: HDC, rect: RECT) {
        FillRect(dc, &rect, self.brush);
        let d = |n| scale(self.dpi, n);
        let status = RECT {
            left: d(MARGIN),
            top: d(14),
            right: rect.right - d(MARGIN),
            bottom: d(39),
        };
        let label = if self.detail {
            "項目の詳細"
        } else if self.summary.is_some() {
            "削除待ち"
        } else {
            &self.status
        };
        draw_text(dc, self.heading, label, status, self.theme.text, DT_LEFT);
        if let Some((total, excluded)) = self.summary {
            let count = if excluded == 0 {
                format!("{total} 件")
            } else {
                format!("{total} 件  ·  対象外 {excluded} 件")
            };
            draw_text(dc, self.font, &count, status, self.theme.quiet, DT_RIGHT);
        }
        if self.show_columns {
            let header = RECT {
                left: d(MARGIN),
                top: d(47),
                right: rect.right - d(MARGIN),
                bottom: d(63),
            };
            let (role, path) = self.columns(header);
            draw_text(dc, self.caption, "役割", role, self.theme.quiet, DT_LEFT);
            draw_text(
                dc,
                self.caption,
                "ファイルパス",
                path,
                self.theme.quiet,
                DT_LEFT,
            );
            fill(
                dc,
                RECT {
                    top: d(LIST_TOP - 3),
                    bottom: d(LIST_TOP - 3) + 1,
                    left: status.left,
                    right: status.right,
                },
                self.theme.rule,
            );
        }
        if self.show_footer && (self.show_columns || self.detail) {
            let line = rect.bottom - d(FOOTER);
            fill(
                dc,
                RECT {
                    top: line,
                    bottom: line + 1,
                    left: status.left,
                    right: status.right,
                },
                self.theme.rule,
            );
        }
    }

    fn columns(&self, row: RECT) -> (RECT, RECT) {
        let d = |n| scale(self.dpi, n);
        let path_start = row.left + d(151);
        (
            RECT {
                left: row.left + d(33),
                right: path_start - d(10),
                ..row
            },
            RECT {
                left: path_start,
                right: row.right - d(8),
                ..row
            },
        )
    }

    pub unsafe fn item(&self, item: &DRAWITEMSTRUCT) {
        let dc = item.hDC;
        let rect = item.rcItem;
        let d = |n| scale(self.dpi, n);
        FillRect(dc, &rect, self.brush);
        if item.CtlID == u32::from(LIST) {
            let Some(row) = self.rows.get(item.itemID as usize) else {
                return;
            };
            let selected = item.itemState & ODS_SELECTED != 0;
            let focused = item.itemState & ODS_FOCUS != 0;
            let surface = if selected {
                rounded(
                    dc,
                    RECT {
                        top: rect.top + d(2),
                        bottom: rect.bottom - d(2),
                        ..rect
                    },
                    self.theme.selected,
                    self.theme.selected,
                    d(7),
                );
                self.theme.selected
            } else {
                self.theme.surface
            };
            let y = (rect.top + rect.bottom) / 2;
            if focused {
                let mark = RECT {
                    left: rect.left + d(1),
                    top: y - d(7),
                    right: rect.left + d(3),
                    bottom: y + d(7),
                };
                rounded(dc, mark, self.theme.accent, self.theme.accent, d(2));
            }
            let check = RECT {
                left: rect.left + d(8),
                top: y - d(7),
                right: rect.left + d(23),
                bottom: y + d(8),
            };
            let outline = if row.ready {
                self.theme.quiet
            } else {
                self.theme.edge
            };
            if row.checked {
                rounded(dc, check, self.theme.accent, self.theme.accent, d(4));
                let pen = CreatePen(PS_SOLID, d(2), self.theme.accent_text);
                let original = SelectObject(dc, pen);
                MoveToEx(dc, check.left + d(3), y, null_mut());
                LineTo(dc, check.left + d(6), y + d(3));
                LineTo(dc, check.left + d(12), y - d(3));
                SelectObject(dc, original);
                DeleteObject(pen);
            } else {
                rounded(dc, check, surface, outline, d(4));
                if !row.ready {
                    fill(
                        dc,
                        RECT {
                            left: check.left + d(5),
                            right: check.right - d(5),
                            top: y,
                            bottom: y + d(1),
                        },
                        self.theme.quiet,
                    );
                }
            }
            let (role, path) = self.columns(rect);
            let path_color = if row.ready {
                self.theme.text
            } else {
                self.theme.quiet
            };
            draw_text(dc, self.font, &row.role, role, self.theme.quiet, DT_LEFT);
            draw_text(
                dc,
                self.font,
                &row.path,
                path,
                path_color,
                DT_LEFT | DT_PATH_ELLIPSIS,
            );
        } else {
            let disabled = item.itemState & ODS_DISABLED != 0;
            let primary = item.CtlID == u32::from(DELETE) && !disabled;
            let mut bg = if primary {
                self.theme.accent
            } else if item.CtlID == u32::from(DELETE) || self.theme.high_contrast {
                self.theme.button
            } else {
                self.theme.surface
            };
            if item.itemState & ODS_SELECTED != 0 {
                bg = mix(
                    bg,
                    if primary {
                        self.theme.accent_text
                    } else {
                        self.theme.text
                    },
                    18,
                );
            } else if !disabled && self.hovered_button == item.hwndItem {
                bg = mix(
                    bg,
                    if primary {
                        self.theme.accent_text
                    } else {
                        self.theme.text
                    },
                    8,
                );
            }
            let label = match item.CtlID as u16 {
                REFRESH if self.detail => "一覧へ戻る".into(),
                REFRESH => "再確認".into(),
                DELETE if self.chosen > 0 => format!("{} 件削除…", self.chosen),
                _ => "削除…".into(),
            };
            let color = if primary {
                self.theme.accent_text
            } else if disabled {
                self.theme.quiet
            } else {
                self.theme.text
            };
            let ring = item.itemState & ODS_FOCUS != 0 || self.theme.high_contrast;
            let edge = if ring && !primary {
                self.theme.quiet
            } else {
                bg
            };
            rounded(dc, rect, bg, edge, d(10));
            if ring && primary {
                let inset = d(2);
                rounded(
                    dc,
                    RECT {
                        left: rect.left + inset,
                        right: rect.right - inset,
                        top: rect.top + inset,
                        bottom: rect.bottom - inset,
                    },
                    bg,
                    color,
                    d(7),
                );
            }
            draw_text(dc, self.font, &label, rect, color, DT_CENTER);
        }
    }
}

impl Drop for View {
    fn drop(&mut self) {
        unsafe {
            DeleteObject(self.brush);
            DeleteObject(self.font);
            DeleteObject(self.heading);
            DeleteObject(self.caption);
        }
    }
}

unsafe fn fill(dc: HDC, rect: RECT, color: u32) {
    let brush = CreateSolidBrush(color);
    FillRect(dc, &rect, brush);
    DeleteObject(brush);
}

unsafe fn font(dpi: u32, height: i32, weight: u32) -> HFONT {
    CreateFontW(
        -scale(dpi, height),
        0,
        0,
        0,
        weight as i32,
        0,
        0,
        0,
        DEFAULT_CHARSET.into(),
        0,
        0,
        CLEARTYPE_QUALITY.into(),
        0,
        windows_sys::w!("BIZ UDPゴシック"),
    )
}

unsafe fn draw_text(dc: HDC, font: HFONT, text: &str, mut rect: RECT, color: u32, align: u32) {
    let prev = SelectObject(dc, font);
    SetTextColor(dc, color);
    SetBkMode(dc, TRANSPARENT as i32);
    let mut text = wide(text);
    let ellipsis = if align & DT_PATH_ELLIPSIS != 0 {
        0
    } else {
        DT_END_ELLIPSIS
    };
    DrawTextW(
        dc,
        text.as_mut_ptr(),
        -1,
        &mut rect,
        align | DT_VCENTER | DT_SINGLELINE | ellipsis | DT_NOPREFIX,
    );
    SelectObject(dc, prev);
}

unsafe fn rounded(dc: HDC, rect: RECT, fill: u32, edge: u32, radius: i32) {
    let brush = CreateSolidBrush(fill);
    let pen = CreatePen(PS_SOLID, 1, edge);
    let old_brush = SelectObject(dc, brush);
    let old_pen = SelectObject(dc, pen);
    RoundRect(
        dc,
        rect.left,
        rect.top,
        rect.right,
        rect.bottom,
        radius,
        radius,
    );
    SelectObject(dc, old_pen);
    SelectObject(dc, old_brush);
    DeleteObject(pen);
    DeleteObject(brush);
}
