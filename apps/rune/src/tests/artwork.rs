//! Artwork: each picture is fetched once, a failed one waits before it is tried again, and the
//! pictures kept stay within a bound in bytes, decoded no larger than the window draws them.

use super::*;
use crate::api::fixture;

/// A `side` by `side` opaque PNG.
fn png(side: u32) -> Vec<u8> {
    let mut out = Vec::new();
    let mut encoder = png::Encoder::new(&mut out, side, side);
    encoder.set_color(png::ColorType::Rgb);
    let mut writer = encoder.write_header().expect("a header");
    writer.write_image_data(&vec![90; (side * side * 3) as usize]).expect("the pixels");
    writer.finish().expect("an end");
    out
}

/// The Library, with an Artwork cache that decodes.
fn with_artwork() -> Runtime<App> {
    let mut rt = live(Screen::Library);
    rt.update(|s, _| s.artwork.start(std::sync::Arc::new(|| {})));
    rt
}

#[test]
fn a_picture_on_its_way_is_not_fetched_again() {
    let mut rt = with_artwork();
    rt.update(|s, _| s.want_artwork(["https://art/slow"]));
    // The rows move while the fetch is out, and ask for the same picture.
    rt.update(|s, _| s.want_artwork(["https://art/slow"]));
    assert_eq!(fixture::fetched(), ["https://art/slow"]);
    assert_eq!(rt.state.artwork.fetching(), 1, "one slot, not two");
}

#[test]
fn a_failed_picture_waits_before_it_is_fetched_again() {
    let mut rt = with_artwork();
    rt.update(|s, _| s.want_artwork(["https://art/gone"]));
    land(&mut rt);
    rt.update(|s, _| s.want_artwork(["https://art/gone"]));
    assert_eq!(fixture::fetched(), ["https://art/gone"], "a 404 is not asked again as its row comes near");
    crate::clock::pass_here(crate::artwork::RETRY + 1.0);
    rt.update(|s, _| s.want_artwork(["https://art/gone"]));
    assert_eq!(fixture::fetched().len(), 2, "tried again once the wait is over");
}

#[test]
fn a_large_picture_decodes_at_the_size_the_window_draws_it() {
    let mut rt = with_artwork();
    fixture::picture("https://art/huge", png(1600));
    rt.update(|s, _| s.want_artwork(["https://art/huge"]));
    land(&mut rt);
    let [w, h] = rt.state.artwork.decoded("https://art/huge").expect("the picture decodes");
    assert!(w.max(h) <= crate::artwork::LARGEST_PX, "{w}x{h}");
}

#[test]
fn the_pictures_kept_stay_within_a_bound_in_bytes() {
    let mut rt = with_artwork();
    let urls: Vec<String> = (0..60).map(|n| format!("https://art/{n}")).collect();
    let bytes = png(crate::artwork::LARGEST_PX);
    for url in &urls {
        fixture::picture(url, bytes.clone());
    }
    rt.update(|s, _| s.want_artwork(urls.iter().map(String::as_str)));
    land(&mut rt);
    for url in &urls {
        let _ = rt.state.artwork.decoded(url);
    }
    rt.state.artwork.poll();
    let held = rt.state.artwork.held_bytes();
    assert!(held <= crate::artwork::BYTES, "{held} bytes held");
    assert!(rt.state.artwork.decoded(urls.last().unwrap()).is_some(), "the newest picture stays");
}
