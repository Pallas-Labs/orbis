# Compose a clean title from facts, beside the source's own

Uploaders pad titles for search, so Orbis shows a Set's performers and a short title instead. They are separate fields: `title` keeps the source's words, and a Person's own title always wins.

**A model finds facts, and code writes the title.** The model returns performers with their connector, series, event, mix name, numbers, month and year. Each must be in the source's own title or channel, or the whole answer is refused. `title-lines.ts` then writes the artist line and the title, so the same facts always give the same title. A number follows the series it counts, and an act under two names is written once.

**Names come from the vocabulary.** Performers and series are shown as `auto_tag_names` has them. A name it lacks gets one spelling across all titles. Renaming a tag writes the titles again.

**No two Sets share a name.** Sets that would get the same two lines also get their month and side. When nothing tells them apart, or a title names no performer, the source's title stays.

A run is the `title` job in `set_jobs`, in the background like a tag run ([ADR 0025](0025-automatic-tags.md)). It reads only the source's words, so it never waits for the Tracklist.

Rejected alternative:

- **Let the model write the title.** It dropped the series from some titles, turned "x" into "b2b", and wrote one series in several ways.
