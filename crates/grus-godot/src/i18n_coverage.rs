//! Fails when player-facing text in the scenes, scripts or bridge has no
//! Japanese or Traditional Chinese row in `godot/i18n/strings.csv`, or when a
//! translation loses a placeholder. Text that only shows up at runtime is
//! walked by `godot/scenes/i18n_smoke_test.tscn`.

use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::PathBuf;

use grus_sim::catalog::{BuildingKind, ResourceKind, RoomKind, UnitKind};

/// Same in every language: the title, key names and number formats.
const SAME_IN_ALL_LANGUAGES: &[&str] = &["GRUS", "Esc", "Q", "E", "L%d", "%se%d"];

/// `(key, context, blank)` a translation may leave out: the narrow room slot
/// shows the rate beside the room's own icon.
const MAY_DROP: &[(&str, &str, &str)] = &[("+{rate} {resource}/s", "slot", "{resource}")];

/// Scene text that code overwrites before anyone sees it.
const RUNTIME_PLACEHOLDERS: &[&str] = &[
    "ECS bridge initializing…",
    "Attack-move (Q)",
    "Stop (E)",
    "Attack-move: arm, then right-click a ground target (Q)",
    "Stop immediately (E)",
    "Research points toward the 9,000-point victory target",
    "Wave",
    "Range",
    "Markers",
    "Research",
    "Analyze",
    "Start",
    "Restart",
    "Quit",
    "Excavate",
    "— to win",
    "First wave in —",
    "Survive the alien waves",
    "Idle: 0 — Next",
    "Research Center under attack!",
    "UNDERGROUND",
    "Arm a room kind",
];

const TEXT_PROPERTIES: &[&str] = &[
    "text",
    "tooltip_text",
    "accessibility_name",
    "accessibility_description",
    "placeholder_text",
];

/// Dictionary entries in scripts whose value is drawn as text.
const TEXT_KEYS: &[&str] = &["\"caption\":", "\"label\":", "\"short\":"];

type Key = (String, String);

fn repo_dir() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..")
}

/// Minimal RFC 4180 reader: quoted cells, doubled quotes, embedded newlines.
/// LF line ends: a Windows checkout may have CRLF, and the scanners match on
/// "\n".
fn lf(text: &str) -> String {
    text.replace("\r\n", "\n")
}

fn parse_csv(text: &str) -> Vec<Vec<String>> {
    let mut rows = Vec::new();
    let mut row = Vec::new();
    let mut cell = String::new();
    let mut quoted = false;
    let mut chars = text.chars().peekable();
    while let Some(c) = chars.next() {
        match c {
            '"' if quoted && chars.peek() == Some(&'"') => {
                cell.push('"');
                chars.next();
            }
            '"' => quoted = !quoted,
            ',' if !quoted => row.push(std::mem::take(&mut cell)),
            '\r' if !quoted => {}
            '\n' if !quoted => {
                row.push(std::mem::take(&mut cell));
                rows.push(std::mem::take(&mut row));
            }
            _ => cell.push(c),
        }
    }
    if !cell.is_empty() || !row.is_empty() {
        row.push(cell);
        rows.push(row);
    }
    rows
}

/// `(key, context) -> (ja, zh_TW)`.
fn translations() -> HashMap<Key, (String, String)> {
    let path = repo_dir().join("godot/i18n/strings.csv");
    let text = lf(&fs::read_to_string(&path).expect("godot/i18n/strings.csv is readable"));
    let mut rows = parse_csv(&text).into_iter();
    assert_eq!(
        rows.next().expect("strings.csv has a header"),
        ["keys", "?context", "ja", "zh_TW"]
    );
    let mut map = HashMap::new();
    for row in rows {
        assert_eq!(row.len(), 4, "malformed strings.csv row: {row:?}");
        let key = (row[0].clone(), row[1].clone());
        assert!(
            map.insert(key, (row[2].clone(), row[3].clone())).is_none(),
            "duplicate strings.csv row for {:?} [{}]",
            row[0],
            row[1]
        );
    }
    map
}

