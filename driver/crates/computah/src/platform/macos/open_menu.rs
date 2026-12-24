//! The menu-bar menu an app has open, which a look at one of its windows shows instead of the window.

use std::time::Instant;

use super::ax_filters::{
    apply_deadline_timeout, ax_element_pid, copy_ax_bool_or_int, copy_ax_element_array_paged, copy_ax_string,
    copy_ax_ui_element,
};
use super::ax_security::classify_menubar_item;
use super::ffi::{AXUIElementRef, CfRef};

const MAX_SEARCH_NODES: usize = 256;
const MAX_CHILDREN_PER_NODE: usize = 64;

fn same_pid(el: AXUIElementRef, expected_pid: u32) -> bool {
    ax_element_pid(el) == Some(expected_pid)
}

fn consume_budget(budget: &mut usize, el: AXUIElementRef, deadline: Instant) -> bool {
    if *budget == 0 || !apply_deadline_timeout(el, deadline) {
        return false;
    }
    *budget -= 1;
    true
}

fn menu_has_visible_items(menu: AXUIElementRef, deadline: Instant) -> bool {
    if !apply_deadline_timeout(menu, deadline) {
        return false;
    }
    !copy_ax_element_array_paged(menu, "AXVisibleChildren", 1).is_empty()
}

/// Bounded check on `AXMenuBar` children (skipping index 0 / Apple menu) for an open `AXMenu`,
/// returned with the title its window is shown under.
pub(super) fn open_menubar_menu(pid: u32, app_el: AXUIElementRef, deadline: Instant) -> Option<(CfRef, String)> {
    let mut budget = MAX_SEARCH_NODES;
    if !consume_budget(&mut budget, app_el, deadline) {
        return None;
    }
    let bar = copy_ax_ui_element(app_el, "AXMenuBar")?;
    if !same_pid(bar.as_ptr(), pid) || !consume_budget(&mut budget, bar.as_ptr(), deadline) {
        return None;
    }
    for item in
        copy_ax_element_array_paged(bar.as_ptr(), "AXChildren", budget.min(MAX_CHILDREN_PER_NODE)).into_iter().skip(1)
    {
        if !consume_budget(&mut budget, item.as_ptr(), deadline) {
            break;
        }
        if !same_pid(item.as_ptr(), pid) {
            continue;
        }
        let (checked_title, skip) = classify_menubar_item(item.as_ptr(), deadline);
        if skip {
            continue;
        }
        let title = checked_title.unwrap_or_default();
        if !apply_deadline_timeout(item.as_ptr(), deadline) {
            break;
        }
        let item_selected = copy_ax_bool_or_int(item.as_ptr(), "AXSelected") == Some(true);
        if !apply_deadline_timeout(item.as_ptr(), deadline) {
            break;
        }
        for sub in copy_ax_element_array_paged(item.as_ptr(), "AXChildren", 4) {
            if !consume_budget(&mut budget, sub.as_ptr(), deadline) {
                break;
            }
            if same_pid(sub.as_ptr(), pid)
                && copy_ax_string(sub.as_ptr(), "AXRole").as_deref() == Some("AXMenu")
                && (item_selected || menu_has_visible_items(sub.as_ptr(), deadline))
            {
                let title = if title.is_empty() { "Menu".to_string() } else { format!("{title} Menu") };
                return Some((sub, title));
            }
        }
    }
    None
}
