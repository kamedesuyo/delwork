#![cfg_attr(not(test), windows_subsystem = "windows")]

mod paint;
mod queue;
#[cfg(test)]
mod test;

use paint::{scale, Line, DELETE, FOOTER, LIST, LIST_TOP, MARGIN, REFRESH, ROW_HEIGHT, VIEW};
use queue::{Row, Snapshot};
use std::{
    collections::HashSet,
    io,
    os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle},
    path::PathBuf,
    ptr::{null, null_mut},
    sync::{
        mpsc::{self, Receiver, Sender},
        Arc,
    },
    thread,
    time::{Duration, Instant},
};
use windows_sys::{
    w,
    Win32::{
        Foundation::*,
        Graphics::Gdi::*,
        System::{LibraryLoader::*, Threading::*},
        UI::{Controls::*, HiDpi::*, Input::KeyboardAndMouse::*, Shell::*, WindowsAndMessaging::*},
    },
};

const TRAY: u32 = WM_APP + 1;
const ACTION: u32 = WM_APP + 2;
const DISMISS: u32 = WM_APP + 3;
const REPOSITION: u32 = WM_APP + 5;
const APPEARANCE: u32 = WM_APP + 6;
const TRAY_EVENT: u32 = WM_APP + 7;
const RESTORE_TRAY: u32 = WM_APP + 8;
const ICON_ID: u32 = 1;
const NIN_KEYSELECT: u32 = NIN_SELECT | NINF_KEY;
const OPEN: u16 = 200;
const EXIT: u16 = 201;
const REFRESH_INTERVAL: Duration = Duration::from_secs(30);
const RETRY_INTERVAL: Duration = Duration::from_secs(10);

fn wide(text: &str) -> Vec<u16> {
    text.encode_utf16()
        .map(|ch| if ch == 0 { 0xfffd } else { ch })
        .chain([0])
        .collect()
}

