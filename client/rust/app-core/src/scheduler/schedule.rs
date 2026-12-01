use chrono::{Datelike, Days, LocalResult, TimeZone, Utc};
use chrono_tz::Tz;

enum Schedule {
    Reboot,
    Calendar { fields: [u64; 5], day_star: bool },
}

fn field(text: &str, index: usize) -> Option<u64> {
    let (min, max) = [(0, 59), (0, 23), (1, 31), (1, 12), (0, 7)][index];
    let number = |value: &str| -> Option<u32> {
        let v = match index {
            3 => [
                "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec",
            ]
            .iter()
            .position(|n| value.eq_ignore_ascii_case(n))
            .map(|n| n as u32 + 1),
            4 => ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]
                .iter()
                .position(|n| value.eq_ignore_ascii_case(n))
                .map(|n| n as u32),
            _ => None,
        }
        .or_else(|| {
            value
                .bytes()
                .all(|b| b.is_ascii_digit())
                .then(|| value.parse().ok())
                .flatten()
        })?;
        (min..=max).contains(&v).then_some(v)
    };
    let mut bits = 0;
    for part in text.split(',') {
        let (range, step) = match part.split_once('/') {
            Some((r, s)) if s.bytes().all(|b| b.is_ascii_digit()) => (r, s.parse::<u32>().ok()?),
            Some(_) => return None,
            None => (part, 1),
        };
        if step == 0 {
            return None;
        }
        let (start, end) = if range == "*" {
            (min, max)
        } else if let Some((a, b)) = range.split_once('-') {
            (number(a)?, number(b)?)
        } else if !part.contains('/') {
            let n = number(range)?;
            (n, n)
        } else {
            return None;
        };
        if start > end {
            return None;
        }
        for n in (start..=end).step_by(step as usize) {
            bits |= 1u64 << if index == 4 && n == 7 { 0 } else { n };
        }
    }
    Some(bits)
}

fn parse(expr: &str) -> Option<Schedule> {
    if expr.len() > 256
        || !expr
            .bytes()
            .all(|b| b.is_ascii_graphic() || matches!(b, b' ' | b'\t'))
    {
        return None;
    }
    let expanded = match expr.trim() {
        "@reboot" => return Some(Schedule::Reboot),
        "@annually" | "@yearly" => "0 0 1 1 *",
        "@monthly" => "0 0 1 * *",
        "@weekly" => "0 0 * * 0",
        "@daily" | "@midnight" => "0 0 * * *",
        "@hourly" => "0 * * * *",
        s => s,
    };
    let parts: [&str; 5] = expanded
        .split_ascii_whitespace()
        .collect::<Vec<_>>()
        .try_into()
        .ok()?;
    let mut fields = [0; 5];
    for (i, p) in parts.iter().enumerate() {
        fields[i] = field(p, i)?;
    }
    Some(Schedule::Calendar {
        fields,
        day_star: parts[2].starts_with('*') || parts[4].starts_with('*'),
    })
}

pub(super) fn valid(expression: &str) -> bool {
    parse(expression).is_some()
}

pub(super) fn preview(expression: &str, zone: &str, after: i64) -> serde_json::Value {
    use serde_json::json;
    let Some(schedule) = parse(expression) else {
        return json!({"valid":false});
    };
    let Schedule::Calendar {
        fields: f,
        day_star,
    } = schedule
    else {
        return json!({"valid":true,"reboot":true});
    };
    let Some((tz, now)) = zone
        .parse::<Tz>()
        .ok()
        .zip(Utc.timestamp_opt(after, 0).single())
    else {
        return json!({"valid":true,"unknown_zone":true});
    };
    let mut date = now.with_timezone(&tz).date_naive();
    let mut times = Vec::new();
    let has = |i: usize, n: u32| f[i] & (1u64 << n) != 0;
    for _ in 0..(366 * 16) {
        let dom = has(2, date.day());
        let dow = has(4, date.weekday().num_days_from_sunday());
        if has(3, date.month()) && if day_star { dom && dow } else { dom || dow } {
            let mut candidates = Vec::new();
            for hour in (0..24).filter(|h| has(1, *h)) {
                for minute in (0..60).filter(|m| has(0, *m)) {
                    let local = date.and_hms_opt(hour, minute, 0).unwrap();
                    match tz.from_local_datetime(&local) {
                        LocalResult::Single(t) => candidates.push(t),
                        LocalResult::Ambiguous(a, b) => candidates.extend([a, b]),
                        LocalResult::None => (),
                    }
                }
            }
            candidates.sort_unstable();
            for time in candidates.into_iter().filter(|t| t.timestamp() > after) {
                times.push(time.format("%Y-%m-%d %H:%M %Z").to_string());
                if times.len() == 3 {
                    return json!({"valid":true,"times":times});
                }
            }
        }
        let Some(next) = date.checked_add_days(Days::new(1)) else {
            break;
        };
        date = next;
    }
    json!({"valid":true,"times":times})
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn classic_day_or_and_weekday_alias() {
        let t = preview("30 9 10 JAN mon", "UTC", 1735689600);
        assert_eq!(t["times"][0], "2025-01-06 09:30 UTC");
        assert_eq!(t["times"][1], "2025-01-10 09:30 UTC");
        assert_eq!(
            preview("@weekly", "UTC", 1735689600)["times"],
            preview("0 0 * * 7", "UTC", 1735689600)["times"]
        );
        for s in [
            "*/0 * * * *",
            "0 25 * * *",
            "* * * * *\n@reboot",
            "0 0 ? * MON",
        ] {
            assert!(!valid(s));
        }
    }
    #[test]
    fn accounts_for_server_timezone_during_dst_transition() {
        let t = preview("30 2 * * *", "Europe/Berlin", 1743192000);
        let times = t["times"].as_array().unwrap();
        assert!(
            times
                .iter()
                .all(|t| !t.as_str().unwrap().starts_with("2025-03-30"))
        );
        assert!(times.iter().any(|t| t.as_str().unwrap().contains("CEST")));
    }
}
