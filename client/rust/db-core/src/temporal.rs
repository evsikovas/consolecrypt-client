//! Text forms shared by the SQL grid, CQL literals and CSV import.
use time::{macros::format_description, Date, OffsetDateTime, PrimitiveDateTime, Time};

pub fn parse_date(s: &str) -> Result<Date, time::error::Parse> {
    Date::parse(
        s,
        format_description!("[year]-[month padding:none]-[day padding:none]"),
    )
}

pub fn parse_clock(s: &str) -> Result<Time, time::error::Parse> {
    Time::parse(s,format_description!("[hour padding:none]:[minute padding:none][optional [:[second padding:none][optional [.[subsecond]]]]]"))
}

pub fn clock(t: Time) -> String {
    let mut text = format!("{:02}:{:02}:{:02}", t.hour(), t.minute(), t.second());
    let n = t.nanosecond();
    if n != 0 {
        let digits = if n.is_multiple_of(1_000_000) {
            3
        } else if n.is_multiple_of(1_000) {
            6
        } else {
            9
        };
        text.push('.');
        text.push_str(&format!("{n:09}")[..digits]);
    }
    text
}

pub fn local(t: PrimitiveDateTime) -> String {
    format!("{} {}", t.date(), clock(t.time()))
}

pub fn with_offset(t: OffsetDateTime) -> String {
    let minutes = t.offset().whole_minutes();
    let sign = if minutes < 0 { '-' } else { '+' };
    format!(
        "{}T{}{sign}{:02}:{:02}",
        t.date(),
        clock(t.time()),
        minutes.abs() / 60,
        minutes.abs() % 60
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn grid_round_trips_clock_and_offset() {
        for value in [
            "00:00:00",
            "01:02:03.120",
            "23:59:59.999999",
            "09:08:07.000000001",
        ] {
            assert_eq!(clock(parse_clock(value).unwrap()), value);
        }
        assert_eq!(clock(parse_clock("08:30").unwrap()), "08:30:00");
        assert!(parse_clock("25:30").is_err());
        let t = time::macros::datetime!(2024-02-29 01:02:03.120 -03:30);
        assert_eq!(with_offset(t), "2024-02-29T01:02:03.120-03:30");
    }
}
