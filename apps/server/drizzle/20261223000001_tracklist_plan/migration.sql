-- What the service needs to ask Versos again by itself: failures in a row, and answers of "none".
ALTER TABLE `tracklist_asks` ADD `tries` integer DEFAULT 0 NOT NULL;
--> statement-breakpoint
ALTER TABLE `tracklist_asks` ADD `nones` integer DEFAULT 0 NOT NULL;
--> statement-breakpoint
-- A Set with no row waits for its first turn. These asks ended before asks were planned.
DELETE FROM `tracklist_asks` WHERE `request_id` IS NULL;
