use base64::{engine::general_purpose::STANDARD, Engine};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::{HashMap, HashSet},
    fs,
    io::{Read, Write},
    os::windows::{io::AsRawHandle, process::CommandExt},
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    thread,
};
use windows_sys::Win32::{
    Foundation::*,
    System::Threading::*,
    UI::{Shell::*, WindowsAndMessaging::SW_HIDE},
};

#[derive(Deserialize, Serialize, PartialEq)]
pub struct Snapshot {
    pub hash: String,
    pub rows: Vec<Row>,
    pub keys: Vec<Key>,
}

#[derive(Deserialize)]
pub struct Delta {
    pub hash: String,
    pub keys: Vec<Key>,
    pub rows: Vec<Row>,
}

#[derive(Clone, Deserialize, Serialize, PartialEq)]
pub struct Key {
    pub id: String,
    pub stamp: String,
}

impl Delta {
    pub fn merge(self, previous: Option<&Snapshot>) -> Result<Snapshot, &'static str> {
        let mut by_id: HashMap<_, _> = previous
            .into_iter()
            .flat_map(|data| &data.rows)
            .map(|row| (row.id.clone(), row.clone()))
            .collect();
        by_id.extend(self.rows.into_iter().map(|row| (row.id.clone(), row)));
        let rows = self
            .keys
            .iter()
            .map(|key| {
                by_id
                    .remove(&key.id)
                    .ok_or("差分を読み取れませんでした。再確認してください")
            })
            .collect::<Result<_, _>>()?;
        Ok(Snapshot {
            hash: self.hash,
            rows,
            keys: self.keys,
        })
    }
}

#[derive(Clone, Deserialize, Serialize, PartialEq)]
pub struct Row {
    pub id: String,
    pub path: String,
    #[serde(default)]
    pub state: String,
    pub detail: Option<String>,
    pub reason: Option<String>,
    pub evidence: Option<String>,
    pub bytes: u64,
    pub current: Option<Size>,
}

#[derive(Clone, Deserialize, Serialize, PartialEq)]
pub struct Size {
    bytes: u64,
}

const QUEUE_FILE: &str = "delWork.pending.json";
const CACHE_FILE: &str = "delWork.tray-cache.json";
const CACHE_VERSION: u32 = 2;

#[derive(Deserialize, Serialize)]
struct Cache<T> {
    version: u32,
    snapshot: T,
}

pub fn queue_location(home: &Path) -> (PathBuf, bool) {
    if let Some(explicit) = std::env::var_os("DELWORK_QUEUE_PATH").filter(|v| !v.is_empty()) {
        return (PathBuf::from(explicit), true);
    }
    let portable = home.join(QUEUE_FILE);
    if portable.is_file() {
        return (portable, true);
    }
    if let Some(local_app_data) = std::env::var_os("LOCALAPPDATA").filter(|v| !v.is_empty()) {
        return (
            PathBuf::from(local_app_data).join("delWork").join(QUEUE_FILE),
            false,
        );
    }
    (portable, false)
}

fn cache_path(home: &Path) -> PathBuf {
    let (queue, _) = queue_location(home);
    queue.parent().unwrap_or(home).join(CACHE_FILE)
}

pub fn cached_snapshot(home: &Path) -> Option<Snapshot> {
    let contents = fs::read(cache_path(home)).ok()?;
    let cache: Cache<Snapshot> = serde_json::from_slice(&contents).ok()?;
    let snapshot = cache.snapshot;
    let mut ids = HashSet::new();
    (cache.version == CACHE_VERSION
        && hex(&snapshot.hash, 64)
        && snapshot.rows.len() == snapshot.keys.len()
        && snapshot
            .keys
            .iter()
            .zip(&snapshot.rows)
            .all(|(key, row)| key.id == row.id && hex(&key.stamp, 64) && ids.insert(&row.id)))
    .then_some(snapshot)
}

