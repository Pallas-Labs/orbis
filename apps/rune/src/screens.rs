//! The screens, and what each says about itself once: its title, its part of the window, its
//! toolbar actions, what opening it loads, and its shortcut. Each feature module holds its own
//! [`Def`] as a `static`; [`Screen::def`] is the only `match` on the screen. A new screen is a
//! variant here, one line in `def`, and its `Def` in its module.

use rune::{El, row};
use rune_kit::{IconButton, IconButtonVariant};

use crate::App;
use crate::theme::{self, Look};

/// The screens. The sidebar lists them, and the Playlists under them.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum Screen {
    #[default]
    Library,
    /// One Playlist's page, by id.
    Playlist(String),
    Queue,
    Playing,
    Settings,
}

/// What a screen draws with: the look, the main pane's width once laid out, and the layer over
/// the window for its menus.
pub struct Frame<'a> {
    pub look: &'a Look,
    pub width: Option<f32>,
    pub layer: &'a mut Vec<El>,
}

/// One screen, as the shell reads it. Each function gets the screen's [`Screen::id`].
pub struct Def {
    /// The toolbar's title.
    pub title: fn(&App, &str) -> String,
    /// The screen itself.
    pub view: fn(&App, &str, &mut Frame) -> El,
    /// The toolbar's trailing buttons.
    pub actions: fn(&App, &Look) -> El,
    /// Opens the screen and loads what it shows.
    pub enter: fn(&mut App, &str),
    /// The player bar shows under it.
    pub bar: bool,
    /// Ctrl plus this opens it.
    pub shortcut: Option<char>,
}

impl Screen {
    /// The screens with a place of their own in the sidebar, in its order.
    pub const FIXED: [Screen; 4] = [Screen::Library, Screen::Queue, Screen::Playing, Screen::Settings];

    pub fn def(&self) -> &'static Def {
        match self {
            Screen::Library => &crate::library::SCREEN,
            Screen::Playlist(_) => &crate::playlists::SCREEN,
            Screen::Queue => &crate::queue::SCREEN,
            Screen::Playing => &crate::playing::SCREEN,
            Screen::Settings => &crate::account::SCREEN,
        }
    }

    /// The id a screen shows: a Playlist's, and empty for the others.
    pub fn id(&self) -> &str {
        match self {
            Screen::Playlist(id) => id,
            Screen::Library | Screen::Queue | Screen::Playing | Screen::Settings => "",
        }
    }
}

impl App {
    /// Opens `screen`, and reloads what it shows. Every way to a screen comes through here, so
    /// no menu stays open on the next page.
    pub fn go(&mut self, screen: Screen) {
        self.menu = None;
        self.playlists.menu = false;
        (screen.def().enter)(self, screen.id());
    }
}

/// A screen with no toolbar actions.
pub fn no_actions(_: &App, _: &Look) -> El {
    row()
}

/// A toolbar action: a 28 pt ghost button with a 16 pt icon, as OpenCode's session header.
pub fn action(l: &Look, glyph: &'static rune::Icon, key: &str, label: &str, press: fn(&mut App)) -> El {
    IconButton::new(glyph).variant(IconButtonVariant::GhostMuted).label(label).help(label).on_press(press).build(&l.k).key(key.to_owned())
}

/// Reload (Ctrl+R): opens the screen again.
pub fn reload(l: &Look) -> El {
    action(l, &theme::RELOAD, "reload", "Reload (Ctrl+R)", |s| s.go(s.screen.clone()))
}