enum Worker {
    Startup(Option<Snapshot>),
    Preview(Vec<Row>),
    Scan(Result<Snapshot, &'static str>),
    Apply(Result<(), &'static str>),
}

#[derive(Default)]
struct Selection {
    snapshot: Option<Arc<Snapshot>>,
    excluded: HashSet<String>,
}

impl Selection {
    fn replace(&mut self, snapshot: Snapshot) {
        self.excluded
            .retain(|id| snapshot.rows.iter().any(|row| &row.id == id));
        self.snapshot = Some(Arc::new(snapshot));
    }

    fn toggle(&mut self, id: &str) {
        if self
            .snapshot
            .as_ref()
            .is_some_and(|data| data.rows.iter().any(|row| row.id == id && row.ready()))
        {
            if !self.excluded.remove(id) {
                self.excluded.insert(id.into());
            }
        }
    }

    fn ids(&self) -> Vec<String> {
        self.snapshot
            .iter()
            .flat_map(|data| &data.rows)
            .filter(|row| row.ready() && !self.excluded.contains(&row.id))
            .map(|row| row.id.clone())
            .collect()
    }
}

struct App {
    hwnd: HWND,
    list: HWND,
    details: HWND,
    refresh: HWND,
    delete: HWND,
    tray: NOTIFYICONDATAW,
    home: PathBuf,
    tx: Sender<Worker>,
    rx: Receiver<Worker>,
    worker_ready: Arc<OwnedHandle>,
    next_scan: Instant,
    selection: Selection,
    startup_cache: Option<Arc<Snapshot>>,
    rows: Vec<Row>,
    status: String,
    apply_notice: Option<&'static str>,
    scanning: bool,
    scan_failed: bool,
    applying: bool,
    show_details: bool,
    anchor: Option<RECT>,
    overflow: Option<(RECT, bool)>,
}

impl App {
    unsafe fn new(home: PathBuf) -> io::Result<Self> {
        let event = CreateEventW(null(), 0, 0, null());
        if event.is_null() {
            return Err(io::Error::last_os_error());
        }
        let worker_ready = Arc::new(OwnedHandle::from_raw_handle(event));
        let instance = GetModuleHandleW(null());
        let class = WNDCLASSW {
            style: CS_DROPSHADOW,
            lpfnWndProc: Some(window),
            hInstance: instance,
            hCursor: LoadCursorW(null_mut(), IDC_ARROW),
            lpszClassName: w!("delWork.Flyout.Rust"),
            ..Default::default()
        };
        if RegisterClassW(&class) == 0 {
            return Err(io::Error::last_os_error());
        }
        let hwnd = CreateWindowExW(
            WS_EX_TOOLWINDOW | WS_EX_CONTROLPARENT,
            class.lpszClassName,
            w!("delWork"),
            WS_POPUP | WS_CLIPCHILDREN,
            0,
            0,
            0,
            0,
            null_mut(),
            null_mut(),
            instance,
            null(),
        );
        if hwnd.is_null() {
            return Err(io::Error::last_os_error());
        }
        let child = |class, name, style, id| {
            CreateWindowExW(
                0,
                class,
                name,
                WS_CHILD | WS_TABSTOP | style,
                0,
                0,
                0,
                0,
                hwnd,
                usize::from(id) as HMENU,
                instance,
                null(),
            )
        };
        let list = child(
            w!("LISTBOX"),
            w!("削除待ち。Spaceでチェックを切り替え"),
            WS_VSCROLL
                | LBS_NOTIFY as u32
                | LBS_OWNERDRAWFIXED as u32
                | LBS_HASSTRINGS as u32
                | LBS_NOINTEGRALHEIGHT as u32,
            LIST,
        );
        let details = child(
            w!("EDIT"),
            w!(""),
            WS_VSCROLL | ES_MULTILINE as u32 | ES_READONLY as u32,
            104,
        );
        let refresh = child(w!("BUTTON"), w!("再確認"), BS_OWNERDRAW as u32, REFRESH);
        let delete = child(w!("BUTTON"), w!("削除…"), BS_OWNERDRAW as u32, DELETE);
        if [list, details, refresh, delete]
            .iter()
            .any(|hwnd| hwnd.is_null())
        {
            DestroyWindow(hwnd);
            return Err(io::Error::last_os_error());
        }
        let icon_file = [
            home.join("delWork-tray.ico"),
            home.join("assets").join("delWork-tray.ico"),
        ]
        .into_iter()
        .find(|candidate| candidate.is_file())
        .unwrap_or_else(|| home.join("delWork-tray.ico"));
        let icon_path = wide(&icon_file.to_string_lossy());
        let mut icon = LoadImageW(
            null_mut(),
            icon_path.as_ptr(),
            IMAGE_ICON,
            0,
            0,
            LR_LOADFROMFILE | LR_DEFAULTSIZE,
        ) as HICON;
        if icon.is_null() {
            icon = LoadIconW(null_mut(), IDI_APPLICATION);
        }
        SendMessageW(hwnd, WM_SETICON, ICON_SMALL as usize, icon as isize);
        let mut tray = NOTIFYICONDATAW {
            cbSize: size_of::<NOTIFYICONDATAW>() as u32,
            hWnd: hwnd,
            uID: ICON_ID,
            uFlags: NIF_MESSAGE | NIF_ICON | NIF_TIP | NIF_SHOWTIP,
            uCallbackMessage: TRAY,
            hIcon: icon,
            ..Default::default()
        };
        tray.szTip[..8].copy_from_slice(&wide("delWork"));
        let (tx, rx) = mpsc::channel();
        Ok(Self {
            hwnd,
            list,
            details,
            refresh,
            delete,
            tray,
            home,
            tx,
            rx,
            worker_ready,
            next_scan: Instant::now(),
            selection: Selection::default(),
            startup_cache: None,
            rows: Vec::new(),
            status: String::new(),
            apply_notice: None,
            scanning: false,
            scan_failed: false,
            applying: false,
            show_details: false,
            anchor: None,
            overflow: None,
        })
    }

    unsafe fn register_tray(&mut self) {
        if Shell_NotifyIconW(NIM_ADD, &self.tray) != 0 {
            self.tray.Anonymous.uVersion = NOTIFYICON_VERSION_4;
            Shell_NotifyIconW(NIM_SETVERSION, &self.tray);
        }
    }

    unsafe fn tray_rect(&self) -> Option<RECT> {
        let id = NOTIFYICONIDENTIFIER {
            cbSize: size_of::<NOTIFYICONIDENTIFIER>() as u32,
            hWnd: self.hwnd,
            uID: ICON_ID,
            ..Default::default()
        };
        let mut rect = RECT::default();
        (Shell_NotifyIconGetRect(&id, &mut rect) >= 0
            && rect.right > rect.left
            && rect.bottom > rect.top)
            .then_some(rect)
    }

    unsafe fn show(&mut self, origin: POINT) {
        if IsWindowVisible(self.hwnd) != 0 {
            SetForegroundWindow(self.hwnd);
            return;
        }
        self.anchor = self
            .tray_rect()
            .filter(|rect| {
                MonitorFromPoint(center(*rect), MONITOR_DEFAULTTONULL)
                    == MonitorFromPoint(origin, MONITOR_DEFAULTTONULL)
            })
            .or(Some(RECT {
                left: origin.x,
                right: origin.x,
                top: origin.y,
                bottom: origin.y,
            }));
        self.overflow = overflow_for(origin)
            .or_else(|| self.anchor.and_then(|anchor| overflow_for(center(anchor))));
        self.show_details = false;
        self.layout();
        ShowWindow(self.hwnd, SW_SHOW);
        SetForegroundWindow(self.hwnd);
        SetFocus(if IsWindowVisible(self.list) != 0 {
            self.list
        } else {
            self.refresh
        });
    }

    unsafe fn hide(&mut self) {
        self.highlight_button(null_mut());
        ShowWindow(self.hwnd, SW_HIDE);
        self.show_details = false;
    }

    unsafe fn highlight_button(&self, button: HWND) {
        let old = VIEW.with_borrow_mut(|view| std::mem::replace(&mut view.hovered_button, button));
        if old == button {
            return;
        }
        if !old.is_null() {
            InvalidateRect(old, null(), 0);
        }
        if !button.is_null() {
            let mut tracking = TRACKMOUSEEVENT {
                cbSize: size_of::<TRACKMOUSEEVENT>() as u32,
                dwFlags: TME_LEAVE,
                hwndTrack: button,
                dwHoverTime: 0,
            };
            TrackMouseEvent(&mut tracking);
            InvalidateRect(button, null(), 0);
        }
    }

    unsafe fn layout(&self) {
        let Some(anchor) = self.anchor else {
            return;
        };
        let monitor = MonitorFromPoint(center(anchor), MONITOR_DEFAULTTONEAREST);
        let mut monitor_info = MONITORINFO {
            cbSize: size_of::<MONITORINFO>() as u32,
            ..Default::default()
        };
        if GetMonitorInfoW(monitor, &mut monitor_info) == 0 {
            return;
        }
        let (mut dpi, mut y_dpi) = (96, 96);
        GetDpiForMonitor(monitor, MDT_EFFECTIVE_DPI, &mut dpi, &mut y_dpi);
        let d = |n| scale(dpi, n);
        let rows = self.rows().len();
        let width = d(560).min(monitor_info.rcWork.right - monitor_info.rcWork.left);
        let height = d(if self.show_details {
            275
        } else if self.scanning && rows == 0 && self.selection.snapshot.is_none() {
            56
        } else if rows == 0 {
            96
        } else {
            LIST_TOP + FOOTER + rows.min(7) as i32 * ROW_HEIGHT
        });
        let position = place(
            anchor,
            self.overflow,
            monitor_info.rcWork,
            monitor_info.rcMonitor,
            width,
            height,
            d(12),
        );
        VIEW.with_borrow_mut(|view| view.configure(self.hwnd, dpi));
        let font = VIEW.with_borrow(|view| view.font());
        for control in [self.list, self.details, self.refresh, self.delete] {
            SendMessageW(control, WM_SETFONT, font as usize, 0);
        }
        SendMessageW(self.list, LB_SETITEMHEIGHT, 0, d(ROW_HEIGHT) as isize);
        SetWindowPos(
            self.hwnd,
            HWND_TOPMOST,
            position.x,
            position.y,
            width,
            height,
            SWP_NOACTIVATE,
        );
        let content_h = (height - d(LIST_TOP + FOOTER)).max(0);
        MoveWindow(
            self.list,
            d(MARGIN),
            d(LIST_TOP),
            width - d(2 * MARGIN),
            content_h,
            1,
        );
        MoveWindow(
            self.details,
            d(MARGIN),
            d(48),
            width - d(2 * MARGIN),
            (height - d(48 + FOOTER)).max(0),
            1,
        );
        let right = width - d(MARGIN);
        let button_width = d(126);
        let has_delete = !self.show_details && rows > 0;
        let secondary_right = if has_delete {
            right - button_width - d(8)
        } else {
            right
        };
        let secondary_width = d(if self.show_details { 116 } else { 84 });
        let button_top = height - d(47);
        MoveWindow(
            self.refresh,
            secondary_right - secondary_width,
            button_top,
            secondary_width,
            d(34),
            1,
        );
        MoveWindow(
            self.delete,
            right - button_width,
            button_top,
            button_width,
            d(34),
            1,
        );
        self.update();
    }

    unsafe fn scan(&mut self, force: bool) {
        if self.scanning || self.applying {
            return;
        }
        self.scanning = true;
        if self.selection.snapshot.is_none() && !self.scan_failed && self.status.is_empty() {
            self.status = "削除待ちを確認中…".into();
        }
        let previous = self
            .selection
            .snapshot
            .as_ref()
            .or(self.startup_cache.as_ref())
            .cloned();
        let full = force || self.scan_failed;
        let home = self.home.clone();
        self.spawn(move || {
            let baseline = previous.as_deref().filter(|_| !full);
            let known = baseline.map_or(&[][..], |snapshot| snapshot.keys.as_slice());
            let result = queue::read(&home, known).and_then(|delta| delta.merge(baseline));
            if let Ok(snapshot) = &result {
                if previous.as_deref() != Some(snapshot) {
                    let _ = queue::save_cache(&home, snapshot);
                }
            }
            Worker::Scan(result)
        });
        self.update();
    }

    fn spawn(&self, work: impl FnOnce() -> Worker + Send + 'static) {
        let tx = self.tx.clone();
        let signal = Arc::clone(&self.worker_ready);
        thread::spawn(move || {
            if tx.send(work()).is_ok() {
                unsafe {
                    SetEvent(signal.as_raw_handle());
                }
            }
        });
    }

    fn rows(&self) -> &[Row] {
        &self.rows
    }

    unsafe fn prefetch(&mut self) {
        self.scanning = true;
        self.status = "削除待ちを確認中…".into();
        let home = self.home.clone();
        self.spawn(move || Worker::Startup(queue::cached_snapshot(&home)));
    }

    unsafe fn run_loop(&mut self) -> io::Result<()> {
        let signal = self.worker_ready.as_raw_handle();
        let mut msg = MSG::default();
        loop {
            self.receive();
            if Instant::now() >= self.next_scan {
                self.scan(false);
            }
            let timeout = if self.scanning || self.applying {
                INFINITE
            } else {
                let delay = self.next_scan.saturating_duration_since(Instant::now());
                delay.as_millis().max(1) as u32
            };
            let result =
                MsgWaitForMultipleObjectsEx(1, &signal, timeout, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
            if result == WAIT_FAILED {
                return Err(io::Error::last_os_error());
            }
            for _ in 0..64 {
                if PeekMessageW(&mut msg, null_mut(), 0, 0, PM_REMOVE) == 0 {
                    break;
                }
                if msg.message == WM_QUIT || !self.dispatch(&msg) {
                    return Ok(());
                }
            }
        }
    }

    unsafe fn update(&self) {
        let rows = self.rows();
        let chosen = self.selection.ids().len();
        let has_list = !self.show_details && !rows.is_empty();
        let has_refresh = self.show_details
            || !self.scanning
            || !rows.is_empty()
            || self.selection.snapshot.is_some();
        VIEW.with_borrow_mut(|view| {
            view.rows = rows
                .iter()
                .map(|row| Line {
                    path: row.path.clone(),
                    role: row.role().into(),
                    ready: row.ready(),
                    checked: self.selection.snapshot.is_some()
                        && row.ready()
                        && !self.selection.excluded.contains(&row.id),
                })
                .collect();
            view.status.clone_from(&self.status);
            view.summary = (has_list && self.status.is_empty())
                .then(|| (rows.len(), rows.iter().filter(|row| !row.ready()).count()));
            view.chosen = chosen;
            view.detail = self.show_details;
            view.show_columns = has_list;
            view.show_footer = has_refresh || has_list;
        });
        for (control, visible) in [
            (self.list, has_list),
            (self.details, self.show_details),
            (self.refresh, has_refresh),
            (self.delete, has_list),
        ] {
            ShowWindow(control, if visible { SW_SHOWNA } else { SW_HIDE });
        }
        EnableWindow(self.list, i32::from(!self.applying));
        EnableWindow(
            self.refresh,
            i32::from(self.show_details || (!self.scanning && !self.applying)),
        );
        EnableWindow(
            self.delete,
            i32::from(
                has_list && !self.scanning && !self.scan_failed && !self.applying && chosen > 0,
            ),
        );
        SetWindowTextW(
            self.refresh,
            if self.show_details {
                w!("一覧へ戻る")
            } else {
                w!("再確認")
            },
        );
        let delete_label = if chosen == 0 {
            "削除…".into()
        } else {
            format!("{chosen} 件削除…")
        };
        SetWindowTextW(self.delete, wide(&delete_label).as_ptr());
        for control in [
            self.hwnd,
            self.list,
            self.details,
            self.refresh,
            self.delete,
        ] {
            InvalidateRect(control, null(), 1);
        }
    }

    unsafe fn receive(&mut self) {
        while let Ok(result) = self.rx.try_recv() {
            match result {
                Worker::Startup(cache) => {
                    self.startup_cache = cache.map(Arc::new);
                    if let Some(cache) = self.startup_cache.clone() {
                        let home = self.home.clone();
                        self.spawn(move || Worker::Preview(queue::cached_rows(&home, &cache)));
                    }
                    self.scanning = false;
                    self.scan(false);
                }
                Worker::Preview(rows) if self.selection.snapshot.is_none() && !rows.is_empty() => {
                    if !self.scan_failed {
                        self.status = "前回の結果を表示中。差分を確認しています…".into();
                    }
                    self.update_list(&rows);
                    self.rows = rows;
                    self.layout();
                }
                Worker::Preview(_) => (),
                Worker::Scan(result) => {
                    self.scanning = false;
                    let cold = self.selection.snapshot.is_none();
                    match result {
                        Ok(data) => {
                            self.scan_failed = false;
                            let rows: Vec<_> = data
                                .rows
                                .iter()
                                .filter(|row| row.ready())
                                .cloned()
                                .collect();
                            self.status = if let Some(notice) = self.apply_notice.take() {
                                notice.into()
                            } else if rows.is_empty() {
                                "削除できる項目はありません".into()
                            } else {
                                String::new()
                            };
                            self.update_list(&rows);
                            self.rows = rows;
                            self.selection.replace(data);
                            self.startup_cache = None;
                        }
                        Err(error) => {
                            self.scan_failed = true;
                            self.status = error.into();
                        }
                    }
                    self.next_scan = Instant::now()
                        + if self.scan_failed {
                            RETRY_INTERVAL
                        } else {
                            REFRESH_INTERVAL
                        };
                    self.layout();
                    if cold && IsWindowVisible(self.hwnd) != 0 {
                        if IsWindowVisible(self.list) != 0 {
                            SetFocus(self.list);
                        } else {
                            SetFocus(self.refresh);
                        }
                    }
                }
                Worker::Apply(result) => {
                    self.applying = false;
                    self.apply_notice = result.err();
                    self.status = self.apply_notice.unwrap_or("一覧を更新中…").into();
                    self.scan(false);
                }
            }
        }
    }

    unsafe fn update_list(&self, rows: &[Row]) {
        if self.rows() == rows {
            return;
        }
        let selected = SendMessageW(self.list, LB_GETCURSEL, 0, 0);
        let top = SendMessageW(self.list, LB_GETTOPINDEX, 0, 0);
        let id = self.rows().get(selected as usize).map(|row| &row.id);
        SendMessageW(self.list, LB_RESETCONTENT, 0, 0);
        for (index, row) in rows.iter().enumerate() {
            let label = wide(&format!("{}　{}　{}", row.role(), row.path, row.label()));
            SendMessageW(self.list, LB_ADDSTRING, 0, label.as_ptr() as isize);
            if id == Some(&row.id) {
                SendMessageW(self.list, LB_SETCURSEL, index, 0);
            }
        }
        if top > 0 {
            SendMessageW(self.list, LB_SETTOPINDEX, top as usize, 0);
        }
    }

    unsafe fn detail(&mut self) {
        if self.show_details {
            self.show_details = false;
            self.layout();
            SetFocus(self.list);
            return;
        }
        let index = SendMessageW(self.list, LB_GETCURSEL, 0, 0) as usize;
        if let Some(row) = self.rows().get(index) {
            SetWindowTextW(self.details, wide(&row.description()).as_ptr());
            self.show_details = true;
            self.layout();
            SetFocus(self.details);
        }
    }

    unsafe fn apply(&mut self) {
        if self.scanning || self.scan_failed || self.applying {
            return;
        }
        let ids = self.selection.ids();
        if ids.is_empty() {
            return;
        }
        let Some(snapshot) = &self.selection.snapshot else {
            return;
        };
        let hash = snapshot.hash.clone();
        if IsUserAnAdmin() != 0
            && MessageBoxW(
                self.hwnd,
                wide(&format!("選択した {} 件を削除しますか？", ids.len())).as_ptr(),
                w!("delWork"),
                MB_YESNO | MB_DEFBUTTON2 | MB_ICONWARNING,
            ) != IDYES
        {
            return;
        }
        self.applying = true;
        self.status = "Windowsの確認と処理を待っています…".into();
        self.update();
        let home = self.home.clone();
        self.spawn(move || Worker::Apply(queue::apply(&home, &hash, &ids)));
    }

    unsafe fn menu(&mut self, position: POINT) -> bool {
        self.hide();
        let menu = CreatePopupMenu();
        AppendMenuW(menu, MF_STRING, usize::from(OPEN), w!("削除一覧"));
        AppendMenuW(menu, MF_STRING, usize::from(DELETE), w!("全削除…"));
        AppendMenuW(menu, MF_SEPARATOR, 0, null());
        AppendMenuW(menu, MF_STRING, usize::from(EXIT), w!("終了"));
        SetForegroundWindow(self.hwnd);
        let command = TrackPopupMenu(
            menu,
            TPM_RETURNCMD | TPM_RIGHTBUTTON,
            position.x,
            position.y,
            0,
            self.hwnd,
            null(),
        );
        PostMessageW(self.hwnd, WM_NULL, 0, 0);
        DestroyMenu(menu);
        match command as u16 {
            OPEN | DELETE => self.show(position),
            EXIT => return false,
            _ => (),
        }
        true
    }

    unsafe fn dispatch(&mut self, msg: &MSG) -> bool {
        if msg.hwnd == self.refresh || msg.hwnd == self.delete {
            if msg.message == WM_MOUSEMOVE {
                self.highlight_button(msg.hwnd);
            } else if msg.message == WM_MOUSELEAVE
                && VIEW.with_borrow(|view| view.hovered_button == msg.hwnd)
            {
                self.highlight_button(null_mut());
            }
        }
        if msg.hwnd == self.hwnd {
            match msg.message {
                TRAY_EVENT => {
                    let mut point = POINT {
                        x: msg.wParam as i16 as i32,
                        y: (msg.wParam >> 16) as i16 as i32,
                    };
                    if point.x == -1 && point.y == -1 {
                        point = self.tray_rect().map_or_else(cursor, center);
                    }
                    match (msg.lParam & 0xffff) as u32 {
                        WM_LBUTTONUP | NIN_KEYSELECT => {
                            if (msg.lParam & 0xffff) as u32 == WM_LBUTTONUP {
                                point = cursor();
                            }
                            if IsWindowVisible(self.hwnd) == 0 {
                                self.show(point);
                            } else {
                                self.hide();
                            }
                        }
                        WM_CONTEXTMENU => return self.menu(cursor()),
                        _ => (),
                    }
                    return true;
                }
                ACTION => {
                    let id = msg.wParam as u16;
                    match (id, (msg.wParam >> 16) as u32) {
                        (LIST, LBN_SELCHANGE) => self.update(),
                        (LIST, LBN_DBLCLK) => self.detail(),
                        (REFRESH, _) => {
                            if self.show_details {
                                self.detail();
                            } else {
                                self.scan(true);
                                self.layout();
                            }
                        }
                        (DELETE, _) => self.apply(),
                        _ => (),
                    }
                    return true;
                }
                DISMISS => {
                    let active = GetForegroundWindow();
                    if active != self.hwnd && GetWindow(active, GW_OWNER) != self.hwnd {
                        self.hide();
                    }
                    return true;
                }
                REPOSITION | APPEARANCE => {
                    self.layout();
                    return true;
                }
                RESTORE_TRAY => {
                    self.register_tray();
                    return true;
                }
                _ => (),
            }
        }
        if msg.message == WM_KEYDOWN && msg.wParam as u16 == VK_ESCAPE {
            self.hide();
            return true;
        }
        if msg.hwnd == self.list && !self.applying {
            if msg.message == WM_KEYDOWN && msg.wParam as u16 == VK_RETURN {
                self.detail();
                return true;
            }
            let clicked = msg.message == WM_LBUTTONDOWN
                && (msg.lParam as i16 as i32) < VIEW.with_borrow(|v| scale(v.dpi, 30));
            let space = msg.message == WM_KEYDOWN && msg.wParam as u16 == VK_SPACE;
            if clicked || space {
                let index = if clicked {
                    let hit = SendMessageW(self.list, LB_ITEMFROMPOINT, 0, msg.lParam);
                    if hit >> 16 != 0 {
                        return true;
                    }
                    let index = hit & 0xffff;
                    SendMessageW(self.list, LB_SETCURSEL, index as usize, 0);
                    SetFocus(self.list);
                    index
                } else {
                    SendMessageW(self.list, LB_GETCURSEL, 0, 0)
                };
                if let Some(row) = self.rows.get(index as usize) {
                    self.selection.toggle(&row.id);
                    self.update();
                }
                return true;
            }
        }
        if IsWindowVisible(self.hwnd) == 0 || IsDialogMessageW(self.hwnd, msg) == 0 {
            TranslateMessage(msg);
            DispatchMessageW(msg);
        }
        true
    }
}

impl Drop for App {
    fn drop(&mut self) {
        unsafe {
            Shell_NotifyIconW(NIM_DELETE, &self.tray);
            if self.tray.hIcon != LoadIconW(null_mut(), IDI_APPLICATION) {
                DestroyIcon(self.tray.hIcon);
            }
            DestroyWindow(self.hwnd);
        }
    }
}

unsafe extern "system" fn window(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    match msg {
        TRAY => {
            PostMessageW(hwnd, TRAY_EVENT, wp, lp);
            0
        }
        WM_PAINT => {
            let mut paint = PAINTSTRUCT::default();
            let dc = BeginPaint(hwnd, &mut paint);
            let mut rect = RECT::default();
            GetClientRect(hwnd, &mut rect);
            VIEW.with_borrow(|view| view.frame(dc, rect));
            EndPaint(hwnd, &paint);
            0
        }
        WM_ERASEBKGND => 1,
        WM_CTLCOLORLISTBOX | WM_CTLCOLORSTATIC | WM_CTLCOLOREDIT => {
            VIEW.with_borrow(|view| view.control_color(wp as HDC)) as LRESULT
        }
        WM_DRAWITEM => {
            VIEW.with_borrow(|view| view.item(&*(lp as *const DRAWITEMSTRUCT)));
            1
        }
        WM_COMMAND => {
            PostMessageW(hwnd, ACTION, wp, lp);
            0
        }
        WM_ACTIVATE if wp as u16 == WA_INACTIVE as u16 => {
            PostMessageW(hwnd, DISMISS, 0, 0);
            0
        }
        WM_DPICHANGED => {
            PostMessageW(hwnd, REPOSITION, 0, 0);
            0
        }
        WM_SETTINGCHANGE | WM_SYSCOLORCHANGE | WM_THEMECHANGED | WM_DWMCOLORIZATIONCOLORCHANGED => {
            PostMessageW(hwnd, APPEARANCE, 0, 0);
            0
        }
        WM_CLOSE => {
            ShowWindow(hwnd, SW_HIDE);
            0
        }
        WM_DESTROY => {
            PostQuitMessage(0);
            0
        }
        message if message >= 0xc000 && message == RegisterWindowMessageW(w!("TaskbarCreated")) => {
            PostMessageW(hwnd, RESTORE_TRAY, 0, 0);
            0
        }
        _ => DefWindowProcW(hwnd, msg, wp, lp),
    }
}

fn center(rect: RECT) -> POINT {
    POINT {
        x: (rect.left + rect.right) / 2,
        y: (rect.top + rect.bottom) / 2,
    }
}

fn cursor() -> POINT {
    let mut point = POINT::default();
    unsafe {
        GetCursorPos(&mut point);
    }
    point
}

unsafe fn overflow_for(point: POINT) -> Option<(RECT, bool)> {
    for (class, includes_margin) in [
        (w!("TopLevelWindowForOverflowXamlIsland"), true),
        (w!("NotifyIconOverflowWindow"), false),
    ] {
        let window = FindWindowW(class, null());
        let mut rect = RECT::default();
        if !window.is_null()
            && IsWindowVisible(window) != 0
            && GetWindowRect(window, &mut rect) != 0
            && point.x >= rect.left
            && point.x < rect.right
            && point.y >= rect.top
            && point.y < rect.bottom
        {
            return Some((rect, includes_margin));
        }
    }
    None
}

fn place(
    icon: RECT,
    overflow: Option<(RECT, bool)>,
    work: RECT,
    monitor: RECT,
    width: i32,
    height: i32,
    gap: i32,
) -> POINT {
    let known_icon = icon.right > icon.left && icon.bottom > icon.top;
    let x_right = match overflow {
        Some((rect, includes_margin)) => rect.left - if includes_margin { 0 } else { gap },
        None if known_icon && icon.right <= work.right => icon.right,
        None => work.right - gap,
    };
    let y_bottom = match overflow {
        Some((rect, includes_margin)) => rect.top - if includes_margin { 0 } else { gap },
        None if known_icon => icon.bottom,
        None => work.bottom - gap,
    };
    let (x, y) = if work.left > monitor.left {
        (work.left + gap, y_bottom - height)
    } else if work.right < monitor.right {
        (work.right - width - gap, y_bottom - height)
    } else if work.top > monitor.top {
        (x_right - width, work.top + gap)
    } else {
        (x_right - width, work.bottom - height - gap)
    };
    let fit =
        |value: i32, start: i32, end: i32, size: i32| value.clamp(start, (end - size).max(start));
    POINT {
        x: fit(x, work.left, work.right, width),
        y: fit(y, work.top, work.bottom, height),
    }
}

fn main() {
    unsafe {
        SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        let mutex = CreateMutexW(null(), 0, w!("Local\\delWork-rust-tray"));
        if mutex.is_null() {
            return;
        }
        if GetLastError() != ERROR_ALREADY_EXISTS {
            if let Err(error) = run() {
                MessageBoxW(
                    null_mut(),
                    wide(&format!("delWorkを起動できませんでした\n{error}")).as_ptr(),
                    w!("delWork"),
                    MB_OK | MB_ICONERROR,
                );
            }
        }
        CloseHandle(mutex);
    }
}

unsafe fn run() -> io::Result<()> {
    let home = std::env::current_exe()?
        .parent()
        .ok_or(io::ErrorKind::NotFound)?
        .to_path_buf();
    let mut app = App::new(home)?;
    app.register_tray();
    app.prefetch();
    if std::env::args_os().any(|arg| arg == "--open") {
        app.show(app.tray_rect().map_or_else(cursor, center));
    }
    app.run_loop()
}
