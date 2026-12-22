-- A city or a country says where an artist or an event is from, so similar Sets are no evidence for it.
ALTER TABLE `auto_tag_names` ADD `place` integer DEFAULT 0 NOT NULL;
--> statement-breakpoint
UPDATE `auto_tag_names` SET `place` = 1 WHERE `canonical_id` IN
  ('amsterdam', 'berlin', 'dublin', 'london', 'losangeles', 'melbourne', 'newyork', 'sandiego');
