//! The Library screen: a search field and Tag pills over the Sets, one row each.

use std::borrow::Cow;
use std::rc::Rc;

use rune::{Cursor, El, GrowthSpec, ScrollFade, ScrollSpec, col, el, icon, row, text};
use rune_kit::{Button, TextInput};

use crate::App;
use crate::rows::{Place, set_row};
use crate::theme::{self, Look, size};

/// A Library row's height: 8 above, the 40 pt square, 8 below, and the 1 pt between rows.
pub const ROW_H: f32 = 57.0;

/// The Library screen.
pub fn view(s: &App, l: &Look) -> El {
    let lib = &s.library;
    // The search runs once per view: the count, the empty state and the rows share its answer.
    let shown = Rc::new(lib.shown());
    let head = col().w_full().px(size::PAGE_X).pt(12.0).pb(8.0).gap(10.0).child(search(s, l, shown.len())).children(pills(s, l));
    let body = match &lib.sets.data {
        None if lib.sets.busy => l.skeleton("library-loading", 8),
        None => l.empty(
            "library-failed",
            "The Library didn't load",
            lib.sets.error.as_deref().unwrap_or(""),
            Some(Button::new("Try again").on_press(|s: &mut App| s.reload_library()).build(&l.k).key("library-retry")),
        ),
        Some(all) if all.is_empty() => l.empty(
            "library-empty",
            "No Sets yet",
            "Save a YouTube, SoundCloud or Apple Music link, and it shows here.",
            Some(Button::new("Save a Link").icon(&theme::PLUS).on_press(|s: &mut App| s.save_link()).build(&l.k).key("library-save")),
        ),
        Some(_) if shown.is_empty() => l.empty("library-no-match", "No Set matches", "Try fewer words, or another Tag.", None),
        Some(_) => return col().key("library").w_full().h_full().min_h(0.0).child(head).child(list(s, l, shown)),
    };
    col().key("library").w_full().h_full().min_h(0.0).child(head).child(body)
}

/// The search field, as OpenCode's Home search: 36 pt, no border, a quiet fill that firms up on
/// hover and focus.
fn search(s: &App, l: &Look, shown: usize) -> El {
    let lib = &s.library;
    let count = lib.sets.data.as_ref().map(|all| match shown {
        n if n == all.len() && n == 1 => "1 Set".to_owned(),
        n if n == all.len() => format!("{n} Sets"),
        n => format!("{n} of {}", all.len()),
    });
    let field = TextInput::new(&lib.query).plain().placeholder("Search the Library").label("Search the Library").on_edit(|s: &mut App| &mut s.library.query).build(&l.k).key("search");
    row()
        .key("search-box")
        .w_full()
        .h(size::SEARCH)
        .pl(12.0)
        .pr(8.0)
        .gap(8.0)
        .items_center()
        .radius(l.k.radius.md)
        .fill(l.k.c.layer_02.alpha(0.6))
        .hover(l.fg.alpha(0.03))
        .cursor(Cursor::Text)
        .child(icon(&theme::SEARCH, 16.0).color(l.k.c.icon_muted))
        .child(el().grow(1.0).shrink().child(field))
        .children(count.map(|c| text(c).key("library-count").font(l.figures).color(l.faint)))
}

/// The Library's Tags as pills on one line that scrolls when it outgrows the pane. The chosen
/// one takes the accent and a cross that clears it.
fn pills(s: &App, l: &Look) -> Option<El> {
    let tags = s.library.tags();
    if tags.is_empty() {
        return None;
    }
    let chosen = s.library.tag.clone();
    let pill = |tag: &str, n: usize| {
        let on = chosen.as_deref() == Some(tag);
        let name = tag.to_owned();
        row()
            .key(format!("tag-{tag}"))
            .role("button")
            .label(format!("Tag {tag}"))
            .checked(on)
            .focusable(true)
            .cursor(Cursor::Pointer)
            .press_scale(0.96)
            .h(24.0)
            .px(8.0)
            .gap(6.0)
            .items_center()
            .radius(l.k.radius.md)
            .fill(if on { l.accent.alpha(0.16) } else { l.fg.alpha(0.05) })
            .hover(if on { l.accent.alpha(0.06) } else { l.fg.alpha(0.04) })
            .help(format!("{n} Sets"))
            .on_press(move |s: &mut App| s.library.tag = if s.library.tag.as_deref() == Some(name.as_str()) { None } else { Some(name.clone()) })
            .child(text(tag.to_owned()).font(l.k.ty.small_medium).color(if on { l.accent } else { l.muted }))
            .children(on.then(|| icon(l.k.glyph.close, 12.0).color(l.accent)))
    };
    let line = row().gap(6.0).children(tags.iter().map(|(t, n)| pill(t, *n)));
    Some(row().key("tags").w_full().scroll_x().scroll_fade(ScrollFade::strength(16.0).linear().full_at(0.1)).child(line))
}

/// The Sets the search lets through, at `shown` in the Library, built only near the viewport.
/// Rows coming into view ask for their Artwork.
fn list(s: &App, l: &Look, shown: Rc<Vec<usize>>) -> El {
    let look = l.clone();
    let ids: Rc<Vec<String>> = Rc::new(shown.iter().filter_map(|&at| Some(s.library.sets.data.as_ref()?.get(at)?.id.clone())).collect());
    let (keys, built, seen) = (Rc::clone(&ids), Rc::clone(&ids), Rc::clone(&ids));
    let (built_at, seen_at) = (Rc::clone(&shown), shown);
    let rows = col()
        .key("sets")
        .w_full()
        .px(size::PAGE_X - size::ROW_X)
        .growth(GrowthSpec::default())
        .virtual_rows(
            ids.len(),
            ROW_H,
            move |_: &App, i| keys.get(i).map_or(Cow::Borrowed(""), |id| Cow::Owned(format!("row-{id}"))),
            move |s: &App, i| match row_set(s, &built_at, &built, i) {
                Some(x) => el().key(format!("row-{}", x.id)).w_full().pb(1.0).child(set_row(s, x, &Place::Library, &look)),
                None => el(),
            },
        )
        .virtual_rows_version(&*ids)
        .on_visible_rows(move |s: &mut App, range| {
            let near = range.start.saturating_sub(8)..(range.end + 8).min(seen.len());
            let urls: Vec<String> = near.filter_map(|i| row_set(s, &seen_at, &seen, i)?.artwork_url.clone()).collect();
            s.want_artwork(urls.iter().map(String::as_str));
            false
        });
    col().key("library-scroll").w_full().grow(1.0).min_h(0.0).scroll(ScrollSpec { stick_bottom: false }).scroll_edge_fade(12.0).child(rows).pb(8.0)
}

/// Row `i`'s Set: found by its place in the Library, and checked against the id it showed,
/// since the Library may change before a row builds.
fn row_set<'a>(s: &'a App, shown: &[usize], ids: &[String], i: usize) -> Option<&'a crate::model::Set> {
    let x = s.library.sets.data.as_ref()?.get(*shown.get(i)?)?;
    (ids.get(i) == Some(&x.id)).then_some(x)
}
