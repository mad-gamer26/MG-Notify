//! Notification priorities, as Prowl numbers them (-2 to 2), with names.
//!
//! - -2 lowest: kept in the list only; no push, no sound, not unread.
//! - -1 low: delivered quietly (iOS "passive": no sound, no screen wake).
//! - 0 normal.
//! - 1 time-sensitive: breaks through Focus.
//! - 2 critical: also through silent mode, on devices that turned Critical
//!   Alerts on; elsewhere it arrives as time-sensitive.

use std::collections::{HashMap, VecDeque};
use std::sync::{LazyLock, Mutex};

pub const LOWEST: i64 = -2;
pub const LOW: i64 = -1;
pub const NORMAL: i64 = 0;
pub const TIME_SENSITIVE: i64 = 1;
pub const CRITICAL: i64 = 2;

pub const INVALID: &str = "priority must be -2 to 2, or one of lowest, low, normal, time-sensitive or critical";

/// The priority a sender asked for; missing or empty is normal.
pub fn parse(value: Option<&str>) -> Result<i64, &'static str> {
    let Some(raw) = value.map(str::trim).filter(|v| !v.is_empty()) else { return Ok(NORMAL) };
    if let Ok(n) = raw.parse::<i64>() {
        return if (LOWEST..=CRITICAL).contains(&n) { Ok(n) } else { Err(INVALID) };
    }
    let word: String = raw.to_lowercase().chars().filter(|c| c.is_ascii_alphanumeric()).collect();
    match word.as_str() {
        "lowest" | "verylow" | "silent" => Ok(LOWEST),
        "low" | "moderate" | "passive" | "quiet" => Ok(LOW),
        "normal" | "default" | "active" => Ok(NORMAL),
        "high" | "timesensitive" | "urgent" => Ok(TIME_SENSITIVE),
        "critical" | "emergency" => Ok(CRITICAL),
        _ => Err(INVALID),
    }
}

/// Critical notifications an account may send in an hour; past that they
/// arrive as time-sensitive, so a runaway script can't keep sounding alarms.
pub const CRITICAL_PER_HOUR: usize = 30;

static CRITICAL_SENT: LazyLock<Mutex<HashMap<String, VecDeque<i64>>>> = LazyLock::new(Default::default);

/// Counts a critical notification for the account; false when it's over the limit.
pub fn allow_critical(account_id: &str, now: i64) -> bool {
    let mut sent = CRITICAL_SENT.lock().unwrap_or_else(|p| p.into_inner());
    let times = sent.entry(account_id.to_string()).or_default();
    while times.front().is_some_and(|t| now - t >= 3600) {
        times.pop_front();
    }
    if times.len() >= CRITICAL_PER_HOUR {
        return false;
    }
    times.push_back(now);
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_numbers_and_words() {
        assert_eq!(parse(None), Ok(0));
        assert_eq!(parse(Some(" ")), Ok(0));
        assert_eq!(parse(Some("2")), Ok(2));
        assert_eq!(parse(Some("-2")), Ok(-2));
        assert_eq!(parse(Some("Time-Sensitive")), Ok(1));
        assert_eq!(parse(Some("time_sensitive")), Ok(1));
        assert_eq!(parse(Some("Emergency")), Ok(2));
        assert_eq!(parse(Some("very low")), Ok(-2));
        assert_eq!(parse(Some("passive")), Ok(-1));
        assert_eq!(parse(Some("3")), Err(INVALID));
        assert_eq!(parse(Some("loud")), Err(INVALID));
    }

    #[test]
    fn critical_limit() {
        let account = "limit-test";
        for _ in 0..CRITICAL_PER_HOUR {
            assert!(allow_critical(account, 1000));
        }
        assert!(!allow_critical(account, 1000));
        assert!(allow_critical(account, 1000 + 3600));
    }
}
