//! The Sets the app holds copies of: the Library, the Listening Queue, the open Playlist and what
//! the Group is listening to. One Set can show in several of them; these keep the copies in step.

use crate::App;
use crate::model::Set;

impl App {
    /// Finds a Set the app has shown: in the Library, the queue, the open Playlist, or what
    /// someone in the Group is listening to.
    pub fn find_set(&self, id: &str) -> Option<Set> {
        let library = self.library.sets.data.iter().flatten();
        let queue = self.queue.items.data.iter().flat_map(|q| q.entries.iter());
        let playlist = self.playlists.open.data.iter().flat_map(|p| p.sets.iter());
        let group = self.presence.listening.iter().map(|p| &p.set);
        library.chain(queue).chain(playlist).chain(group).find(|x| x.id == id).cloned()
    }

    /// Puts what Orbis sent back for a Set wherever the app shows that Set.
    pub fn replace_set(&mut self, set: &Set) {
        let library = self.library.sets.data.iter_mut().flatten();
        let queue = self.queue.items.data.iter_mut().flat_map(|q| q.entries.iter_mut());
        let playlist = self.playlists.open.data.iter_mut().flat_map(|p| p.sets.iter_mut());
        for x in library.chain(queue).chain(playlist).filter(|x| x.id == set.id) {
            *x = set.clone();
        }
        self.playing.resume_at(&set.id, set.playback_position_seconds);
    }

    /// Puts the Library's fresh Sets into the queue's and the open Playlist's copies, and the
    /// loaded Set's resume point.
    pub fn refresh_copies(&mut self) {
        let Some(sets) = &self.library.sets.data else { return };
        let fresh: std::collections::HashMap<&str, &Set> = sets.iter().map(|x| (x.id.as_str(), x)).collect();
        let queue = self.queue.items.data.iter_mut().flat_map(|q| q.entries.iter_mut());
        let playlist = self.playlists.open.data.iter_mut().flat_map(|p| p.sets.iter_mut());
        for x in queue.chain(playlist) {
            if let Some(new) = fresh.get(x.id.as_str()) {
                *x = (*new).clone();
            }
        }
        let loaded = self.playing.set.as_ref().and_then(|x| fresh.get(x.id.as_str())).map(|new| (new.id.clone(), new.playback_position_seconds));
        if let Some((id, seconds)) = loaded {
            self.playing.resume_at(&id, seconds);
        }
    }
}
