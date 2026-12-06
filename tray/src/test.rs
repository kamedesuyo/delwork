use super::*;
use queue::Delta;
use std::{fs, path::Path};

fn fixture() -> Snapshot {
    let rows = [
        ("111111111111", "作業ログ", "一時ログ", "ready"),
        ("222222222222", "書き出し途中", "中間生成物", "ready"),
        (
            "333333333333",
            "内容が変わった素材",
            "検証用のコピー",
            "held",
        ),
    ];
    Snapshot {
        hash: "a".repeat(64),
        keys: rows
            .iter()
            .map(|(id, _, _, _)| queue::Key {
                id: (*id).into(),
                stamp: "b".repeat(64),
            })
            .collect(),
        rows: rows
            .into_iter()
            .map(|(id, name, role, state)| queue::Row {
                id: id.into(),
                path: format!(r"D:\作業\サンプルプロジェクト\出力\{name}"),
                state: state.into(),
                detail: None,
                reason: Some(role.into()),
                evidence: None,
                current: None,
                bytes: 0,
            })
            .collect(),
    }
}

#[test]
fn ready_selection_and_exclusions_survive_recheck() {
    let mut state = Selection::default();
    state.replace(fixture());
    assert_eq!(state.ids().len(), 2);
    state.toggle("111111111111");
    state.toggle("333333333333");
    state.replace(fixture());
    assert_eq!(state.ids(), ["222222222222"]);
}

#[test]
fn delta_merges_changed_rows_and_forgets_removed_rows() {
    let initial = fixture();
    let mut changed = initial.rows[1].clone();
    changed.state = "held".into();
    let next = Delta {
        hash: "c".repeat(64),
        keys: initial.keys[..2].to_vec(),
        rows: vec![changed],
    }
    .merge(Some(&initial))
    .unwrap();
    assert_eq!(next.rows.len(), 2);
    assert!(next.rows[0] == initial.rows[0]);
    assert!(!next.rows[1].ready());
}

#[test]
fn cache_round_trip_and_changed_registration() {
    use sha2::{Digest, Sha256};

    let home = std::env::temp_dir().join(format!("delwork-cache-test-{}", std::process::id()));
    fs::create_dir(&home).unwrap();
    let mut data = fixture();
    data.rows.truncate(1);
    data.keys.truncate(1);
    let item = home.join("target");
    fs::write(&item, "").unwrap();
    data.rows[0].path = item.to_str().unwrap().into();
    let mut entry = serde_json::to_value(&data.rows[0]).unwrap();
    entry["status"] = "pending".into();
    let mut registry = serde_json::json!({ "entries": [entry] });
    let bytes = serde_json::to_vec(&registry).unwrap();
    let registry_path = home.join("delWork.pending.json");
    fs::write(&registry_path, &bytes).unwrap();
    data.hash = format!("{:x}", Sha256::digest(&bytes));

    queue::save_cache(&home, &data).unwrap();
    let cached = queue::cached_snapshot(&home).unwrap();
    assert!(cached == data);
    assert!(queue::cached_rows(&home, &cached)[0].ready());

    registry["entries"][0]["reason"] = "新しい理由".into();
    fs::write(&registry_path, serde_json::to_vec(&registry).unwrap()).unwrap();
    assert!(queue::cached_rows(&home, &cached).is_empty());
    fs::write(&registry_path, &bytes).unwrap();
    fs::remove_file(item).unwrap();
    assert!(queue::cached_rows(&home, &cached).is_empty());

    data.hash = "c".repeat(64);
    queue::save_cache(&home, &data).unwrap();
    assert!(queue::cached_snapshot(&home).unwrap() == data);
    fs::write(home.join("delWork.tray-cache.json"), "{broken").unwrap();
    assert!(queue::cached_snapshot(&home).is_none());
    fs::remove_dir_all(home).unwrap();
}

