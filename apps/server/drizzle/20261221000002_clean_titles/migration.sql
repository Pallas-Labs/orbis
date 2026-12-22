-- Clean titles (ADR 0026). `title_facts` is what a run read; the other two are written from it.
ALTER TABLE `sets` ADD `clean_title` text;
--> statement-breakpoint
ALTER TABLE `sets` ADD `title_facts` text;
--> statement-breakpoint
ALTER TABLE `sets` ADD `artist_line` text;
