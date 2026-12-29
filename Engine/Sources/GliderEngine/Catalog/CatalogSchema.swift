extension Catalog {
    /// Entry `n` upgrades a catalog from format `n` to `n + 1`. Published steps never change.
    static let migrations = [
        """
        CREATE TABLE source (
          id INTEGER PRIMARY KEY,
          folder_name TEXT NOT NULL UNIQUE,
          volume_id TEXT,
          root_id TEXT
        ) STRICT;

        CREATE TABLE run (
          id INTEGER PRIMARY KEY AUTOINCREMENT,   -- plain keys can be reused
          uuid TEXT NOT NULL UNIQUE,
          started_at INTEGER NOT NULL,            -- milliseconds since 1970
          finished_at INTEGER,
          status TEXT NOT NULL CHECK (status IN ('running', 'complete', 'omissions', 'failed', 'canceled')),
          folder_name TEXT NOT NULL UNIQUE,
          strategy TEXT NOT NULL,
          journal_batch INTEGER NOT NULL DEFAULT 0, -- the last batch of the journal that is recorded here
          is_backup INTEGER NOT NULL DEFAULT 1,   -- 0 for changes without a backup, such as a cleanup
          is_dropped INTEGER NOT NULL DEFAULT 0   -- 1 once retention does not offer its state any more
        ) STRICT;
        -- States are only well defined if runs never overlap.
        CREATE UNIQUE INDEX run_open ON run(status) WHERE status = 'running';

        CREATE TABLE entry (
          id INTEGER PRIMARY KEY,
          source_id INTEGER NOT NULL REFERENCES source(id),
          parent BLOB NOT NULL,                   -- empty at the top level
          name BLOB NOT NULL,
          kind INTEGER NOT NULL CHECK (kind IN (0, 1, 2)),      -- file, folder, link
          size INTEGER NOT NULL,
          mtime_ns INTEGER NOT NULL,
          mode INTEGER NOT NULL,
          sha256 BLOB,
          link_target BLOB,
          attributes_sha256 BLOB,                 -- empty without extended attributes
          source_inode INTEGER NOT NULL,
          source_ctime_ns INTEGER NOT NULL,
          dest_size INTEGER,
          dest_mtime_ns INTEGER,
          first_run INTEGER NOT NULL REFERENCES run(id),
          end_run INTEGER REFERENCES run(id),
          area INTEGER NOT NULL CHECK (area IN (0, 1, 2, 3)),   -- current, versions, deleted, removed
          area_run INTEGER REFERENCES run(id),
          CHECK (kind <> 0 OR length(sha256) IS 32),
          CHECK (kind <> 2 OR link_target IS NOT NULL),
          CHECK (end_run >= first_run),
          CHECK (end_run IS NOT NULL OR area = 0),
          CHECK ((area IN (1, 2)) = (area_run IS NOT NULL))
        ) STRICT;
        CREATE INDEX entry_history ON entry(source_id, parent, name, first_run);
        -- One place at the destination holds one version.
        CREATE UNIQUE INDEX entry_current ON entry(source_id, parent, name) WHERE area = 0;
        CREATE UNIQUE INDEX entry_archived ON entry(source_id, parent, name, area, area_run) WHERE area IN (1, 2);

        CREATE TABLE omission (
          run_id INTEGER NOT NULL REFERENCES run(id),
          source_id INTEGER NOT NULL REFERENCES source(id),
          path BLOB NOT NULL,
          reason TEXT NOT NULL,
          accepted INTEGER NOT NULL,
          fallback_entry INTEGER REFERENCES entry(id),
          PRIMARY KEY (run_id, source_id, path)
        ) STRICT, WITHOUT ROWID;

        -- Copies that no version needs any more, but that may still be at the destination.
        CREATE TABLE removal (
          entry_id INTEGER PRIMARY KEY REFERENCES entry(id),
          from_area INTEGER NOT NULL CHECK (from_area IN (0, 1, 2)),
          from_run INTEGER REFERENCES run(id),
          CHECK ((from_area IN (1, 2)) = (from_run IS NOT NULL))
        ) STRICT;

        -- Every copy of this catalog that was meant for the destination. A copy knows itself, too.
        CREATE TABLE export (
          uuid TEXT PRIMARY KEY
        ) STRICT, WITHOUT ROWID;
        """,
        // Both are empty for versions that were backed up before.
        """
        ALTER TABLE entry ADD COLUMN created_ns INTEGER;
        ALTER TABLE entry ADD COLUMN finder_flags INTEGER;
        """,
        // Only for backups of the Photos library. A path is chosen once, so rows are never deleted.
        """
        CREATE TABLE photo (
          id INTEGER PRIMARY KEY,
          local_id TEXT NOT NULL UNIQUE,          -- on this Mac, changes when the library is repaired
          cloud_id TEXT,
          folder TEXT NOT NULL,                   -- year and month
          stem TEXT NOT NULL,                     -- the names of all files start with it
          state INTEGER NOT NULL CHECK (state IN (0, 1, 2)),    -- present, missing, deleted
          details BLOB NOT NULL                   -- JSON for the list of items, as it was last seen
        ) STRICT;

        CREATE TABLE photo_file (
          photo_id INTEGER NOT NULL REFERENCES photo(id),
          role INTEGER NOT NULL,                  -- the number that Photos has for it
          extension TEXT NOT NULL,
          position INTEGER NOT NULL,
          area INTEGER NOT NULL CHECK (area IN (0, 1)),         -- photos, library
          path BLOB NOT NULL,
          PRIMARY KEY (photo_id, role, extension, position),
          UNIQUE (area, path)
        ) STRICT, WITHOUT ROWID;

        CREATE TABLE photo_library (
          id INTEGER PRIMARY KEY CHECK (id = 1),
          token BLOB,                             -- for the changes since the last look
          items INTEGER,                          -- how many the last run has seen
          backed_up INTEGER                       -- those of which every file was in the backup then
        ) STRICT;
        """,
        // Shared albums and album folders.
        """
        -- Where its files are: 0 photos, 2 shared albums. There, the folder is that of the album.
        ALTER TABLE photo ADD COLUMN area INTEGER NOT NULL DEFAULT 0 CHECK (area IN (0, 2));

        -- Only to allow another area, which SQLite cannot change in place.
        CREATE TABLE new_photo_file (
          photo_id INTEGER NOT NULL REFERENCES photo(id),
          role INTEGER NOT NULL,                  -- the number that Photos has for it
          extension TEXT NOT NULL,
          position INTEGER NOT NULL,
          area INTEGER NOT NULL CHECK (area IN (0, 1, 2)),      -- photos, library, shared albums
          path BLOB NOT NULL,
          PRIMARY KEY (photo_id, role, extension, position),
          UNIQUE (area, path)
        ) STRICT, WITHOUT ROWID;
        INSERT INTO new_photo_file SELECT photo_id, role, extension, position, area, path FROM photo_file;
        DROP TABLE photo_file;
        ALTER TABLE new_photo_file RENAME TO photo_file;

        -- What Glider has made in the folder with the albums. It is no part of any state, and Glider removes nothing else.
        CREATE TABLE album_copy (
          path BLOB PRIMARY KEY,                  -- below the current state
          sha256 BLOB,                            -- empty for a folder
          size INTEGER NOT NULL,
          dest_mtime_ns INTEGER,                  -- empty for a folder, and until the copy is there
          shares_space INTEGER NOT NULL,          -- 1 if the volume stores its contents only once
          CHECK (sha256 IS NULL OR length(sha256) = 32)
        ) STRICT, WITHOUT ROWID;
        """,
    ]
}
