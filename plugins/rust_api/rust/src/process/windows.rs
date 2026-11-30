use super::{RunningProcess, next_path_buffer_capacity};
use std::mem::{size_of, zeroed};
use windows_sys::Win32::Foundation::{
    CloseHandle, ERROR_INSUFFICIENT_BUFFER, GetLastError, HANDLE, INVALID_HANDLE_VALUE, MAX_PATH,
};
use windows_sys::Win32::System::Diagnostics::ToolHelp::{
    CreateToolhelp32Snapshot, PROCESSENTRY32W, Process32FirstW, Process32NextW, TH32CS_SNAPPROCESS,
};
use windows_sys::Win32::System::Threading::{
    OpenProcess, PROCESS_NAME_WIN32, PROCESS_QUERY_LIMITED_INFORMATION, QueryFullProcessImageNameW,
};

struct HandleGuard(HANDLE);

impl Drop for HandleGuard {
    fn drop(&mut self) {
        if !self.0.is_null() && self.0 != INVALID_HANDLE_VALUE {
            // SAFETY: HandleGuard owns a valid kernel handle from Win32 APIs.
            unsafe {
                CloseHandle(self.0);
            }
        }
    }
}

pub fn list_running_processes() -> Vec<RunningProcess> {
    // SAFETY: TH32CS_SNAPPROCESS with pid 0 enumerates current processes.
    let snapshot = unsafe { CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0) };
    if snapshot == INVALID_HANDLE_VALUE || snapshot.is_null() {
        return Vec::new();
    }
    let _snapshot_guard = HandleGuard(snapshot);

    let mut entry: PROCESSENTRY32W = unsafe { zeroed() };
    entry.dwSize = size_of::<PROCESSENTRY32W>() as u32;

    // SAFETY: `entry` has `dwSize` initialized for Process32FirstW.
    if unsafe { Process32FirstW(snapshot, &mut entry) } == 0 {
        return Vec::new();
    }

    let mut processes = Vec::new();
    loop {
        let pid = entry.th32ProcessID;
        if pid != 0 && pid != 4 {
            if let Some(executable_path) = query_process_image_path(pid) {
                let name = utf16_z_to_string(&entry.szExeFile);
                let resolved_name = if name.is_empty() {
                    file_name_from_path(&executable_path)
                } else {
                    name
                };
                if !resolved_name.is_empty() {
                    processes.push(RunningProcess {
                        pid,
                        name: resolved_name,
                        executable_path,
                    });
                }
            }
        }

        // SAFETY: `snapshot` is valid and `entry.dwSize` remains initialized.
        if unsafe { Process32NextW(snapshot, &mut entry) } == 0 {
            break;
        }
    }

    processes
}

fn query_process_image_path(pid: u32) -> Option<String> {
    // SAFETY: Opening with PROCESS_QUERY_LIMITED_INFORMATION is read-only.
    let handle = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) };
    if handle.is_null() {
        return None;
    }
    let _handle_guard = HandleGuard(handle);

    let mut capacity = MAX_PATH as usize;
    loop {
        let mut buffer = vec![0u16; capacity];
        let mut len = buffer.len() as u32;
        // SAFETY: `buffer` has `len` writable UTF-16 code units.
        let ok = unsafe {
            QueryFullProcessImageNameW(
                handle,
                PROCESS_NAME_WIN32,
                buffer.as_mut_ptr(),
                &mut len,
            )
        };
        if ok != 0 {
            let path = String::from_utf16_lossy(&buffer[..len as usize]);
            return (!path.is_empty()).then_some(path);
        }
        // SAFETY: Reads thread-local Win32 error code from the failed call.
        if unsafe { GetLastError() } != ERROR_INSUFFICIENT_BUFFER {
            return None;
        }
        let Some(next) = next_path_buffer_capacity(capacity) else {
            return None;
        };
        capacity = next;
    }
}

fn utf16_z_to_string(slice: &[u16]) -> String {
    let len = slice.iter().position(|&c| c == 0).unwrap_or(slice.len());
    String::from_utf16_lossy(&slice[..len])
}

fn file_name_from_path(path: &str) -> String {
    path.rsplit(['\\', '/'])
        .next()
        .unwrap_or_default()
        .to_string()
}
