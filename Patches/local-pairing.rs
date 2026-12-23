// The app installs its socket validator only during an explicit Settings handoff.
// Discovery alone must never accept an enrollment.
use std::sync::Mutex;
type Check = extern "C" fn(i32) -> i32;
static CHECK: Mutex<Option<Check>> = Mutex::new(None);

#[unsafe(no_mangle)]
pub extern "C" fn skyphone_pairing_validator(check: Option<Check>) {
    *CHECK.lock().unwrap() = check;
}

pub fn permitted(stream: &tokio::net::TcpStream) -> bool {
    use std::os::fd::AsRawFd;
    CHECK.lock().unwrap().is_some_and(|check| check(stream.as_raw_fd()) == 1)
}