pub fn save_cache(home: &Path, snapshot: &Snapshot) -> std::io::Result<()> {
    let target = cache_path(home);
    if let Some(parent) = target.parent() {
        fs::create_dir_all(parent)?;
    }
    let contents = serde_json::to_vec(&Cache {
        version: CACHE_VERSION,
        snapshot,
    })?;
    let temp = target.with_extension(format!("json.{}.tmp", std::process::id()));
    let result = fs::write(&temp, contents).and_then(|()| fs::rename(&temp, &target));
    if result.is_err() {
        let _ = fs::remove_file(temp);
    }
    result
}

pub fn cached_rows(home: &Path, cached: &Snapshot) -> Vec<Row> {
    let (queue, _) = queue_location(home);
    let Ok(contents) = fs::read(&queue) else {
        return Vec::new();
    };
    if format!("{:x}", Sha256::digest(&contents)) != cached.hash {
        return Vec::new();
    }
    cached
        .rows
        .iter()
        .filter(|row| row.ready() && fs::symlink_metadata(&row.path).is_ok())
        .cloned()
        .collect()
}

impl Row {
    pub fn ready(&self) -> bool {
        self.state == "ready"
    }

    pub fn label(&self) -> &'static str {
        match self.state.as_str() {
            "ready" => "削除可",
            "missing" => "実体なし",
            "unverified" => "未確認",
            _ => "要確認",
        }
    }

    pub fn role(&self) -> &str {
        self.reason
            .as_deref()
            .map(str::trim)
            .filter(|role| !role.is_empty())
            .unwrap_or("削除待ち")
    }

    pub fn description(&self) -> String {
        let mut text = format!(
            "{}\r\n\r\n{}",
            self.path,
            self.detail.as_deref().unwrap_or(self.label())
        );
        text.push_str(&format!("\r\n\r\n登録時の容量　{} バイト", self.bytes));
        if let Some(size) = &self.current {
            text.push_str(&format!("\r\n現在の容量　{} バイト", size.bytes));
        }
        for (label, value) in [("登録理由", &self.reason), ("確認根拠", &self.evidence)] {
            if let Some(value) = value.as_deref().filter(|text| !text.trim().is_empty()) {
                text.push_str(&format!("\r\n\r\n{label}　{value}"));
            }
        }
        text
    }
}

fn powershell() -> PathBuf {
    PathBuf::from(std::env::var_os("SystemRoot").unwrap_or_else(|| r"C:\Windows".into()))
        .join(r"System32\WindowsPowerShell\v1.0\powershell.exe")
}

fn hex(value: &str, len: usize) -> bool {
    value.len() == len
        && value
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

pub fn read(home: &Path, known: &[Key]) -> Result<Delta, &'static str> {
    let script = home.join("delWork.ps1");
    let (queue, explicit) = queue_location(home);
    let queue_arg = if explicit {
        format!(" -QueuePath '{}'", queue.to_string_lossy().replace('\'', "''"))
    } else {
        String::new()
    };
    let command = format!(
        "[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false); & '{}' -List -Json -Snapshot -PruneMissing -Delta -Known ([Console]::In.ReadToEnd()){queue_arg}",
        script.to_string_lossy().replace('\'', "''")
    );
    let utf16: Vec<u8> = command.encode_utf16().flat_map(u16::to_le_bytes).collect();
    let input = serde_json::to_vec(known).map_err(|_| "確認済みの一覧を読み取れませんでした")?;
    let child = Command::new(powershell())
        .args([
            "-NoProfile",
            "-NonInteractive",
            "-EncodedCommand",
            &STANDARD.encode(utf16),
        ])
        .creation_flags(CREATE_NO_WINDOW)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|_| "削除待ちを開けませんでした")?;
    let output = read_scan_output(child, &input, 45_000)?;
    let data: Delta =
        serde_json::from_slice(&output).map_err(|_| "削除待ちの応答を読み取れませんでした")?;
    if !hex(&data.hash, 64) {
        return Err("削除待ちの応答を読み取れませんでした");
    }
    Ok(data)
}