#[test]
fn anchors_to_icon_and_stays_in_work_area() {
    let monitor = RECT {
        left: 0,
        top: 0,
        right: 1920,
        bottom: 1080,
    };
    let work = RECT {
        bottom: 1032,
        ..monitor
    };
    let icon = RECT {
        left: 1810,
        top: 1040,
        right: 1840,
        bottom: 1070,
    };
    let popup = place(icon, None, work, monitor, 576, 296, 12);
    assert_eq!((popup.x, popup.y), (1264, 724));
    let overflow = RECT {
        left: 1620,
        top: 900,
        right: 1790,
        bottom: 1032,
    };
    let popup = place(icon, Some((overflow, true)), work, monitor, 576, 56, 12);
    assert_eq!((popup.x, popup.y), (1044, 964));
    let popup = place(icon, Some((overflow, true)), work, monitor, 576, 296, 12);
    assert_eq!((popup.x, popup.y), (1044, 724));
    let monitor = RECT {
        left: -1600,
        top: 0,
        right: 0,
        bottom: 900,
    };
    let work = RECT {
        left: -1550,
        ..monitor
    };
    let icon = RECT {
        left: -1595,
        top: 870,
        right: -1560,
        bottom: 895,
    };
    let popup = place(icon, None, work, monitor, 338, 314, 8);
    assert_eq!((popup.x, popup.y), (-1542, 581));
}

#[test]
fn native_window_and_optional_live_read() {
    let home = std::env::var_os("DELWORK_TEST_HOME").map(PathBuf::from);
    if let Some(path) = &home {
        let live = queue::read(path, &[]).expect("installed PowerShell snapshot");
        let next = queue::read(path, &live.keys).expect("installed PowerShell delta");
        println!(
            "Read {} live rows; returned {} changed rows on second read",
            live.rows.len(),
            next.rows.len()
        );
        let initial = live.merge(None).unwrap();
        assert!(next.merge(Some(&initial)).is_ok());
    }
    unsafe {
        SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        let mut app = App::new(home.unwrap_or_default()).expect("Win32 flyout");
        assert_eq!(GetWindowLongW(app.hwnd, GWL_STYLE) as u32 & WS_CAPTION, 0);
        app.scanning = true;
        app.status = "削除待ちを確認中…".into();
        SendMessageW(app.hwnd, TRAY, 0, WM_LBUTTONUP as isize);
        let mut msg = MSG::default();
        assert_ne!(
            PeekMessageW(&mut msg, app.hwnd, TRAY_EVENT, TRAY_EVENT, PM_REMOVE),
            0
        );
        app.dispatch(&msg);
        assert_ne!(IsWindowVisible(app.hwnd), 0);
        assert_eq!(IsWindowVisible(app.refresh), 0);
        assert_eq!(IsWindowVisible(app.delete), 0);
        if let Some(path) = std::env::var_os("DELWORK_TEST_LOADING") {
            capture(app.hwnd, Path::new(&path));
        }

        app.tx.send(Worker::Preview(Vec::new())).unwrap();
        app.receive();
        assert_eq!(IsWindowVisible(app.list), 0);
        assert_eq!(SendMessageW(app.list, LB_GETCOUNT, 0, 0), 0);
        assert!(app.selection.ids().is_empty());
        assert_eq!(IsWindowEnabled(app.delete), 0);
        app.tx.send(Worker::Scan(Err("検査が時間切れ"))).unwrap();
        app.receive();
        assert_eq!(IsWindowVisible(app.list), 0);
        assert_eq!(app.status, "検査が時間切れ");
        assert_eq!(IsWindowEnabled(app.delete), 0);

        let mut verified = fixture();
        verified.rows.rotate_right(1);
        verified.keys.rotate_right(1);
        app.tx.send(Worker::Scan(Ok(verified))).unwrap();
        app.receive();
        assert_eq!(SendMessageW(app.list, LB_GETCOUNT, 0, 0), 2);
        assert_ne!(IsWindowEnabled(app.delete), 0);
        let mut refresh = RECT::default();
        let mut delete = RECT::default();
        GetWindowRect(app.refresh, &mut refresh);
        GetWindowRect(app.delete, &mut delete);
        assert_eq!(refresh.top, delete.top);
        assert!((1..=20).contains(&(delete.left - refresh.right)));
        for (message, expected) in [(WM_MOUSEMOVE, app.refresh), (WM_MOUSELEAVE, null_mut())] {
            app.dispatch(&MSG {
                hwnd: app.refresh,
                message,
                ..Default::default()
            });
            assert_eq!(VIEW.with_borrow(|view| view.hovered_button), expected);
        }
        SendMessageW(app.list, LB_SETCURSEL, 1, 0);
        app.dispatch(&MSG {
            hwnd: app.list,
            message: WM_KEYDOWN,
            wParam: VK_SPACE.into(),
            ..Default::default()
        });
        assert_eq!(app.selection.ids(), ["111111111111"]);
        app.scanning = true;
        app.update();
        assert_ne!(IsWindowVisible(app.list), 0);
        assert_eq!(IsWindowEnabled(app.delete), 0);
        app.scanning = false;
        app.dispatch(&MSG {
            hwnd: app.list,
            message: WM_KEYDOWN,
            wParam: VK_RETURN.into(),
            ..Default::default()
        });
        assert_ne!(IsWindowVisible(app.details), 0);
        assert_ne!(IsWindowVisible(app.hwnd), 0);
        app.detail();

        if let Some(path) = std::env::var_os("DELWORK_TEST_CAPTURE") {
            capture(app.hwnd, Path::new(&path));
        }

        let other = CreateWindowExW(
            0,
            w!("STATIC"),
            w!("delWork focus test"),
            WS_OVERLAPPEDWINDOW,
            0,
            0,
            120,
            80,
            null_mut(),
            null_mut(),
            null_mut(),
            null(),
        );
        assert!(!other.is_null());
        ShowWindow(other, SW_SHOW);
        SetActiveWindow(other);
        assert_eq!(GetActiveWindow(), other);
        assert_ne!(
            PeekMessageW(&mut msg, app.hwnd, DISMISS, DISMISS, PM_REMOVE),
            0
        );
        app.dispatch(&msg);
        assert_eq!(IsWindowVisible(app.hwnd), 0);
        DestroyWindow(other);

        app.spawn(|| Worker::Scan(Ok(fixture())));
        assert_eq!(
            WaitForSingleObject(app.worker_ready.as_raw_handle(), 3000),
            WAIT_OBJECT_0
        );
        app.receive();
        assert_eq!(IsWindowVisible(app.hwnd), 0);
        assert_eq!(app.selection.snapshot.as_ref().unwrap().rows.len(), 3);
        assert!(app.next_scan > Instant::now());

        if std::env::var_os("DELWORK_TEST_HOME").is_some() {
            app.selection = Selection::default();
            app.scan(false);
            assert!(app.scanning);
            assert_eq!(IsWindowVisible(app.hwnd), 0);
            assert_eq!(
                WaitForSingleObject(app.worker_ready.as_raw_handle(), 45_000),
                WAIT_OBJECT_0
            );
            app.receive();
            assert!(!app.scanning && !app.scan_failed);
            assert_eq!(IsWindowVisible(app.hwnd), 0);
            let loaded = app
                .selection
                .snapshot
                .as_ref()
                .unwrap()
                .rows
                .iter()
                .filter(|row| row.ready())
                .count();
            app.show(cursor());
            assert!(!app.scanning);
            assert_eq!(SendMessageW(app.list, LB_GETCOUNT, 0, 0) as usize, loaded);
            app.hide();
            println!("Read {loaded} rows with the flyout closed");
        }
    }
}

