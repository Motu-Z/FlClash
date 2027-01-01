pub fn running_processes_json() -> String {
    let processes = crate::process::list_running_processes();
    crate::process::serialize_processes_json(&processes)
}
