-- Files bundled with a skill next to SKILL.md (scripts/, references/, assets/).
-- files is a JSON array of {path, content, encoding, executable}, sorted by path.
-- files_etag covers it and is '' when empty; etag stays the SHA-256 of content alone,
-- because installed daemons compare it with the SKILL.md on disk.
ALTER TABLE skills ADD COLUMN files TEXT NOT NULL DEFAULT '[]';
ALTER TABLE skills ADD COLUMN files_etag TEXT NOT NULL DEFAULT '';
