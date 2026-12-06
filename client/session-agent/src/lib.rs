//! Shared server/client terminal engine for the experimental pilot.
use alacritty_terminal::event::{Event, EventListener, WindowSize};
use alacritty_terminal::grid::Dimensions;
use alacritty_terminal::index::{Column, Line};
use alacritty_terminal::term::cell::{Cell, Flags};
use alacritty_terminal::term::{Config, Term, TermMode};
use alacritty_terminal::vte::ansi::{Color, NamedColor, Processor, Rgb};
use serde_json::{json, Value};
use std::ffi::{c_char, CString};
use std::sync::{Arc, Mutex};

pub mod store;
pub mod control;
pub mod wire;

#[derive(Clone, Default)]
struct Events(Arc<Mutex<Vec<Event>>>);
impl EventListener for Events {
    fn send_event(&self, event: Event) {
        if matches!(
            event,
            Event::PtyWrite(_)
                | Event::ColorRequest(..)
                | Event::TextAreaSizeRequest(_)
                | Event::Title(_)
                | Event::ResetTitle
        ) {
            self.0.lock().unwrap().push(event);
        }
    }
}

struct Size(usize, usize);
impl Dimensions for Size {
    fn total_lines(&self) -> usize {
        self.0
    }
    fn screen_lines(&self) -> usize {
        self.0
    }
    fn columns(&self) -> usize {
        self.1
    }
}

pub struct Vt {
    term: Term<Events>,
    processor: Processor,
    events: Events,
    title: String,
}