fn read_scan_output(
    mut child: Child,
    input: &[u8],
    timeout_ms: u32,
) -> Result<Vec<u8>, &'static str> {
    let mut stdin = child.stdin.take().expect("piped stdin");
    let mut stdout = child.stdout.take().expect("piped stdout");
    let failure = "削除待ちを確認できませんでした";
    thread::scope(|scope| {
        let send = scope.spawn(move || stdin.write_all(input));
        let read = scope.spawn(move || {
            let mut output = Vec::new();
            stdout.read_to_end(&mut output)?;
            Ok::<_, std::io::Error>(output)
        });
        let wait = unsafe { WaitForSingleObject(child.as_raw_handle(), timeout_ms) };
        if wait != WAIT_OBJECT_0 {
            let _ = child.kill();
            let _ = child.wait();
            return Err(if wait == WAIT_TIMEOUT {
                "確認に時間がかかっています。まもなく再試行します"
            } else {
                failure
            });
        }
        if !child.wait().map_err(|_| failure)?.success()
            || send.join().map_err(|_| failure)?.is_err()
        {
            return Err(failure);
        }
        read.join().map_err(|_| failure)?.map_err(|_| failure)
    })
}

fn approval_parameters(home: &Path, hash: &str, ids: &[String]) -> Result<String, &'static str> {
    let unique: HashSet<_> = ids.iter().collect();
    if !hex(hash, 64)
        || ids.is_empty()
        || ids.iter().any(|id| !hex(id, 12))
        || unique.len() != ids.len()
    {
        return Err("削除対象を確認し直してください");
    }
    let (queue, _) = queue_location(home);
    let bytes = fs::read(&queue).map_err(|_| "削除待ちを開けませんでした")?;
    if format!("{:x}", Sha256::digest(bytes)) != hash {
        return Err("削除待ちが更新されました。再確認してください");
    }
    Ok(format!(
        "-NoProfile -WindowStyle Hidden -File \"{}\" -Apply -TrayApply -QueueHash {hash} -SelectedIds {} -QueuePath \"{}\"",
        home.join("delWork.ps1").display(),
        ids.join(","),
        queue.display()
    ))
}

pub fn apply(home: &Path, hash: &str, ids: &[String]) -> Result<(), &'static str> {
    let params = approval_parameters(home, hash, ids)?;
    let file = crate::wide(&powershell().to_string_lossy());
    let args = crate::wide(&params);
    let mut info = SHELLEXECUTEINFOW {
        cbSize: size_of::<SHELLEXECUTEINFOW>() as u32,
        fMask: SEE_MASK_NOCLOSEPROCESS | SEE_MASK_NOASYNC | SEE_MASK_FLAG_NO_UI,
        lpVerb: windows_sys::w!("runas"),
        lpFile: file.as_ptr(),
        lpParameters: args.as_ptr(),
        nShow: SW_HIDE,
        ..Default::default()
    };
    unsafe {
        if ShellExecuteExW(&mut info) == 0 {
            return Err(if GetLastError() == ERROR_CANCELLED {
                "キャンセルしました"
            } else {
                "Windowsの確認を開けませんでした"
            });
        }
        if info.hProcess.is_null() {
            return Err("削除処理を確認できませんでした");
        }
        let wait = WaitForSingleObject(info.hProcess, INFINITE);
        let mut exit = 1;
        let result = GetExitCodeProcess(info.hProcess, &mut exit);
        CloseHandle(info.hProcess);
        match (wait == WAIT_OBJECT_0 && result != 0, exit) {
            (true, 0) => Ok(()),
            (true, 2) => Err("一部を削除できませんでした"),
            _ => Err("削除処理を確認できませんでした。再確認してください"),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scan_times_out_if_powershell_stops_responding() {
        let child = Command::new(powershell())
            .args(["-NoProfile", "-Command", "Start-Sleep -Seconds 5"])
            .creation_flags(CREATE_NO_WINDOW)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        assert_eq!(
            read_scan_output(child, b"", 250),
            Err("確認に時間がかかっています。まもなく再試行します")
        );
    }

    #[test]
    fn invalid_selection_is_rejected_before_queue_access() {
        let hash = "a".repeat(64);
        let path = Path::new("unused");
        let id = "1".repeat(12);
        for ids in [vec![], vec!["wrong".into()], vec![id.clone(), id]] {
            assert_eq!(
                approval_parameters(path, &hash, &ids),
                Err("削除対象を確認し直してください")
            );
        }
    }
}