unsafe fn capture(hwnd: HWND, path: &Path) {
    let mut rect = RECT::default();
    GetClientRect(hwnd, &mut rect);
    let (width, height) = (rect.right, rect.bottom);
    let mut bitmap_info = BITMAPINFO {
        bmiHeader: BITMAPINFOHEADER {
            biSize: size_of::<BITMAPINFOHEADER>() as u32,
            biWidth: width,
            biHeight: -height,
            biPlanes: 1,
            biBitCount: 32,
            ..Default::default()
        },
        ..Default::default()
    };
    let mut pixels = null_mut();
    let dc = CreateCompatibleDC(null_mut());
    let bitmap = CreateDIBSection(
        dc,
        &mut bitmap_info,
        DIB_RGB_COLORS,
        &mut pixels,
        null_mut(),
        0,
    );
    assert!(!bitmap.is_null());
    let previous = SelectObject(dc, bitmap);
    VIEW.with_borrow(|view| view.frame(dc, rect));
    SendMessageW(
        hwnd,
        WM_PRINT,
        dc as usize,
        (PRF_CLIENT | PRF_CHILDREN) as isize,
    );
    GdiFlush();
    let size = (width * height * 4) as usize;
    let mut file = b"BM".to_vec();
    file.extend_from_slice(&((54 + size) as u32).to_le_bytes());
    file.extend_from_slice(&[0; 4]);
    file.extend_from_slice(&54u32.to_le_bytes());
    file.extend_from_slice(std::slice::from_raw_parts(
        (&bitmap_info.bmiHeader as *const BITMAPINFOHEADER).cast(),
        40,
    ));
    file.extend_from_slice(std::slice::from_raw_parts(pixels.cast(), size));
    fs::write(path, file).expect("capture");
    SelectObject(dc, previous);
    DeleteObject(bitmap);
    DeleteDC(dc);
}