impl Vt {
    pub fn new(rows: u16, cols: u16, history: usize) -> Self {
        let events = Events::default();
        let config = Config {
            scrolling_history: history.min(2000),
            kitty_keyboard: true,
            ..Config::default()
        };
        Self {
            term: Term::new(
                config,
                &Size(rows.max(1) as usize, cols.max(2) as usize),
                events.clone(),
            ),
            processor: Processor::new(),
            events,
            title: String::new(),
        }
    }
    pub fn rows(&self) -> u16 {
        self.term.screen_lines() as u16
    }
    pub fn cols(&self) -> u16 {
        self.term.columns() as u16
    }
    pub fn alternate(&self) -> bool {
        self.term.mode().contains(TermMode::ALT_SCREEN)
    }
    pub fn resize(&mut self, rows: u16, cols: u16) {
        self.term
            .resize(Size(rows.max(1) as usize, cols.max(2) as usize));
    }
    pub fn feed(&mut self, bytes: &[u8]) -> Vec<u8> {
        self.processor.advance(&mut self.term, bytes);
        let mut replies = Vec::new();
        for event in std::mem::take(&mut *self.events.0.lock().unwrap()) {
            match event {
                Event::PtyWrite(text) => replies.extend(text.as_bytes()),
                Event::ColorRequest(index, reply) => {
                    let color = self.term.colors()[index].unwrap_or_else(|| {
                        if index == NamedColor::Background as usize {
                            Rgb { r: 0, g: 0, b: 0 }
                        } else {
                            Rgb {
                                r: 221,
                                g: 221,
                                b: 221,
                            }
                        }
                    });
                    replies.extend(reply(color).as_bytes());
                }
                Event::TextAreaSizeRequest(reply) => replies.extend(
                    reply(WindowSize {
                        num_lines: self.rows(),
                        num_cols: self.cols(),
                        cell_width: 8,
                        cell_height: 16,
                    })
                    .as_bytes(),
                ),
                Event::Title(title) => self.title = title,
                Event::ResetTitle => self.title.clear(),
                _ => {}
            }
        }
        replies
    }
    fn text_row(&self, row: i32) -> String {
        let mut text = String::new();
        for col in 0..self.term.columns() {
            let cell = &self.term.grid()[Line(row)][Column(col)];
            if cell.flags.contains(Flags::WIDE_CHAR_SPACER) {
                continue;
            }
            text.push(cell.c);
            if let Some(extra) = cell.zerowidth() {
                text.extend(extra);
            }
        }
        text.trim_end().to_owned()
    }
    pub fn visible_row(&self, row: u16) -> String {
        if row >= self.rows() {
            return String::new();
        }
        self.text_row(row as i32)
    }
    pub fn report(&self) -> Value {
        let grid = self.term.grid();
        json!({"engine":"alacritty_terminal-0.26.0", "rows":self.rows(), "cols":self.cols(),
            "cursor":[grid.cursor.point.line.0,grid.cursor.point.column.0],
            "alternate":self.term.mode().contains(TermMode::ALT_SCREEN),
            "modes":self.term.mode().bits(), "title":self.title,
            "screen":(0..self.rows() as i32).map(|r| self.text_row(r)).collect::<Vec<_>>(),
            "history":(-(grid.history_size() as i32)..0).map(|r| self.text_row(r)).collect::<Vec<_>>(),
            "cells":(0..self.rows() as i32).map(|row| (0..self.cols() as usize)
                .map(|col| &grid[Line(row)][Column(col)]).collect::<Vec<_>>()).collect::<Vec<_>>()})
    }
    pub fn snapshot(&self) -> Vec<u8> {
        let mut output = String::from("\x1b[0m\x1b[?25l\x1b[?7l");
        output.push_str(if self.term.mode().contains(TermMode::ALT_SCREEN) {
            "\x1b[?1049h"
        } else {
            "\x1b[?1049l"
        });
        output.push_str("\x1b[2J\x1b[3J\x1b[H");
        // Emit history AND the viewport sequentially so the last history rows
        // are scrolled into the client's history rather than overwritten.
        for row in -(self.term.grid().history_size() as i32)..self.rows() as i32 {
            self.formatted_row(row, &mut output);
            if row + 1 < self.rows() as i32 {
                output.push_str("\x1b[0m\r\n");
            }
        }
        let cursor = self.term.grid().cursor.point;
        output.push_str(&format!(
            "\x1b[0m\x1b[{};{}H",
            cursor.line.0 + 1,
            cursor.column.0 + 1
        ));
        for (flag, code) in [
            (TermMode::LINE_WRAP, 7),
            (TermMode::SHOW_CURSOR, 25),
            (TermMode::APP_CURSOR, 1),
            (TermMode::BRACKETED_PASTE, 2004),
            (TermMode::FOCUS_IN_OUT, 1004),
            (TermMode::MOUSE_REPORT_CLICK, 1000),
            (TermMode::MOUSE_DRAG, 1002),
            (TermMode::MOUSE_MOTION, 1003),
            (TermMode::SGR_MOUSE, 1006),
        ] {
            output.push_str(&format!(
                "\x1b[?{code}{}",
                if self.term.mode().contains(flag) {
                    'h'
                } else {
                    'l'
                }
            ));
        }
        output.into_bytes()
    }
    fn formatted_row(&self, row: i32, output: &mut String) {
        let mut style = String::new();
        for col in 0..self.term.columns() {
            let cell = &self.term.grid()[Line(row)][Column(col)];
            if cell.flags.contains(Flags::WIDE_CHAR_SPACER) {
                continue;
            }
            let next = style_of(cell);
            if next != style {
                output.push_str(&next);
                style = next;
            }
            output.push(cell.c);
            if let Some(extra) = cell.zerowidth() {
                output.extend(extra);
            }
        }
    }
}

fn color_code(color: Color, fg: bool) -> String {
    let prefix = if fg { 38 } else { 48 };
    match color {
        Color::Spec(rgb) => format!("{prefix};2;{};{};{}", rgb.r, rgb.g, rgb.b),
        Color::Indexed(index) => format!("{prefix};5;{index}"),
        Color::Named(name) if (name as u32) < 16 => format!("{prefix};5;{}", name as u32),
        _ => if fg { "39" } else { "49" }.to_owned(),
    }
}
fn style_of(cell: &Cell) -> String {
    let mut codes = vec![
        "0".to_owned(),
        color_code(cell.fg, true),
        color_code(cell.bg, false),
    ];
    for (flag, code) in [
        (Flags::BOLD, "1"),
        (Flags::DIM, "2"),
        (Flags::ITALIC, "3"),
        (Flags::UNDERLINE, "4"),
        (Flags::INVERSE, "7"),
        (Flags::HIDDEN, "8"),
        (Flags::STRIKEOUT, "9"),
    ] {
        if cell.flags.contains(flag) {
            codes.push(code.to_owned());
        }
    }
    format!("\x1b[{}m", codes.join(";"))
}

