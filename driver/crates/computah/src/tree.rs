use std::collections::HashMap;

use serde::{Deserialize, Serialize};

use crate::policy::{blocked_menu_item_reason, is_password_node, is_sensitive_input_field, plain_label};
use crate::protocol::{ElementSummary, Rect, RootKind};

pub const MAX_LABEL_CHARS: usize = 240;
pub const MAX_VALUE_CHARS: usize = 2_000;
pub const MAX_ROLE_CHARS: usize = 48;
/// Compact boolean/tri-state accessibility flags.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct AxFlags {
    pub enabled: bool,
    pub focused: bool,
    pub selected: bool,
    pub settable: bool,
    pub checked: Option<bool>,
    pub secure: bool,
    #[serde(default)]
    pub sensitive: bool,
    pub scrollable: bool,
    pub expanded: Option<bool>,
}

/// One accessibility node.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AxNode {
    pub id: u32,
    pub parent_id: Option<u32>,
    pub depth: usize,
    pub role: String,
    pub label: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bounds: Option<Rect>,
    pub flags: AxFlags,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub shortcut: Option<String>,
}

/// Captured accessibility tree snapshot for a window or open menu.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AxTree {
    pub root_kind: RootKind,
    pub window_id: u64,
    pub title: String,
    pub bounds: Rect,
    pub nodes: Vec<AxNode>,
}

/// Deterministic element token pinned to `(window_id, node_id, role, label)`.
#[must_use]
pub fn make_element_token(window_id: u64, node_id: u32, role: &str, label: &str) -> String {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for byte in window_id
        .to_le_bytes()
        .into_iter()
        .chain(node_id.to_le_bytes())
        .chain(role.as_bytes().iter().copied())
        .chain([0xff])
        .chain(label.as_bytes().iter().copied())
    {
        hash ^= u64::from(byte);
        hash = hash.wrapping_mul(0x0100_0000_01b3);
    }
    format!("el-{node_id}-{hash:012x}")
}

fn node_flag_tokens(node: &AxNode, secure: bool) -> Vec<String> {
    let mut flags = Vec::new();
    if !node.flags.enabled {
        flags.push("disabled".to_string());
    }
    if node.flags.focused {
        flags.push("focused".to_string());
    }
    if node.flags.selected {
        flags.push("selected".to_string());
    }
    if node.flags.settable {
        flags.push("settable".to_string());
    }
    if let Some(checked) = node.flags.checked {
        flags.push(if checked { "checked" } else { "unchecked" }.to_string());
    }
    if secure {
        flags.push("secure".to_string());
    }
    if node.flags.scrollable {
        flags.push("scrollable".to_string());
    }
    if let Some(expanded) = node.flags.expanded {
        flags.push(if expanded { "expanded" } else { "collapsed" }.to_string());
    }
    flags
}