/// What a translation must keep: the format specifiers in order (GDScript
/// fills them by position), then the `{named}` blanks and BBCode tag names
/// sorted, since those may move.
fn placeholders(text: &str) -> Vec<String> {
    let chars: Vec<char> = text.chars().collect();
    let mut found = Vec::new();
    let mut named = Vec::new();
    let mut i = 0;
    while i < chars.len() {
        match chars[i] {
            '%' => {
                let mut end = i + 1;
                while end < chars.len()
                    && (chars[end].is_ascii_digit() || "-+.".contains(chars[end]))
                {
                    end += 1;
                }
                if end < chars.len() && "sdf%".contains(chars[end]) {
                    found.push(chars[i..=end].iter().collect());
                    i = end;
                }
            }
            '{' | '[' => {
                let close = if chars[i] == '{' { '}' } else { ']' };
                if let Some(length) = chars[i..].iter().position(|c| *c == close) {
                    let tag: String = chars[i..=i + length].iter().collect();
                    // BBCode attributes (alt text) may be translated.
                    named.push(tag.split([' ', '=', ']']).next().unwrap_or("").to_string());
                    i += length;
                }
            }
            _ => {}
        }
        i += 1;
    }
    named.sort();
    found.extend(named);
    found
}

/// Whether `text` holds anything to translate once its blanks are removed.
fn has_words(text: &str) -> bool {
    let mut depth = 0;
    let mut chars = text.chars().peekable();
    while let Some(c) = chars.next() {
        match c {
            '[' | '{' => depth += 1,
            ']' | '}' => depth -= 1,
            '%' => {
                while chars
                    .next_if(|c| c.is_ascii_digit() || "-+.".contains(*c))
                    .is_some()
                {}
                chars.next();
            }
            c if depth == 0 && c.is_ascii_alphabetic() => return true,
            _ => {}
        }
    }
    false
}

fn needs_row(text: &str) -> bool {
    has_words(text) && !SAME_IN_ALL_LANGUAGES.contains(&text)
}

struct Literal {
    value: String,
    /// Source before the opening quote, trailing whitespace trimmed.
    before: String,
    /// Source after the closing quote, leading whitespace trimmed.
    after: String,
    line: String,
}

/// Every `"..."` literal outside comments, with the code around it.
fn literals(source: &str, comment: &str) -> Vec<Literal> {
    let mut found = Vec::new();
    let mut i = 0;
    while i < source.len() {
        let rest = &source[i..];
        if rest.starts_with(comment) {
            i += rest.find('\n').unwrap_or(rest.len());
            continue;
        }
        let c = rest.chars().next().expect("non-empty");
        // GDScript quotes with ' as well. In Rust that starts a char literal,
        // which is skipped so that '"' does not open a string.
        if c == '\'' && comment == "//" {
            i += char_literal_len(rest).unwrap_or(1);
            continue;
        }
        if c != '"' && c != '\'' {
            i += c.len_utf8();
            continue;
        }
        let mut value = String::new();
        let mut length = 1;
        let mut chars = rest[1..].chars();
        while let Some(c) = chars.next() {
            length += c.len_utf8();
            match c {
                end if end == rest.as_bytes()[0] as char => break,
                '\\' => {
                    let escaped = chars.next().expect("escape");
                    length += escaped.len_utf8();
                    value.push(match escaped {
                        'n' => '\n',
                        't' => '\t',
                        other => other,
                    });
                }
                other => value.push(other),
            }
        }
        let line_start = source[..i].rfind('\n').map_or(0, |at| at + 1);
        let line_end = rest[length..]
            .find('\n')
            .map_or(source.len(), |at| i + length + at);
        found.push(Literal {
            value,
            before: source[..i].trim_end().to_string(),
            after: source[i + length..].trim_start().to_string(),
            line: source[line_start..line_end].to_string(),
        });
        i += length;
    }
    found
}

/// The length of the Rust char literal at the start of `rest`, or `None` for a
/// lifetime, which has no closing quote.
fn char_literal_len(rest: &str) -> Option<usize> {
    let mut chars = rest[1..].chars();
    let first = chars.next()?;
    if first == '\\' {
        // Past the escaped character, so '\'' closes on its last quote.
        chars.next()?;
        let close = chars.as_str().find('\'')?;
        return Some(rest.len() - chars.as_str().len() + close + 1);
    }
    (chars.next()? == '\'').then(|| 2 + first.len_utf8())
}

/// Two or more words outside the blanks, and not inline markup such as SVG.
/// Such a literal is treated as player text wherever it sits: appended to a
/// list, passed on or held in a const.
fn is_sentence(text: &str) -> bool {
    let mut depth = 0;
    let outside: String = text
        .chars()
        .filter(|c| match c {
            '[' | '{' => {
                depth += 1;
                false
            }
            ']' | '}' => {
                depth -= 1;
                false
            }
            _ => depth == 0,
        })
        .collect();
    !text.starts_with('<') && outside.split_whitespace().filter(|w| has_words(w)).count() >= 2
}

