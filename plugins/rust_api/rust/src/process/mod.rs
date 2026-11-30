#[cfg(windows)]
mod windows;

use std::fmt::Write;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RunningProcess {
    pub pid: u32,
    pub name: String,
    pub executable_path: String,
}

pub fn list_running_processes() -> Vec<RunningProcess> {
    #[cfg(windows)]
    {
        windows::list_running_processes()
    }
    #[cfg(not(windows))]
    {
        Vec::new()
    }
}

pub fn next_path_buffer_capacity(current: usize) -> Option<usize> {
    const MAX_EXTENDED_PATH: usize = 32768;
    if current < MAX_EXTENDED_PATH {
        Some((current * 2).min(MAX_EXTENDED_PATH))
    } else {
        None
    }
}

pub fn serialize_processes_json(processes: &[RunningProcess]) -> String {
    let mut out = String::from("[");
    for (index, item) in processes.iter().enumerate() {
        if index > 0 {
            out.push(',');
        }
        let _ = write!(out, "{{\"pid\":{},\"name\":\"", item.pid);
        push_escaped_json(&mut out, &item.name);
        out.push_str("\",\"executablePath\":\"");
        push_escaped_json(&mut out, &item.executable_path);
        out.push_str("\"}");
    }
    out.push(']');
    out
}

fn push_escaped_json(out: &mut String, input: &str) {
    for ch in input.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => {
                let _ = write!(out, "\\u{:04x}", c as u32);
            }
            c => out.push(c),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn buffer_expansion_reaches_32768_limit() {
        let mut cap = 260usize;
        let mut steps = vec![cap];
        while let Some(next) = next_path_buffer_capacity(cap) {
            steps.push(next);
            cap = next;
        }
        assert_eq!(steps, vec![260, 520, 1040, 2080, 4160, 8320, 16640, 32768]);
    }

    #[test]
    fn serializes_windows_paths_with_spaces_and_unicode() {
        let items = vec![RunningProcess {
            pid: 4242,
            name: "WeChat.exe".to_string(),
            executable_path: r"C:\Program Files\微信\WeChat.exe".to_string(),
        }];
        let json = serialize_processes_json(&items);
        let parsed: serde_json::Value = serde_json::from_str(&json).unwrap();
        assert_eq!(parsed[0]["pid"], 4242);
        assert_eq!(parsed[0]["name"], "WeChat.exe");
        assert_eq!(
            parsed[0]["executablePath"],
            r"C:\Program Files\微信\WeChat.exe"
        );
    }
}
