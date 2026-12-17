//! Run only under an isolated X server. Never overwrite the user's clipboard.
#![cfg(target_os = "linux")]

use gtk::prelude::*;
use std::{cell::Cell, rc::Rc};

#[test]
#[ignore = "requires a private Xvfb display"]
fn clipboard_drag_targets_and_menu() {
    assert_eq!(std::env::var("CC_GTK_TEST_DISPLAY").as_deref(), Ok("xvfb"));
    gtk::init().expect("initialize GTK on Xvfb");
    let clipboard = gtk::Clipboard::get(&gdk::Atom::intern("CLIPBOARD"));
    let text = "ConsoleCrypt · буфер · 剪贴板";
    clipboard.set_text(text);
    assert_eq!(clipboard.wait_for_text().as_deref(), Some(text));

    let widget = gtk::EventBox::new();
    let targets = [gtk::TargetEntry::new(
        "text/uri-list",
        gtk::TargetFlags::empty(),
        7,
    )];
    widget.drag_source_set(
        gdk::ModifierType::BUTTON1_MASK,
        &targets,
        gdk::DragAction::COPY,
    );
    widget.drag_dest_set(gtk::DestDefaults::ALL, &targets, gdk::DragAction::COPY);
    let uri = gdk::Atom::intern("text/uri-list");
    assert_eq!(
        widget.drag_source_get_target_list().unwrap().find(&uri),
        Some(7)
    );
    assert_eq!(
        widget.drag_dest_get_target_list().unwrap().find(&uri),
        Some(7)
    );

    let menu = gtk::Menu::new();
    let item = gtk::MenuItem::with_label("Открыть");
    let activated = Rc::new(Cell::new(false));
    let flag = activated.clone();
    item.connect_activate(move |_| flag.set(true));
    menu.append(&item);
    item.emit_by_name::<()>("activate", &[]);
    assert!(activated.get());
}
