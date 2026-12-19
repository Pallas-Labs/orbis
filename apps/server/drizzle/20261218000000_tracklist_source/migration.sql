-- Where a Set's Cues came from: `pasted` Cues are never replaced by a Versos answer.
ALTER TABLE `sets` ADD `tracklist_source` text DEFAULT 'versos' NOT NULL;