// Small passive VT client ABI for equal client-side parsing in all benchmark modes.
// Replies are intentionally dropped: server-side emulators own terminal replies.
#[no_mangle]
pub extern "C" fn cc_vt_new(rows: u16, cols: u16) -> *mut Vt {
    if rows == 0 || rows > 256 || cols < 2 || cols > 512 {
        return std::ptr::null_mut();
    }
    Box::into_raw(Box::new(Vt::new(rows, cols, 2000)))
}
#[no_mangle]
pub unsafe extern "C" fn cc_vt_feed(vt: *mut Vt, data: *const u8, len: usize) -> i32 {
    if vt.is_null() || data.is_null() || len > 16 * 1024 * 1024 {
        return -1;
    }
    (*vt).feed(std::slice::from_raw_parts(data, len));
    0
}
#[no_mangle]
pub unsafe extern "C" fn cc_vt_resize(vt: *mut Vt, rows: u16, cols: u16) -> i32 {
    if vt.is_null() || rows == 0 || rows > 256 || cols < 2 || cols > 512 {
        return -1;
    }
    (*vt).resize(rows, cols);
    0
}
#[no_mangle]
pub unsafe extern "C" fn cc_vt_report(vt: *mut Vt) -> *mut c_char {
    if vt.is_null() {
        return std::ptr::null_mut();
    }
    CString::new((*vt).report().to_string()).unwrap().into_raw()
}
#[no_mangle]
pub unsafe extern "C" fn cc_vt_row(vt: *mut Vt, row: u16) -> *mut c_char {
    if vt.is_null() {
        return std::ptr::null_mut();
    }
    CString::new((*vt).visible_row(row).replace('\0', " "))
        .unwrap()
        .into_raw()
}
#[no_mangle]
pub unsafe extern "C" fn cc_vt_string_free(value: *mut c_char) {
    if !value.is_null() {
        drop(CString::from_raw(value));
    }
}
#[no_mangle]
pub unsafe extern "C" fn cc_vt_free(vt: *mut Vt) {
    if !vt.is_null() {
        drop(Box::from_raw(vt));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn real_vt_modes_unicode_alternate_grid_and_detached_query_replies() {
        let mut vt = Vt::new(4, 20, 20);
        vt.feed("\x1b[2J\x1b[Hprimary 界e\u{301}".as_bytes());
        let primary = vt.report()["screen"].clone();
        vt.feed(b"\x1b[?1049h\x1b[2J\x1b[2;3H\x1b[38;2;1;2;3mALT\x1b[?2004h");
        assert!(vt.alternate());
        assert_eq!(vt.report()["screen"][1], "  ALT");
        assert_eq!(vt.feed(b"\x1b[6n"), b"\x1b[2;6R");
        assert!(!vt.feed(b"\x1b[c").is_empty());
        let snapshot = vt.snapshot();
        let mut client = Vt::new(4, 20, 20);
        client.feed(&snapshot);
        assert_eq!(client.report()["screen"], vt.report()["screen"]);
        assert_eq!(client.report()["cursor"], vt.report()["cursor"]);
        vt.feed(b"\x1b[?1049l");
        assert_eq!(vt.report()["screen"], primary);
    }
    #[test]
    fn split_utf8_and_escape_sequences_restore_identically() {
        let parts = [
            b"A\x1b[3".as_slice(),
            b"1m\xe7\x95",
            b"\x8c\x1b[0m\r\nsecond",
        ];
        let mut original = Vt::new(3, 12, 20);
        for part in parts {
            original.feed(part);
        }
        let mut replay = Vt::new(3, 12, 20);
        for byte in parts.concat() {
            replay.feed(&[byte]);
        }
        assert_eq!(replay.report(), original.report());
    }
}
