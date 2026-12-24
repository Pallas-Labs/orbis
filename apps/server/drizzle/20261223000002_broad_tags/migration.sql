-- "mix" and "DJ set" fit nearly every Set, so they are no tags any more (PAL-4582, ADR 0025).
DELETE FROM `set_auto_tags` WHERE `name_id` IN
  (SELECT `id` FROM `auto_tag_names` WHERE `canonical_id` IN ('kind:mix', 'kind:djset'));
--> statement-breakpoint
DELETE FROM `set_auto_tag_decisions` WHERE `name_id` IN
  (SELECT `id` FROM `auto_tag_names` WHERE `canonical_id` IN ('kind:mix', 'kind:djset'));
--> statement-breakpoint
DELETE FROM `auto_tag_names` WHERE `canonical_id` IN ('kind:mix', 'kind:djset');