/// Whether the literal sits inside an `assert` or `push_*` call, which may
/// span lines.
fn is_developer_message(before: &str) -> bool {
    ["assert(", "push_error(", "push_warning("]
        .iter()
        .any(|call| {
            before.rfind(call).is_some_and(|at| {
                // Still open only if the depth never returns to zero.
                let mut depth = 1;
                before[at + call.len()..].chars().all(|c| {
                    match c {
                        '(' => depth += 1,
                        ')' => depth -= 1,
                        _ => {}
                    }
                    depth > 0
                })
            })
        })
}

#[test]
fn rust_char_literals_do_not_open_strings() {
    let source = r#"let q = '"'; fn f<'a, 'b>() {} let e = '\''; say("two words");"#;
    let values: Vec<String> = literals(source, "//")
        .into_iter()
        .map(|literal| literal.value)
        .collect();
    assert_eq!(values, ["two words"]);
}

#[test]
fn developer_exemption_ends_with_the_call() {
    assert!(is_developer_message("assert(size > zero(), "));
    assert!(is_developer_message("push_error(\n\t\"a\" + "));
    assert!(!is_developer_message("assert(a)\n\tparts.append("));
}

/// Whether `before` ends in a call to `name(`, not to a longer identifier.
fn is_call(before: &str, name: &str) -> bool {
    before.strip_suffix('(').is_some_and(|head| {
        head.strip_suffix(name)
            .is_some_and(|head| !head.ends_with(|c: char| c.is_alphanumeric() || c == '_'))
    })
}

fn is_property_assignment(before: &str) -> bool {
    let Some(head) = before.strip_suffix('=') else {
        return false;
    };
    let head = head.trim_end();
    TEXT_PROPERTIES
        .iter()
        .any(|property| head.ends_with(property))
}

/// Whether a script literal ends up on screen: assigned to a text property or
/// a [`TEXT_KEYS`] entry, directly or as the other branch of `a if c else b`.
fn is_shown_text(literal: &Literal) -> bool {
    let before = literal.before.as_str();
    if is_property_assignment(before) || TEXT_KEYS.iter().any(|key| before.ends_with(key)) {
        return true;
    }
    (before.ends_with("else") || before.ends_with("else ("))
        && (TEXT_KEYS.iter().any(|key| literal.line.contains(key))
            || TEXT_PROPERTIES
                .iter()
                .any(|property| literal.line.contains(&format!("{property} = "))))
}

/// The kind in `inline_icon(group, "Kind")`, which names the icon's alt text.
fn is_icon_kind(before: &str) -> bool {
    before
        .strip_suffix("\",")
        .and_then(|head| head.rsplit_once('"'))
        .is_some_and(|(call, _group)| call.trim_end().ends_with("inline_icon("))
}

fn production_files(directory: &str, extension: &str) -> Vec<(String, String)> {
    let mut files = Vec::new();
    for entry in fs::read_dir(repo_dir().join(directory)).expect("godot directory") {
        let path = entry.expect("directory entry").path();
        let name = path.file_name().unwrap().to_string_lossy().into_owned();
        let test_only =
            name.contains("_test.") || name.starts_with("benchmark") || name == "smoke_helpers.gd";
        if path.extension().is_some_and(|found| found == extension) && !test_only {
            let source = fs::read_to_string(&path).expect("readable source");
            files.push((name, lf(&source)));
        }
    }
    files.sort();
    files
}

fn assert_translated(found: Vec<(String, Key)>) {
    let rows = translations();
    let missing: Vec<String> = found
        .into_iter()
        .filter(|(_, key)| !rows.contains_key(key))
        .map(|(origin, (text, context))| format!("{origin}: {text:?} [{context}]"))
        .collect();
    assert!(
        missing.is_empty(),
        "text with no row in godot/i18n/strings.csv:\n{}",
        missing.join("\n")
    );
}

#[test]
fn every_row_translates_both_languages_and_keeps_placeholders() {
    let rows = translations();
    let mut broken = Vec::new();
    for ((key, context), (ja, zh)) in &rows {
        let mut wanted = placeholders(key);
        for (row, row_context, blank) in MAY_DROP {
            if row == key
                && row_context == context
                && let Some(at) = wanted.iter().rposition(|found| found == blank)
            {
                wanted.remove(at);
            }
        }
        for (language, text) in [("ja", ja), ("zh_TW", zh)] {
            if text.trim().is_empty() && !key.trim().is_empty() {
                broken.push(format!("{key:?}: no {language} text"));
            } else if wanted != placeholders(text) {
                broken.push(format!(
                    "{key:?}: {language} changes the placeholders: {text:?}"
                ));
            }
        }
    }
    broken.sort();
    assert!(broken.is_empty(), "{}", broken.join("\n"));
}