fn node_verbs(node: &AxNode, blocked_by_policy: bool) -> Vec<String> {
    if blocked_by_policy || !node.flags.enabled {
        return Vec::new();
    }
    let role = normalize_role_token(&node.role);
    let mut verbs: Vec<&'static str> = Vec::new();
    let push = |list: &mut Vec<&'static str>, v: &'static str| {
        if !list.contains(&v) {
            list.push(v);
        }
    };

    let has_bounds = node.bounds.is_some();
    let is_text = matches!(
        role.as_str(),
        "textfield"
            | "text_field"
            | "textarea"
            | "text_area"
            | "searchfield"
            | "search_field"
            | "combobox"
            | "combo_box"
            | "entry"
            | "edit"
            | "document_text"
            | "datefield"
            | "date_field"
    ) || (node.flags.settable
        && matches!(
            role.as_str(),
            "control"
                | "text"
                | "spin_button"
                | "document"
                | "paragraph"
                | "heading"
                | "section"
                | "table_cell"
                | "cell"
        ));
    let is_checkable = node.flags.checked.is_some()
        || matches!(
            role.as_str(),
            "checkbox" | "check_box" | "switch" | "togglebutton" | "toggle_button" | "radiobutton" | "radio_button"
        );
    let is_selectable = matches!(
        role.as_str(),
        "popupbutton"
            | "pop_up_button"
            | "combobox"
            | "combo_box"
            | "menubutton"
            | "menu_button"
            | "radiobutton"
            | "radio_button"
            | "tabgroup"
            | "tab_group"
            | "page_tab"
            | "tab"
            | "listitem"
            | "list_item"
            | "option"
    );
    let is_clickable = is_text
        || is_checkable
        || is_selectable
        || matches!(
            role.as_str(),
            "button"
                | "push_button"
                | "link"
                | "menuitem"
                | "menu_item"
                | "menubaritem"
                | "menu_bar_item"
                | "cell"
                | "row"
                | "table_cell"
                | "table_row"
                | "disclosuretriangle"
                | "disclosure_triangle"
                | "slider"
                | "stepper"
                | "incrementor"
                | "image"
                | "statictext"
                | "static_text"
                | "group"
        );

    if is_clickable || has_bounds {
        push(&mut verbs, "click");
    }
    if is_text {
        push(&mut verbs, "type");
        push(&mut verbs, "press");
    } else if matches!(
        role.as_str(),
        "table" | "outline" | "list" | "row" | "cell" | "window" | "sheet" | "dialog" | "tree" | "tree_table"
    ) || node.flags.focused
    {
        push(&mut verbs, "press");
    }
    if is_checkable {
        push(&mut verbs, "check");
    }
    if is_selectable {
        push(&mut verbs, "select");
    }
    if node.flags.expanded.is_some() {
        push(&mut verbs, "expand");
        push(&mut verbs, "collapse");
    }
    // Wheel input is aimed at a point, which may be on a child of the actual scroller.
    // Compact reads omit coordinates; the native driver resolves and fences the point at dispatch.
    push(&mut verbs, "scroll");
    push(&mut verbs, "hover");
    push(&mut verbs, "drag");
    verbs.into_iter().map(ToString::to_string).collect()
}

/// Build pinned element summaries from an `AxTree` carrying canonical depth, value, flags, verbs, and secondary actions.
#[must_use]
pub fn summarize_elements(tree: &AxTree) -> Vec<ElementSummary> {
    let tables: HashMap<_, _> = tree
        .nodes
        .iter()
        .filter(|node| matches!(node.role.as_str(), "AXTable" | "AXGrid") && !node.label.is_empty())
        .map(|node| (node.id, &node.label))
        .collect();
    let parents: HashMap<u32, u32> =
        tree.nodes.iter().filter_map(|node| node.parent_id.map(|p| (node.id, p))).collect();
    let enclosing_table = |start_parent: Option<u32>| -> Option<&String> {
        let mut cur = start_parent;
        for _ in 0..8 {
            let pid = cur?;
            if let Some(&label) = tables.get(&pid) {
                return Some(label);
            }
            cur = parents.get(&pid).copied();
        }
        None
    };
    tree.nodes
        .iter()
        .map(|node| {
            let clean_role = plain_label(&node.role, MAX_ROLE_CHARS);
            let clean = plain_label(&node.label, MAX_LABEL_CHARS);
            let secure = is_password_node(&clean_role, node.flags.secure);
            let sensitive = node.flags.sensitive
                || is_sensitive_input_field(&clean_role, &node.label, node.flags.settable)
                || is_sensitive_input_field(&clean_role, &clean, node.flags.settable);
            let hide_value = secure || sensitive;
            let value = if hide_value {
                Some("[redacted]".to_string())
            } else {
                node.value.as_deref().map(|v| plain_label(v, MAX_VALUE_CHARS)).filter(|v| !v.is_empty())
            };
            let shortcut = node.shortcut.as_deref().map(|sc| plain_label(sc, 32)).filter(|sc| !sc.is_empty());
            let menu_blocked = blocked_menu_item_reason(&clean_role, &node.label, node.shortcut.as_deref()).is_some()
                || blocked_menu_item_reason(&clean_role, &clean, shortcut.as_deref()).is_some();
            let flags = node_flag_tokens(node, secure);
            let verbs = node_verbs(node, hide_value || menu_blocked);
            ElementSummary {
                element_id: node.id,
                element_token: match enclosing_table(node.parent_id) {
                    Some(table) => {
                        make_element_token(tree.window_id, node.id, &clean_role, &format!("{table}\0{clean}"))
                    }
                    None => make_element_token(tree.window_id, node.id, &clean_role, &clean),
                },
                role: clean_role,
                label: clean,
                depth: node.depth,
                value,
                bounds: node.bounds,
                secure,
                sensitive,
                shortcut,
                flags,
                verbs,
            }
        })
        .collect()
}

