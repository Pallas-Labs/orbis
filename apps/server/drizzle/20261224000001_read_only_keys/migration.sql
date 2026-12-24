-- The keys that can only read (PAL-4440). A table of its own leaves `api_keys` as earlier builds know
-- it, and has no foreign key because they delete and rewrite every `api_keys` row.
CREATE TABLE IF NOT EXISTS read_only_keys (key_id TEXT PRIMARY KEY NOT NULL);