#[test]
fn every_scene_text_has_a_row() {
    let mut found = Vec::new();
    let mut seen = HashSet::new();
    for (file, source) in production_files("godot/scenes", "tscn") {
        for literal in literals(&source, ";") {
            if !is_property_assignment(&literal.before) || !needs_row(&literal.value) {
                continue;
            }
            if RUNTIME_PLACEHOLDERS.contains(&literal.value.as_str()) {
                continue;
            }
            if seen.insert(literal.value.clone()) {
                found.push((file.clone(), (literal.value, String::new())));
            }
        }
    }
    assert!(!found.is_empty(), "the scene scan found nothing");
    assert_translated(found);
}

#[test]
fn every_script_text_has_a_row() {
    let mut found = Vec::new();
    let mut unwrapped = Vec::new();
    for (file, source) in production_files("godot/scripts", "gd") {
        // One statement per line, so a continued `else` stays with its property.
        let source = source.replace("\\\n", " ");
        for literal in literals(&source, "#") {
            let key_call = is_call(&literal.before, "tr") || is_call(&literal.before, "I18n.t");
            let context = literal
                .after
                .strip_prefix(',')
                .map(str::trim_start)
                .filter(|_| key_call)
                .and_then(|after| after.strip_prefix('"'))
                .and_then(|after| after.split('"').next())
                .unwrap_or("");
            if key_call {
                found.push((file.clone(), (literal.value, context.to_string())));
                continue;
            }
            if !needs_row(&literal.value) {
                continue;
            }
            let developer_only = literal.value.starts_with("res://")
                || literal.line.contains(".name = ")
                || is_developer_message(&literal.before);
            let formatted = literal.after.starts_with('%') || literal.after.starts_with(".format(");
            if developer_only {
                continue;
            }
            if formatted {
                unwrapped.push(format!("{file}: {:?}", literal.value));
            } else if is_shown_text(&literal) || is_sentence(&literal.value) {
                found.push((file.clone(), (literal.value, String::new())));
            } else if is_icon_kind(&literal.before) {
                let name = crate::display_name(&literal.value);
                found.push((file.clone(), (name, String::new())));
            }
        }
    }
    assert!(
        unwrapped.is_empty(),
        "formatted text that skips tr(), so Godot cannot translate it:\n{}",
        unwrapped.join("\n")
    );
    assert!(!found.is_empty(), "the script scan found nothing");
    assert_translated(found);
}

#[test]
fn every_bridge_sentence_has_a_row() {
    let mut found = Vec::new();
    for (file, source) in [
        ("lib.rs", lf(include_str!("lib.rs"))),
        ("message.rs", lf(include_str!("message.rs"))),
    ] {
        let production = source
            .split("\n#[cfg(test)]\nmod tests")
            .next()
            .unwrap_or(&source);
        for literal in literals(production, "//") {
            if is_call(&literal.before, "Phrase::new") {
                found.push((file.to_string(), (literal.value, String::new())));
            } else if is_call(&literal.before, "Phrase::in_context") {
                let context = literal
                    .after
                    .strip_prefix(',')
                    .and_then(|after| after.trim_start().strip_prefix('"'))
                    .and_then(|after| after.split('"').next())
                    .unwrap_or("");
                found.push((file.to_string(), (literal.value, context.to_string())));
            }
        }
    }
    assert!(!found.is_empty(), "the bridge scan found nothing");

    let words = |origin: &str, text: String| (origin.to_string(), (text, String::new()));
    // Its match is exhaustive, so every reject reason's wording is in its body.
    let lib = lf(include_str!("lib.rs"));
    let reject_text = lib
        .split("\nfn reject_text(")
        .nth(1)
        .and_then(|rest| rest.split("\n}\n").next())
        .expect("lib.rs has reject_text");
    for literal in literals(reject_text, "//") {
        found.push(words("reject_text", literal.value));
    }
    for kind in UnitKind::ALL {
        found.push(words("unit", crate::display_name(&format!("{kind:?}"))));
    }
    for kind in BuildingKind::ALL {
        found.push(words("building", crate::display_name(&format!("{kind:?}"))));
    }
    for kind in RoomKind::ALL {
        found.push(words("room", crate::display_name(&format!("{kind:?}"))));
    }
    for resource in [ResourceKind::Food, ResourceKind::Scrap, ResourceKind::Coal] {
        found.push(words("resource", format!("{resource:?}")));
    }
    found.push(words("resource", "Crystals".to_string()));
    for direction in ["North", "South", "East", "West"] {
        found.push(words("wave direction", direction.to_string()));
    }
    assert_translated(found);
}
