-- What Orbis last asked Versos about each Set, so an answer that comes after a restart is still read.
CREATE TABLE `tracklist_asks` (
  `set_id` text PRIMARY KEY REFERENCES `sets`(`id`) ON DELETE CASCADE,
  `asked_at` text NOT NULL,
  `due_at` text,
  `request_id` text
);
