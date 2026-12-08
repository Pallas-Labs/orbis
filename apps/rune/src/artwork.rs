//! Each Set's Artwork: its provider's image, fetched off the UI thread when a row that shows it
//! comes into view, decoded by Rune's image cache no larger than the window draws it, and kept
//! for the most recently wanted, up to [`BYTES`] of pixels. A fetch that
//! fails waits [`RETRY`] seconds before it is tried again. Until a picture lands, and when a Set
//! has none, its square shows a colour and its first letter (`theme::Look::tile`).
//!
//! Headless renders and the demo draw made-up Artwork: a gradient and an orb, from the Set's id.

use std::collections::{HashMap, VecDeque};

use rune::{Image, ImageCache, Waker};

use crate::App;

/// The decoded pixels kept at once, in bytes.
pub const BYTES: usize = 64 << 20;
/// Device pixels per point a picture decodes for: a 2x screen's.
const SCALE: f32 = 2.0;
/// Seconds a failed fetch waits before its URL is tried again.
pub const RETRY: f64 = 300.0;
/// Fetches running at once.
const AT_ONCE: usize = 4;

#[derive(Default)]
pub struct Artwork {
    cache: Option<ImageCache>,
    images: HashMap<String, Image>,
    /// The largest side, in points, each URL was asked for: what it decodes to.
    sides: HashMap<String, f32>,
    /// URLs asked for, least recently wanted first, for eviction.
    order: VecDeque<String>,
    /// URLs waiting for a fetch.
    waiting: VecDeque<String>,
    /// URLs being fetched.
    out: Vec<String>,
    /// URLs whose fetch failed, and when each may be tried again.
    failed: HashMap<String, f64>,
    /// Pictures decoding, which the view draws once they are ready.
    decoding: Vec<String>,
}

impl Artwork {
    /// Starts the cache with the app's waker. Without it (tests), no Artwork draws.
    pub fn start(&mut self, waker: Waker) {
        self.cache = Some(ImageCache::new(waker));
    }

    /// The picture at `url`, once it has decoded.
    pub fn get(&self, url: Option<&str>) -> Option<&Image> {
        self.images.get(url?).filter(|i| i.is_ready() && i.error().is_none())
    }

    /// Another account signs in: fetches still out land in the old session and are dropped,
    /// so they give back their slots now. The pictures stay.
    pub fn new_session(&mut self) {
        self.out.clear();
        self.waiting.clear();
    }

    /// Whether `url` was asked for, whether or not its fetch failed.
    #[cfg(test)]
    pub fn asked(&self, url: &str) -> bool {
        self.order.iter().any(|o| o == url) || self.failed.contains_key(url)
    }

    /// Fetches out now.
    #[cfg(test)]
    pub fn fetching(&self) -> usize {
        self.out.len()
    }

    /// The decoded size of the picture at `url`, once it has decoded.
    #[cfg(test)]
    pub fn decoded(&self, url: &str) -> Option<[u32; 2]> {
        self.images.get(url)?.wait().ok()
    }

    /// The bytes the decoded pictures hold.
    pub fn held_bytes(&self) -> usize {
        self.images.values().map(pixels).sum()
    }

    /// Whether a picture finished decoding since the last call, so the view shows it. A picture
    /// counts against [`BYTES`] once its size is known, so this trims too.
    pub fn poll(&mut self) -> bool {
        let before = self.decoding.len();
        let images = &self.images;
        self.decoding.retain(|url| images.get(url).is_some_and(|i| !i.is_ready()));
        let decoded = self.decoding.len() != before;
        if decoded {
            self.trim();
        }
        decoded
    }

    fn keep(&mut self, url: &str, image: Image) {
        if !image.is_ready() {
            self.decoding.push(url.to_owned());
        }
        self.images.insert(url.to_owned(), image);
        self.trim();
    }

    /// Drops the least recently wanted pictures until the rest fit [`BYTES`].
    fn trim(&mut self) {
        let mut bytes = self.held_bytes();
        while bytes > BYTES {
            let Some(at) = self.order.iter().position(|u| self.images.contains_key(u)) else { break };
            let old = self.order.remove(at).expect("a position in order");
            self.sides.remove(&old);
            bytes -= self.images.remove(&old).as_ref().map_or(0, pixels);
        }
    }

    /// Whether `url` failed lately, so it waits before it is tried again.
    fn failed_lately(&mut self, url: &str) -> bool {
        let Some(&until) = self.failed.get(url) else { return false };
        if crate::clock::now() < until {
            return true;
        }
        self.failed.remove(url);
        false
    }

    /// Made-up Artwork for `url`, drawn from `seed`, ready before the first frame.
    pub fn demo(&mut self, url: &str, seed: &str, side: u32) {
        let Some(cache) = &self.cache else { return };
        let image = cache.rgba(side, side, made_up(seed, side));
        let _ = image.wait();
        self.order.push_back(url.to_owned());
        self.sides.insert(url.to_owned(), side as f32);
        self.keep(url, image);
    }
}

