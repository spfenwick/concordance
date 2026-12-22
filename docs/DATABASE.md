# Database schema

Concordance keeps its state in SQLite. Two database files are involved:

| File | Owner | What it holds |
|---|---|---|
| `settings/concordance/state.sqlite3` | Concordance | Everything the plugin needs to remember between syncs: what it has sent and imported, and the merged state of annotations, book data and book identity |
| `settings/statistics.sqlite3` | KOReader's statistics plugin | Reading statistics. Concordance reads it for export and writes other devices' readings into it on import |

Both paths are relative to KOReader's settings folder (see `Plugin.STATE_FILE`
and `paths()` in `concordance.koplugin/concordance/plugin.lua`). Settings
are not in SQLite: they live in `settings.lua` (shared) and `device.lua`
(this device's own) next to `state.sqlite3`.

The web app (`concordance-web`) keeps its own copy of both files in its data
folder. `ingest/ingest.lua` builds them with the plugin's stores, so they
have the same schema as a device's. The web app opens them read-only
(`app/library.py`).

## Conventions

- **Identifiers.** A book is identified by `md5`, KOReader's partial MD5 of
  the file, as in the sidecar and the statistics database. Two values are
  not hex. `"collections"` is the record that holds the collections
  themselves (`BookFormat.COLLECTIONS`). `"uuid:<uuid>"` is a catalog book
  this device has no file for (`BookFormat.UUID_PREFIX`).
- **Times** are epoch seconds (`INTEGER`).
- **Booleans** are `INTEGER` 0/1.
- **Lists** in a `TEXT` column are joined with `"\n"`.
- **`kind`** is `"rolling"` (CREngine, positions are XPointers) or
  `"paging"` (PDF/DjVu, page numbers): `AnnFormat.KINDS`.
- **Last-writer-wins records** (`ann_merged`, `book_merged`) have
  `updated`, `device`, `deleted` and `hash`. The record with the highest
  `(updated, device, hash)` wins (`SqlStore.wins`). A deletion or clear is a
  record like any other: `deleted = 1` and `hash = ""`. Deletions are kept, so
  an old record that arrives late can't bring a value back.
- **Outboxes** (`*_outbox`) list what this device still has to send. A row
  is removed once its segment has been uploaded. An outbox's `updated` looks
  like a copy of the merged record's, but it is needed. A row is removed
  only `WHERE updated <= ?` the time that was sent, so a change made while
  the upload was in flight stays queued.
- Most tables are `WITHOUT ROWID`, keyed by their natural primary key.

## Schema creation and migration

There is no separate migration step. Each store (`stats/store.lua`,
`ann/store.lua`, `book/store.lua`, `id/store.lua`) has a block of
`CREATE TABLE IF NOT EXISTS` statements. It runs that block when it opens
`state.sqlite3`. The stores share one file. A table that more than one store
reads (`seen_segments`, `id_groups`, `id_pos`) is declared once, in
`core/schema.lua`, and each of those stores appends it to its own block.
Copies could drift apart unnoticed, because `CREATE TABLE IF NOT EXISTS`
keeps whichever shape ran first.

`core/schema.lua` skips the block when SQLite's `PRAGMA schema_version`
hasn't changed since the block last ran on that file in this process. That
saves about 4 ms per connection on a Kobo.

The only column added after release is `id_facts.n`. `IdStore:open()` checks
`PRAGMA table_info(id_facts)` once per process and runs
`ALTER TABLE id_facts ADD COLUMN n INTEGER` if the column is missing.

Note: SQL comments inside the schema strings must not contain semicolons,
because ljsqlite3's `exec` splits on them.

Every store call opens its own connection, with a 5 s busy timeout
(`SqlStore.BUSY_TIMEOUT_MS`), and closes it when done. Writes use
`BEGIN IMMEDIATE` transactions and stay short, so KOReader's statistics
plugin, which runs in the same process, never finds a database locked.

## state.sqlite3

### Entity-relationship diagram

The schema declares no foreign keys. Every line below is a join on matching
values: a book's `md5`, an annotation's `(md5, kind, key)`, a property's
`(md5, prop)`, or a segment's `(device_id, name)`. Statistics readings
themselves are in `statistics.sqlite3`. `exported` and `foreign_books`
point into it (dotted lines mark relationships that aren't key-for-key).

```mermaid
erDiagram
    %% Shared by every stream
    seen_segments {
        TEXT device_id PK
        TEXT name PK
        INTEGER size
        TEXT etag
        INTEGER imported_at
        INTEGER events
    }
    bad_segments {
        TEXT device_id PK
        TEXT name PK
        INTEGER size
        TEXT etag
        INTEGER version
        TEXT reason
    }
    meta {
        TEXT key PK
        TEXT value
    }
    bad_segments |o..o| seen_segments : "deleted once imported"

    %% Statistics
    exported {
        TEXT md5 PK
        INTEGER page PK
        INTEGER start_time PK
        INTEGER duration
    }
    foreign_books {
        INTEGER id_book PK "book.id in statistics.sqlite3"
        TEXT md5
        INTEGER last_open
    }

    %% Annotations
    ann_books {
        TEXT md5 PK
        TEXT kind PK
        TEXT title
        TEXT authors
        TEXT path
        INTEGER observed
        INTEGER pending
        INTEGER held_at
    }
    ann_merged {
        TEXT md5 PK
        TEXT kind PK
        TEXT key PK
        INTEGER updated
        TEXT device
        INTEGER deleted
        TEXT hash
        TEXT fields "JSON"
    }
    ann_local {
        TEXT md5 PK
        TEXT kind PK
        TEXT key PK
        TEXT hash
        INTEGER upd
    }
    ann_held {
        TEXT md5 PK
        TEXT kind PK
        TEXT key PK
    }
    ann_outbox {
        TEXT md5 PK
        TEXT kind PK
        TEXT key PK
        INTEGER updated
    }
    ann_books ||--o{ ann_merged : "md5, kind"
    ann_merged ||--o| ann_local : "md5, kind, key"
    ann_merged ||--o| ann_held : "md5, kind, key"
    ann_merged ||--o| ann_outbox : "md5, kind, key"

    %% Book data
    book_books {
        TEXT md5 PK
        TEXT title
        TEXT authors
        INTEGER write
    }
    book_merged {
        TEXT md5 PK
        TEXT prop PK
        INTEGER updated
        TEXT device
        INTEGER deleted
        TEXT hash
        TEXT value "JSON"
    }
    book_local {
        TEXT md5 PK
        TEXT prop PK
        TEXT hash
    }
    book_outbox {
        TEXT md5 PK
        TEXT prop PK
        INTEGER updated
    }
    book_files {
        TEXT path PK
        TEXT md5 "indexed"
        TEXT sig
    }
    coll_files {
        TEXT path PK
        TEXT md5 "indexed"
        TEXT sig
    }
    book_books ||--o{ book_merged : "md5"
    book_merged ||--o| book_local : "md5, prop"
    book_merged ||--o| book_outbox : "md5, prop"
    book_books |o--o{ book_files : "md5"
    book_books |o..o{ coll_files : "md5"

    %% Book identity
    id_facts {
        TEXT md5 PK
        TEXT fact PK
        TEXT src
        TEXT uuids
        TEXT sig
        TEXT title
        TEXT authors
        TEXT ids
        TEXT device
        INTEGER n
    }
    id_uuids {
        TEXT uuid PK
        TEXT md5 PK "indexed"
    }
    id_outbox {
        TEXT md5 PK
        TEXT fact PK
    }
    id_scanned {
        TEXT path PK
        TEXT md5
        INTEGER size
        INTEGER mtime
    }
    id_groups {
        TEXT md5 PK
        TEXT grp "smallest md5 in group"
    }
    id_pos {
        TEXT md5 PK
        TEXT grp "smallest md5 in group"
    }
    id_facts ||--o| id_outbox : "md5, fact"
    id_facts }o..o{ id_uuids : "md5 (derived)"
    id_scanned }o..o{ id_facts : "md5"
    id_facts }o..o| id_groups : "md5 (derived)"
    id_groups ||..o| id_pos : "md5 (subset)"

    %% Across streams: versions of a book share data through its group
    id_groups |o..o{ book_merged : "md5 (GROUP_PROPS)"
    id_pos |o..o{ ann_merged : "md5"
```

### Shared by every stream

#### `seen_segments`

Segments from other devices that have been imported. Statistics,
annotation, book-data and identity segments share this table. Their file
names don't clash because each stream uses its own prefix: `seg-…`,
`ann-…`, `book-…`, `id-…`.

| Column | Type | |
|---|---|---|
| `device_id` | TEXT NOT NULL | PK. Device folder the segment came from |
| `name` | TEXT NOT NULL | PK. Segment file name |
| `size` | INTEGER | Size when imported |
| `etag` | TEXT | Server ETag when imported |
| `imported_at` | INTEGER | |
| `events` | INTEGER | Records it held |

#### `bad_segments`

Segments that could not be imported, so they aren't downloaded again every
sync.

| Column | Type | |
|---|---|---|
| `device_id` | TEXT NOT NULL | PK |
| `name` | TEXT NOT NULL | PK |
| `size` | INTEGER | |
| `etag` | TEXT | |
| `version` | INTEGER | Version of the reader that rejected it. Statistics use the codec version. The other streams use `BAD_VERSION`: 100000 + … for annotations, 200000 + … for book data, 300000 + … for identity |
| `reason` | TEXT | |

When a stream's reader version changes, rows recorded under another version
are deleted, so the segment is tried again. A row is also deleted once the
segment turns up in `seen_segments`.

#### `meta`

Key/value state for the sync as a whole.

| Column | Type | |
|---|---|---|
| `key` | TEXT | PK |
| `value` | TEXT | |

The keys in use are:

- `location`: the server and folder segments go to. When it changes,
  `exported`, `seen_segments`, `bad_segments` and `clean_fingerprint` are
  cleared, so everything is sent to and imported from the new place. The
  value `"(send everything again)"` forces the same thing on the next sync.
- `bad_retried`: set once `bad_segments` has been emptied, one time only.
  Up to 0.92.1, good segments there was no room to unpack were recorded
  there too.
- `clean_fingerprint`: a cheap summary of `page_stat_data`,
  `count/max(rowid)/total(duration)`, taken when everything in it had been
  exported. If the fingerprint is unchanged, export skips the full diff.

### Statistics (`stats/store.lua`)

#### `exported`

Every reading event this device has published.

| Column | Type | |
|---|---|---|
| `md5` | TEXT NOT NULL | PK |
| `page` | INTEGER NOT NULL | PK |
| `start_time` | INTEGER NOT NULL | PK |
| `duration` | INTEGER NOT NULL | Duration as published. An event whose duration has grown since is published again |

The event key `(md5, page, start_time)` is the same as in the segments.
When an imported event has the same key as a local one, the larger
`duration` wins (see [STATISTICS.md](STATISTICS.md)).

#### `foreign_books`

Rows in `statistics.sqlite3`'s `book` table that Concordance created, for
books known only from other devices.

| Column | Type | |
|---|---|---|
| `id_book` | INTEGER | PK. `book.id` in the statistics database |
| `md5` | TEXT NOT NULL | |
| `last_open` | INTEGER | `book.last_open` as Concordance last set it |

While KOReader hasn't touched a row (`last_open` is unchanged), its title
and authors follow the newest remote record. Once KOReader has touched it,
they are local.

### Annotations (`ann/store.lua`)

An annotation is identified by `(md5, kind, key)`. The `key` is made from
the annotation's creation time, so the same annotation has the same key in
every version of a book. See [ANNOTATIONS.md](ANNOTATIONS.md).

#### `ann_merged`

The merged, last-writer-wins state of every annotation from every device.

| Column | Type | |
|---|---|---|
| `md5`, `kind`, `key` | TEXT NOT NULL | PK |
| `updated` | INTEGER NOT NULL | When the change was made |
| `device` | TEXT NOT NULL | Device that made it |
| `deleted` | INTEGER NOT NULL | 1 for a deletion |
| `hash` | TEXT NOT NULL | MD5 of `fields`. `""` for a deletion |
| `fields` | TEXT | The annotation as JSON, without the layout-dependent fields `pageno` and `pageref` |

#### `ann_local`

This device's copy of each annotation as it was last seen in the sidecar.
Comparing it with the sidecar shows what changed here.

| Column | Type | |
|---|---|---|
| `md5`, `kind`, `key` | TEXT NOT NULL | PK |
| `hash` | TEXT NOT NULL | |
| `upd` | INTEGER | The item's own edit time, if it has one |

#### `ann_books`

| Column | Type | |
|---|---|---|
| `md5`, `kind` | TEXT NOT NULL | PK |
| `title`, `authors` | TEXT | For display |
| `path` | TEXT | Where this device keeps the file |
| `observed` | INTEGER NOT NULL DEFAULT 0 | 1 once this device has read the book's annotations. Before that, nothing missing counts as deleted |
| `pending` | INTEGER NOT NULL DEFAULT 0 | 1 when the merged state differs from the sidecar, so changes are waiting to be written |
| `held_at` | INTEGER | When deletions were last held for the user |

#### `ann_held`

Deletions waiting for the user to decide. When more than
`AnnStore.MASS_MIN` (5) of a book's items disappear at once, the deletion is
held instead of applied.

| Column | Type | |
|---|---|---|
| `md5`, `kind`, `key` | TEXT NOT NULL | PK |

#### `ann_outbox`

| Column | Type | |
|---|---|---|
| `md5`, `kind`, `key` | TEXT NOT NULL | PK |
| `updated` | INTEGER NOT NULL | |

### Book data (`book/store.lua`)

A book's properties are identified by `(md5, prop)`. The properties are
`status`, `rating`, `note`, `meta.<key>`, `toc.<kind>`, `flows.<kind>`,
`coll.<id>`, `hist`, `progress` and `pos.<kind>`. The collections
themselves are `coll.<id>` properties of the `"collections"` record. See
`book/format.lua` and [BOOKDATA.md](BOOKDATA.md).

#### `book_merged`

| Column | Type | |
|---|---|---|
| `md5`, `prop` | TEXT NOT NULL | PK |
| `updated` | INTEGER NOT NULL | |
| `device` | TEXT NOT NULL | |
| `deleted` | INTEGER NOT NULL | 1 for a clear |
| `hash` | TEXT NOT NULL | `""` for a clear |
| `value` | TEXT | The value as JSON |

#### `book_local`

| Column | Type | |
|---|---|---|
| `md5`, `prop` | TEXT NOT NULL | PK |
| `hash` | TEXT NOT NULL | This device's value as last seen. `""` means none |

#### `book_outbox`

| Column | Type | |
|---|---|---|
| `md5`, `prop` | TEXT NOT NULL | PK |
| `updated` | INTEGER NOT NULL | |

#### `book_books`

| Column | Type | |
|---|---|---|
| `md5` | TEXT | PK |
| `title`, `authors` | TEXT | |
| `write` | INTEGER NOT NULL DEFAULT 0 | 1 when this device has closed-book properties to write into the sidecar |

#### `book_files`

Where this device keeps each book.

| Column | Type | |
|---|---|---|
| `path` | TEXT | PK |
| `md5` | TEXT NOT NULL | Indexed (`book_files_md5`) |
| `sig` | TEXT | The sidecar's size and time when last read |

#### `coll_files`

Books in collections or in the reading history, with their MD5s. See
`book/coll.lua`.

| Column | Type | |
|---|---|---|
| `path` | TEXT | PK |
| `md5` | TEXT NOT NULL | Indexed (`coll_files_md5`) |
| `sig` | TEXT | The file's size and time when its MD5 was found |

### Book identity (`id/store.lua`)

Facts about book files: which UUIDs each file carries. Different files of
the same book can then be joined into one. Facts never change, so the
merged state is a set that only grows. See [IDENTITY.md](IDENTITY.md).

#### `id_facts`

| Column | Type | |
|---|---|---|
| `md5` | TEXT NOT NULL | PK |
| `fact` | TEXT NOT NULL | PK. `IdFormat.factKey`: `md5\|src\|uuids,sorted\|sig`, plus `\|n` when `n > 0` |
| `src` | TEXT NOT NULL | `"file"`, `"sidecar"`, `"link"` or `"unlink"` |
| `uuids` | TEXT NOT NULL | `"\n"`-joined, lowercase, with no `urn:uuid:` prefix |
| `sig` | TEXT | Body signature. NULL means positions are unknown |
| `title`, `authors` | TEXT | For display |
| `ids` | TEXT | Other identifiers (ISBN, `calibre:<n>`…), `"\n"`-joined, for display |
| `device` | TEXT NOT NULL | First device to send the fact |
| `n` | INTEGER | Round number of a link or unlink (NULL means 0). Added by migration |

#### `id_uuids`

The UUIDs of each MD5. UUIDs from withdrawn links are left out.

| Column | Type | |
|---|---|---|
| `uuid`, `md5` | TEXT NOT NULL | PK. Indexed on `md5` (`id_uuids_md5`) |

#### `id_outbox`

| Column | Type | |
|---|---|---|
| `md5`, `fact` | TEXT NOT NULL | PK |

#### `id_scanned`

Files this device has read, with their state at the time. A file is read
again when any of these values change.

| Column | Type | |
|---|---|---|
| `path` | TEXT | PK |
| `md5` | TEXT NOT NULL | The sidecar's MD5 |
| `size`, `mtime` | INTEGER | |

#### `id_groups` and `id_pos`

Derived tables, rebuilt by `IdStore:refreshGroups()` after each sync.

| Column | Type | |
|---|---|---|
| `md5` | TEXT | PK |
| `grp` | TEXT NOT NULL | The group's smallest MD5. Indexed (`id_groups_grp`, `id_pos_grp`) |

`id_groups` holds the joined groups: two or more MD5s that are the same book
and pass the guards (`MAX_GROUP` = 32 bodies, `MAX_CARRIERS` = 200 files per
UUID). Book data reads it to share properties about the book (`GROUP_PROPS`)
across versions.

`id_pos` is the subset of each group whose positions match, because they
have the same body signature. Annotations, the handmade TOC, flows and
positions are shared only across `id_pos` groups.

In both cases changes are still recorded under each file's own MD5, so
devices without the groups see nothing different.

## statistics.sqlite3 (KOReader)

The schema belongs to KOReader's statistics plugin. Concordance only touches
the database when `PRAGMA user_version` is a version it knows
(`Store.STATS_SCHEMAS`, currently `20221111`) and both `book` and
`page_stat_data` exist. Otherwise statistics sync is turned off and a
problem is reported. An older database is left for the statistics plugin to
migrate first. A newer one may have changed in ways Concordance doesn't
know about.

Tables it reads and writes:

- `book`: `id`, `title`, `authors`, `notes`, `last_open`, `highlights`,
  `pages`, `series`, `language`, `md5`, `total_read_time`,
  `total_read_pages`. Concordance inserts rows for books known only from
  other devices (recorded in `foreign_books`) and joins a book's versions
  into one row (`join_versions`). It also recomputes the totals with
  `Store.BOOK_TOTALS_QUERY`, the same query as the statistics plugin.
- `page_stat_data`: `id_book`, `page`, `start_time`, `duration`,
  `total_pages`. Readings, one row per page view. Imported events are
  inserted, or the existing row is updated when the imported duration is
  larger.

On devices where KOReader leaves WAL off (`Store:statsWal()`), readers hold
a lock that writers must wait for. KOReader's own writes have no busy
timeout, so Concordance keeps every access short.

## Web app data folder

`concordance-web/ingest/ingest.lua` keeps three files in its data folder:

- `statistics.sqlite3`: KOReader's statistics schema, holding every device's
  readings.
- `state.sqlite3`: the plugin's state schema, as above.
- `devices.json`: what each device folder holds (not SQLite).

`app/library.py` loads books, annotations, book data and identity from
`state.sqlite3` into memory. It merges annotations across `id_pos` with the
plugin's rules (`tests/test_concordance_ingest.lua` compares the two). It queries readings from `statistics.sqlite3`
for each page it serves.