fn normalize_role_token(role: &str) -> String {
    let clean = plain_label(role, MAX_ROLE_CHARS);
    let stripped = clean.strip_prefix("AX").or_else(|| clean.strip_prefix("ax")).unwrap_or(&clean).trim();
    if stripped.is_empty() {
        "unknown".to_string()
    } else {
        stripped
            .chars()
            .map(|c| if c.is_whitespace() { '_' } else { c.to_ascii_lowercase() })
            .take(MAX_ROLE_CHARS)
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn editable_rich_text_paragraphs_and_cells_advertise_type_only_when_settable() {
        let make = |role: &str, settable: bool| AxNode {
            id: 1,
            parent_id: None,
            depth: 0,
            role: role.to_string(),
            label: String::new(),
            value: None,
            bounds: None,
            flags: AxFlags { enabled: true, settable, ..AxFlags::default() },
            shortcut: None,
        };
        assert!(node_verbs(&make("paragraph", true), false).iter().any(|v| v == "type"));
        assert!(!node_verbs(&make("paragraph", false), false).iter().any(|v| v == "type"));
        assert!(node_verbs(&make("table cell", true), false).iter().any(|v| v == "type"));
        assert!(!node_verbs(&make("table cell", false), false).iter().any(|v| v == "type"));
    }

    #[test]
    fn summarize_elements_binds_nested_table_descendant_tokens_to_enclosing_table() {
        let build = |table_name: &str| AxTree {
            window_id: 77,
            title: "Sheet".to_string(),
            bounds: Rect { x: 0.0, y: 0.0, width: 800.0, height: 600.0 },
            root_kind: RootKind::Window,
            nodes: vec![
                AxNode {
                    id: 1,
                    parent_id: None,
                    depth: 0,
                    role: "AXTable".to_string(),
                    label: table_name.to_string(),
                    value: None,
                    bounds: None,
                    flags: AxFlags::default(),
                    shortcut: None,
                },
                AxNode {
                    id: 2,
                    parent_id: Some(1),
                    depth: 1,
                    role: "AXRow".to_string(),
                    label: String::new(),
                    value: None,
                    bounds: None,
                    flags: AxFlags::default(),
                    shortcut: None,
                },
                AxNode {
                    id: 3,
                    parent_id: Some(2),
                    depth: 2,
                    role: "AXCell".to_string(),
                    label: String::new(),
                    value: None,
                    bounds: None,
                    flags: AxFlags::default(),
                    shortcut: None,
                },
                AxNode {
                    id: 4,
                    parent_id: Some(3),
                    depth: 3,
                    role: "AXTextField".to_string(),
                    label: "Amount".to_string(),
                    value: None,
                    bounds: None,
                    flags: AxFlags { enabled: true, settable: true, ..AxFlags::default() },
                    shortcut: None,
                },
            ],
        };
        let a = summarize_elements(&build("Budget 2025"));
        let b = summarize_elements(&build("Budget 2026"));
        assert_ne!(
            a[3].element_token, b[3].element_token,
            "nested AXTable -> AXRow -> AXCell -> AXTextField must bind its token to the enclosing table"
        );
    }
}