impl App {
    /// Wants the Artwork at each of `urls`, drawn `side` points square: each becomes the most
    /// recently wanted, and is fetched unless it is here at that side or on its way.
    pub fn want_artwork<'a>(&mut self, urls: impl IntoIterator<Item = &'a str>, side: f32) {
        let art = &mut self.artwork;
        if art.cache.is_none() {
            return;
        }
        for url in urls {
            if url.is_empty() || art.failed_lately(url) {
                continue;
            }
            art.order.retain(|o| o != url);
            art.order.push_back(url.to_owned());
            let wanted = art.sides.entry(url.to_owned()).or_insert(0.0);
            let larger = side > *wanted;
            *wanted = wanted.max(side);
            let on_its_way = art.waiting.iter().chain(&art.out).any(|w| w == url);
            // Here, but drawn larger now: fetch it again, to decode at the new side.
            if !on_its_way && (larger || !art.images.contains_key(url)) {
                art.waiting.push_back(url.to_owned());
            }
        }
        self.fetch_artwork();
    }

    fn fetch_artwork(&mut self) {
        while self.artwork.out.len() < AT_ONCE {
            let Some(url) = self.artwork.waiting.pop_front() else { return };
            self.artwork.out.push(url.clone());
            let asked = url.clone();
            self.spawn(
                move || crate::api::artwork(&asked),
                move |s, got| {
                    let art = &mut s.artwork;
                    art.out.retain(|o| *o != url);
                    match (got, &art.cache) {
                        (Ok(bytes), Some(cache)) => {
                            let side = art.sides.get(&url).copied().unwrap_or(crate::theme::size::THUMB);
                            let image = cache.load_scaled(bytes, side, SCALE);
                            art.keep(&url, image);
                        }
                        (Ok(_), None) => {}
                        (Err(_), _) => {
                            art.order.retain(|o| *o != url);
                            art.sides.remove(&url);
                            let now = crate::clock::now();
                            art.failed.retain(|_, until| *until > now);
                            art.failed.insert(url, now + RETRY);
                        }
                    }
                    s.fetch_artwork();
                },
            );
        }
    }
}

/// The bytes `image` holds decoded, once its size is known.
fn pixels(image: &Image) -> usize {
    image.size().map_or(0, |[w, h]| w as usize * h as usize * 4)
}

/// A square of made-up Artwork: a diagonal gradient between two hues from `seed`, with a soft
/// orb, as straight-alpha sRGB RGBA.
fn made_up(seed: &str, side: u32) -> Vec<u8> {
    let h = seed.bytes().fold(2166136261u32, |h, b| (h ^ u32::from(b)).wrapping_mul(16777619));
    let hue = |shift: u32| f32::from(((h >> shift) % 360) as u16);
    let (a, b) = (rgb(hue(0), 0.55, 0.42), rgb(hue(9) + 60.0, 0.6, 0.22));
    let orb = rgb(hue(17), 0.45, 0.78);
    let (cx, cy, r) = (0.3 + (h >> 3 & 7) as f32 / 18.0, 0.35 + (h >> 7 & 7) as f32 / 20.0, 0.22 + (h >> 11 & 7) as f32 / 40.0);
    let mut out = Vec::with_capacity((side * side * 4) as usize);
    for y in 0..side {
        for x in 0..side {
            let (u, v) = (x as f32 / side as f32, y as f32 / side as f32);
            let t = ((u + v) / 2.0).clamp(0.0, 1.0);
            let d = ((u - cx).powi(2) + (v - cy).powi(2)).sqrt();
            let glow = (1.0 - ((d - r) / 0.06).clamp(0.0, 1.0)) * 0.85;
            for c in 0..3 {
                let base = a[c] * (1.0 - t) + b[c] * t;
                out.push(((base * (1.0 - glow) + orb[c] * glow) * 255.0) as u8);
            }
            out.push(255);
        }
    }
    out
}

/// HSL to sRGB, each 0..1.
fn rgb(hue: f32, s: f32, l: f32) -> [f32; 3] {
    let c = (1.0 - (2.0 * l - 1.0).abs()) * s;
    let h = (hue.rem_euclid(360.0)) / 60.0;
    let x = c * (1.0 - (h % 2.0 - 1.0).abs());
    let (r, g, b) = match h as u32 {
        0 => (c, x, 0.0),
        1 => (x, c, 0.0),
        2 => (0.0, c, x),
        3 => (0.0, x, c),
        4 => (x, 0.0, c),
        _ => (c, 0.0, x),
    };
    let m = l - c / 2.0;
    [r + m, g + m, b + m]
}
