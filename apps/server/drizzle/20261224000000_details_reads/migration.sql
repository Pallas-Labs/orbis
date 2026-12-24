-- When the service reads a Set's details again after a read failed, and how often it has.
CREATE TABLE `details_reads` (
  `set_id` text PRIMARY KEY REFERENCES `sets`(`id`) ON DELETE CASCADE,
  `read_at` text NOT NULL,
  `due_at` text,
  `tries` integer NOT NULL
);
