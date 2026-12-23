# Concordance Repository Code Review

**Scope:** Full review of `concordance.koplugin` (~17.6k LOC Lua), `concordance-web` (~2.8k LOC Python/Lua/HTML/JS/CSS + Docker), `tools/`, `scripts/`, and `.github/workflows/` at commit `c4e44f6`.  
**Baseline:** `scripts/test.sh` passes (43 updatecore, 275 settings, 45 dropbox, 38 web library checks; 0 failures).

> [!IMPORTANT]
> Overall, Concordance is carefully engineered: the append-only segment protocol, dependency-injected testability, CRDT/LWW total ordering, UI-budgeted imports, read-only web ingest reuse, and XSS/SQLi hygiene in `concordance-web` are strong. The review below focuses on concrete, verified defects—primarily around **data-loss/convergence edge cases**, **credential leakage / CSRF / SSRF**, **unchecked file writes on flash-full (`ENOSPC`)**, and **web/plugin parity gaps**.

**Checked since:** see [Assessment of the Findings](#assessment-of-the-findings) for which hold up, and the [Plan](#plan) for fixing them.

---

## Summary by Severity

| Severity | Count | Key Themes |
| --- | --- | --- |
| **Critical** | 4 | Tier-pack range overlap data loss, unchecked pack writes before grace deletion, infinite annotation duplication loop, infinite collection rename ping-pong |
| **High** | 16 | Credential leaks & CSRF/SSRF (`cwa.py`, `main.py`, `plugin.lua`, `webdav.lua`, `keepalive.lua`, `settings/remote.lua`), stats/ann/coll/settings data loss & convergence bugs, updater code execution before validation, `library.py` parity bugs |
| **Medium** | 17 | Concurrency races, resource leaks, HTTP/XML/JSON/EPUB parsing edge cases, HTTP 500 crashes on boundary dates/titles, UI re-entrancy & workflow bugs |
| **Low / Hardening** | 8 | Container/CI/auth hardening, minor display & script edge cases |

---

## Critical Findings

### C1. Tier-packing creates overlapping ranges claiming segments they do not contain (permanent data loss)
- **Location:** [netjob.lua](../concordance.koplugin/concordance/sync/netjob.lua#L1052-L1095) (interacting with [netjob.lua](../concordance.koplugin/concordance/sync/netjob.lua#L753-L781), [netjob.lua](../concordance.koplugin/concordance/sync/netjob.lua#L831-L850), [netjob.lua](../concordance.koplugin/concordance/sync/netjob.lua#L974-L1015))
- **Problem:** When tier-1 packing splits a busy run at `cap`, both packs are numbered *after* the run—e.g. segments `1..30` split into `seg-31` (`holds 1..15`) and `seg-32` (`holds 16..30`). Later, when tier-2 packing iterates `units = { 31, 32, ... }` starting at `from = children[1].first` (`1`): if `take()` packs `units[1]` (`seg-31`) and hits `"full"` or `"failed"` on `units[2]` (`seg-32`), line 1091 uploads tier-2 pack `P1` with **`first = 1, last = 31`** (`P1.holds-1-31`).
  - `P1` does **not** contain segments `16..30`, yet its marker range `1..31` subsumes them.
  - Other devices importing `P1` before `P2` mark `16..30` as `seen` via `P1.covers`; on the next sync, `skipPacked` sees all of `seg-32`'s range `16..30` already in `dev_seen` and permanently skips `seg-32` (and `P2` if it only held `seg-32`).
  - After `Pack.GRACE` (7 days), `P1`'s deletion loop deletes `16..30` even if `P2` was never uploaded.
- **Fix:** Never emit a tier-pack boundary at `last = units[i]` if any remaining unpacked child `c` (`c.seq > last`) has `c.first <= last`. Group overlapping `[c.first, c.seq]` children into indivisible batches or abort emitting a split tier pack when a boundary would bisect another child's range.

### C2. Unchecked `f:write()` / `f:close()` in pack writer can publish a truncated pack and later delete all originals
- **Location:** [pack.lua](../concordance.koplugin/concordance/sync/pack.lua#L53-L59) (called from [netjob.lua](../concordance.koplugin/concordance/sync/netjob.lua#L943-L957))
- **Problem:** `writeLines` ignores the return values of `f:write(line, "\n")` and `f:close()`, unconditionally returning `true`. On `ENOSPC` or flash I/O error, a truncated `.jsonl` (missing the `{"t":"end",...}` trailer) is compressed, uploaded, verified by compressed size, marked with `.holds-first-last`, and recorded in `status.packs`. Every other device rejects the pack as bad, and after 7 days the owner deletes all original segments `first..last`. (Also note `netjob.lua:944` loses `cerr` if compression fails.)
- **Fix:** Check every `f:write()` and `f:close()` return value (or use `Util.writeFile`), removing the partial file on error. *(See also H4 for the same pattern in store exports, downloads, zstd, and settings sync.)*

### C3. Infinite annotation duplication loop from context-dependent keys in `AnnFormat.keys`
- **Location:** [format.lua](../concordance.koplugin/concordance/ann/format.lua#L195-L215), [store.lua](../concordance.koplugin/concordance/ann/store.lua#L210-L225), [store.lua](../concordance.koplugin/concordance/ann/store.lua#L290-L403)
- **Problem:** `AnnFormat.keys` keys an item by bare `dt` when `per_time[dt] == 1`, but switches to `dt .. "|" .. positionKey` (plus `#2`, `#3`) when `per_time[dt] > 1`. Whenever `ann_merged` ends up with both a non-deleted bare key `T` and a non-deleted `T|pos` key (triggered by first-look merge when Device A has 1 item at `T` and Device B has 2 items at `T`, or by concurrent delete of Item 2 on Device A + edit of Item 1 on Device B):
  1. `snapshot(items)` has `per_time[T] >= 2`, so it **never** produces bare key `T`—only `T|pos...`.
  2. `plan()` sees `T` missing from `snap` and emits `{ op = "add", key = T }`.
  3. `apply()` inserts another copy; `applied()` recomputes `snapshot()` (`per_time[T]` is now 3, keys `T|pos1`, `T|pos2`, `T|pos1#2`—still no `T`), so `pending` remains `1`.
  4. The next `observe()` records `T|pos1#2` as a brand-new local annotation and broadcasts it; the next `apply()` adds `T` again (`#3`, `#4`, ...), duplicating annotations without bound.
- **Fix:** Stop changing an existing annotation's key format based on `per_time[dt]`. Match items against existing keys in `merged`/`prev` before assigning a new key (or canonicalize to `dt|pos` with legacy bare-`dt` aliasing during matching/planning).

### C4. Infinite collection rename ping-pong (`"Name (2) (2)..."`) and clobbered renames in `CollSync:apply`
- **Location:** [coll.lua](../concordance.koplugin/concordance/book/coll.lua#L425-L450), [coll.lua](../concordance.koplugin/concordance/book/coll.lua#L479-L488)
- **Problem:** Line 481 ends `CollSync:apply` with `self:observe()` instead of `store:appliedMany(...)`. Whenever `freeName()` resolves a collision by appending `" (2)"`, `observe()` treats the synthetic local suffix as a fresh user rename at `now` and broadcasts it to `book_outbox`:
  1. **Two devices create `"To Read"` (`id1` on A, `id2` on B):** B creates `id1` locally as `"To Read (2)"` and `observe()` immediately exports `id1 = "To Read (2)"`. Concurrently A exports `id2 = "To Read (2)"`. Next sync, A receives `id1 = "To Read (2)"`, collides with `id2`, renames to `"To Read (2) (2)"`, and exports it—ping-ponging forever.
  2. **Rename chains/swaps (`id1: "A" -> "B"`, `id2: "B" -> "C"` where `id1 < id2`):** Pass 2 processes `id1` while `"B"` is still held by `id2`, renaming `id1` to `"B (2)"`, and `observe()` then broadcasts `"B (2)"`, clobbering `"B"` on every device.
- **Fix:** Replace `self:observe()` at line 481 with `store:appliedMany(...)` (matching `BookSync:apply` and `HistSync:_finishPut`), and resolve rename chains/swaps in pass 2 via deferred/two-phase renaming through temporary names.

---

## High Findings

### H1. `concordance-web`: Saved CWA password leaked to new server when `cwa_url` changes, compounded by CSRF bypass on plain-HTTP LAN deployments
- **Locations:** [main.py](../concordance-web/app/main.py#L660-L677), [main.py](../concordance-web/app/main.py#L690-L703), [cwa.py](../concordance-web/app/cwa.py#L129-L142)
- **Problem:**
  1. **Password retention across server change:** In `settings_save()`, when `cwa_url` changes (`changed_server = True`) and `cwa_password` is blank while `cwa_username` is non-empty, `cwa_password` is **not** cleared. `cwa.test()` then immediately sends `Authorization: Basic <user>:<saved_password>` to the new `cwa_url`.
  2. **CSRF middleware fails open on HTTP:** `SameOrigin` (`main.py:690-703`) checks only `Sec-Fetch-Site` and allows requests when the header is absent. Per the Fetch Metadata spec, browsers omit `Sec-Fetch-Site` on non-trustworthy origins (`http://<lan-ip>:8080`, the default deployment in `README.md` / `compose.yaml`). Any website visited by the user can submit a cross-site `POST /settings` (browsers automatically attach cached HTTP Basic Auth) with `cwa_url=https://attacker.example/opds&cwa_username=x&cwa_password=` and immediately harvest the saved Calibre-Web password.
- **Fix:** Clear `cwa_password` whenever the server origin (`scheme`, `hostname`, `port`) changes unless a new password is supplied, and validate `cwa.test()` before saving. Add proper CSRF token validation (signed double-submit cookie + form field) or check `Origin`/`Referer` and fail closed when `Sec-Fetch-Site` is absent.

### H2. `concordance-web`: Unvalidated `file://` URI scheme, HTTPS→HTTP credential downgrade, and unrestricted redirects in CWA OPDS client
- **Location:** [cwa.py](../concordance-web/app/cwa.py#L136-L162)
- **Problem:**
  1. OPDS `<link href>` values resolved via `urljoin` are passed directly to `urllib.request.urlopen()`, which handles `file://` URLs by default—allowing a malicious/MITM'd OPDS feed to read local files (and serve any file matching image magic bytes through `/cover/{id}`).
  2. Line 140 compares only `urlsplit(url).netloc == urlsplit(self.url).netloc` (not `.scheme`). An `https://` OPDS feed linking to `http://<same-host>/...` sends `Authorization: Basic` in cleartext.
  3. Cross-origin OPDS links (`next`, `subsection`, covers) and automatic HTTP 3xx redirects are unrestricted (SSRF to internal Docker/LAN services).
- **Fix:** Build an opener without `FileHandler`/`FTPHandler`/`DataHandler`, validate `scheme in ("http", "https")` before requests and inside a custom `HTTPRedirectHandler`, require matching `(scheme, netloc)` without HTTPS→HTTP downgrade before attaching `Authorization`, and restrict OPDS/cover links to the configured origin.

### H3. Plaintext WebDAV credentials persisted in synced `settings.lua`, leaked in `Host` / `Destination` headers, and insufficiently redacted when password contains `@`
- **Locations:**
  - [plugin.lua](../concordance.koplugin/concordance/plugin.lua#L262-L284) + [engine.lua](../concordance.koplugin/concordance/settings/engine.lua#L57)
  - [webdav.lua](../concordance.koplugin/concordance/sync/webdav.lua#L80-L84), [webdav.lua](../concordance.koplugin/concordance/sync/webdav.lua#L305-L308)
  - [keepalive.lua](../concordance.koplugin/concordance/sync/keepalive.lua#L32-L39), [keepalive.lua](../concordance.koplugin/concordance/sync/keepalive.lua#L79)
- **Problem:**
  1. `Plugin.normalAddress` preserves `userinfo@`, and `Plugin.serverChoice` writes it into `settings/concordance/settings.lua` (which is synced via `OWN_SYNCED`), persisting and uploading plaintext `user:pass@` embedded in a Cloud storage WebDAV address.
  2. `KeepAlive` sets `Host: parsed.authority`, which in LuaSocket includes `user:pass@`—breaking RFC 9110 (`400 Bad Request` on strict servers) and leaking credentials into proxy/server `Host` logs. `WebDav:put_new` similarly sends unredacted `self:url(path)` in the `Destination` header.
  3. `WebDav.redact` uses `[^/@]*@`, stopping at the *first* `@`: `https://user:p@ssword@host` redacts to `https://ssword@host`, leaking password suffixes into `crash.log` and UI dialogs.
- **Fix:** Change `WebDav.redact` to `url:gsub("^(%a[%w+.-]*://)[^/]*@", "%1")`; strip `userinfo` in `Plugin.normalAddress` and `WebDav:put_new`'s `Destination`; build `KeepAlive`'s `Host` header strictly from `parsed.host` and `parsed.port`.

### H4. Systematic unchecked file writes/closes across downloads, zstd, store exports, and settings sync + local I/O errors permanently blacklisting valid segments
- **Locations:**
  - [webdav.lua](../concordance.koplugin/concordance/sync/webdav.lua#L163-L176), [dropboxapi.lua](../concordance.koplugin/concordance/sync/dropboxapi.lua#L245-L258)
  - [zstd.lua](../concordance.koplugin/concordance/core/zstd.lua#L46-L61)
  - [engine.lua](../concordance.koplugin/concordance/sync/engine.lua#L1075-L1078), [engine.lua](../concordance.koplugin/concordance/sync/engine.lua#L1121-L1131), [ingest.lua](../concordance-web/ingest/ingest.lua#L181-L198)
  - [remote.lua](../concordance.koplugin/concordance/settings/remote.lua#L410-L423), [engine.lua](../concordance.koplugin/concordance/settings/engine.lua#L748-L755), [engine.lua](../concordance.koplugin/concordance/settings/engine.lua#L1058-L1078), [engine.lua](../concordance.koplugin/concordance/settings/engine.lua#L1144-L1164)
  - [stats/store.lua](../concordance.koplugin/concordance/stats/store.lua#L265-L271), [ann/store.lua](../concordance.koplugin/concordance/ann/store.lua#L540-L545), [book/store.lua](../concordance.koplugin/concordance/book/store.lua#L824-L829), [id/store.lua](../concordance.koplugin/concordance/id/store.lua#L390-L393)
- **Problem:** In LuaJIT, `file:write()` and `file:close()` return `nil, err` rather than throwing.
  1. `Remote.copyFile` ignores `dst:write`/`dst:close`, so `Engine.applyPending()` can overwrite real settings files with truncated/0-byte files on `ENOSPC` and then `os.remove(src)` the staged copy. Conflict backups in `syncTwoWay` also ignore `copyFile`/`remote:get` failures before overwriting the losing version.
  2. `SettingsEngine` ignores return values of `writeFile(manifest.out)`, `saveState()`, `writePending()`, and `applyPending`'s `saveTsv()`. If `saveState()` succeeds and `writePending()` fails, the next sync sees old unapplied local files as fresh edits and overwrites the server.
  3. WebDAV/Dropbox download sinks and `zstd.lua:writeAll` ignore write/close errors, silently producing truncated files. Then `sync/engine.lua` and `concordance-web/ingest/ingest.lua` classify **every** `zstd.decompressFile` failure (including `ENOSPC`/`EACCES`) as `kind = "format"` and record the segment in `bad_segments`, permanently skipping valid remote data. (`ingest.lua:181` also ignores `etag`/`mtime` when skipping bad segments.)
  4. All four domain store `export()` methods ignore `f:write`/`f:close` before renaming `tmp` to `out_path`.
- **Fix:** Check every `write`/`close` return value (cleaning up temp files on failure); write `pending.tsv` before `saveState()`; have `zstd.decompressFile` distinguish `"format"` vs `"io"` errors so only format/corruption errors enter `bad_segments`; check both `size` and `etag` in `ingest.lua`.

### H5. Auto-updater runs untrusted `_meta.lua` via `dofile` before validation, lacks signature verification, and leaves `manifest.url` unpinned
- **Location:** [updatecore.lua](../concordance.koplugin/concordance/updatecore.lua#L129-L137), [updatecore.lua](../concordance.koplugin/concordance/updatecore.lua#L166-L246)
- **Problem:**
  1. `UpdateCore.install` calls `pcall(dofile, staging .. "/_meta.lua")` (line 223) with full `os`/`io`/`ffi`/`require` privileges *before* verifying `main.lua` or `meta.version == manifest.version`.
  2. `manifest.sha256` is fetched from the same unsigned `plugin.json` without asymmetric signature verification (and KOReader's LuaSec `default_verify.patch` silently falls back to `verify = "none"` when no system CA bundle is found).
  3. `validManifest()` only checks `^https://`, not `https://github.com/<repo>/releases/download/`.
  4. `unpack()` has no uncompressed size cap on `reader:extractToMemory` (zip-bomb OOM risk), doesn't check `reader.err` after `iterate()`, and `removeTree()` uses `lfs.attributes` instead of `lfs.symlinkattributes`.
- **Fix:** Parse `_meta.lua` statically (like `plugin.lua:200-206`) or in an empty `setfenv` rejecting `\27` bytecode; pin `manifest.url` to the repo's release prefix; cap total unpacked bytes; check `reader.err`; use `lfs.symlinkattributes` in `removeTree()`; consider signing release metadata with a pinned Ed25519 public key.

### H6. `settings/remote.lua` follows HTTP redirects automatically, leaking `Authorization` headers across hosts or HTTPS→HTTP
- **Location:** [remote.lua](../concordance.koplugin/concordance/settings/remote.lua#L38-L77)
- **Problem:** `http.request{...}` omits `redirect = false`. LuaSocket's default `redirect = true` forwards the entire `headers` table—including `Authorization: Basic` / `Bearer`—to arbitrary redirect targets and across HTTPS→HTTP downgrades. File handles passed to `ltn12.source.file`/`sink.file` are also not explicitly closed on error, and `FILE_TOTAL_TIMEOUT` is never enforced in the sink.
- **Fix:** Pass `redirect = false` (or handle redirects manually without forwarding `Authorization` cross-origin or downgrading HTTPS), close file handles explicitly, and enforce total timeout.

### H7. Settings sync: concurrent runs clobber remote files before manifest OCC commit, and `discardPending()` deletes newly-pulled files from the server
- **Locations:** [engine.lua](../concordance.koplugin/concordance/settings/engine.lua#L634-L717), [engine.lua](../concordance.koplugin/concordance/settings/engine.lua#L1057-L1069), [engine.lua](../concordance.koplugin/concordance/settings/engine.lua#L1175-L1177)
- **Problem:**
  1. **OCC bypass / silent data loss:** `runOnce` only checks `manifest.tsv`'s version at line 1060, *after* `push()` (line 648) has already overwritten `files/<path>` unconditionally and line 706 has already deleted remote files. If Devices A and B edit the same file concurrently, A overwrites B's `files/<path>`, gets `"conflict"` on `manifest.tsv`, retries, and if the user picks "Keep the server's versions", A downloads its own overwritten copy and silently accepts `hash ~= r.h` (lines 634-637)—permanently destroying B's change.
  2. **`discardPending()` remote deletion:** When a newly-pulled staged file `P` (`lh == nil, b == nil`) is staged, `state.tsv` records `B[P] = H2`. Calling `Engine.discardPending()` removes `pending.tsv` only (leaving `staging/` orphaned and `B[P] = H2` intact). On the next sync, `lh == nil, rh == H2, b == H2` looks like a local deletion and executes `ctx.remote:delete(remotePath(P))`, deleting `P` across all devices.
- **Fix:** Use versioned/conditional remote writes and defer remote/direct deletions until manifest commit succeeds. In `discardPending()`, remove staged files and clear `state.tsv` entries for `op == "copy"` paths that don't exist on disk.

### H8. Self-deletion & data loss in `stats/store.lua` `loadGroups` + `joinVersionsIn`
- **Location:** [store.lua](../concordance.koplugin/concordance/stats/store.lua#L614-L652), [store.lua](../concordance.koplugin/concordance/stats/store.lua#L689-L716)
- **Problem:** `SELECT DISTINCT md5, title, authors FROM book` can return two rows for the same unrecorded `md5` whose titles normalize to the same `titleKey` (e.g., `"Dune"` and `"Dune:"`). Because `placed[md5]` is only set at line 645 (after the loop at 630-637), the same `md5` is added to `loose` twice, forming a group `{ md5, md5 }`. `versionRows` then emits each `book` row twice; if `rows[1]` is a foreign row, `joinVersionsIn` calls `mergeRow(stats, target.id, target.id)` (deleting every event from `target.id`) and then `DELETE FROM book WHERE id = target.id`—wiping the book and all its statistics.
- **Fix:** Deduplicate `md5` when building `loose`, guard `if r.id ~= target.id` in `joinVersionsIn`, and guard `if from == to then return {} end` in `mergeRow`.

### H9. Partial statistics import can permanently strand `book.total_read_time = 0` / `total_read_pages = 0`
- **Location:** [store.lua](../concordance.koplugin/concordance/stats/store.lua#L814-L823), [store.lua](../concordance.koplugin/concordance/stats/store.lua#L929-L935), [store.lua](../concordance.koplugin/concordance/stats/store.lua#L1049-L1080)
- **Problem:** When a large segment pauses at `opts.stop()`, `mergeSegment` returns `"partial"` before calling `Store.recomputeTotals`, and `importSegments` commits both databases without marking the segment `seen`. If interrupted before completion (app exit/crash/error), any book whose row and events finished in Part 1 is committed with `0` totals; on retry, `onBook` sees `#rows > 0` and `onEvent` sees identical events, so `summary.affected` never includes that book again and its totals remain `0` forever.
- **Fix:** Recompute totals for `s.affected` before committing each partial batch (or persist pending `affected` book IDs in `state`).

### H10. Order-dependent metadata tie-breaking (CRDT divergence) in `stats/store.lua:onBook`
- **Location:** [store.lua](../concordance.koplugin/concordance/stats/store.lua#L815-L837)
- **Problem:** Foreign book rows are stored with `rec.title or "N/A"`, `rec.authors or "N/A"`, etc., but the equal-`last_open` tie-breaker compares `Codec.bookMetaKey(rec)` (where `nil` -> `""`) against `Codec.bookMetaKey(target)` (where `nil` was stored as `"N/A"`). Importing `(authors = "Frank Herbert")` vs `(authors = nil)` at the same `last_open` yields `"Frank Herbert"` in one order and `"N/A"` (`'F' < 'N'`) in the other.
- **Fix:** Normalize `rec` fields with `or "N/A"` before calling `Codec.bookMetaKey(rec)`.

### H11. `AnnStore:resolveHeld("remove")` silently loses deletions under clock skew or across `id_pos` versions; `CollSync:_ids` reuses deleted collection IDs
- **Locations:** [ann/store.lua](../concordance.koplugin/concordance/ann/store.lua#L483-L505), [book/coll.lua](../concordance.koplugin/concordance/book/coll.lua#L122-L129)
- **Problem:**
  1. `resolveHeld("remove")` loads `loadMerged` (not `loadEffective`) and creates tombstones at `updated = now` without bumping past `m.updated`. If a held annotation came from a device with a fast clock (`m.updated >= now`) or an `id_pos` peer, `wins()` rejects the deletion (or loses in `loadEffective`), `ann_held` is still cleared, and the annotations resurrect.
  2. `CollSync:_ids` line 125 only avoids collisions when `not m.deleted`. Recreating a previously deleted collection name reuses its deterministic ID `md5(name):sub(1,16)`, resurrecting old book memberships from other devices or immediately losing to the old tombstone under clock skew.
- **Fix:** In `resolveHeld`, use `loadEffective`, bump `upd = math.max(now, m.updated + 1)`, and mark observed `id_pos` peers `pending = 1`. In `CollSync:_ids`, generate a fresh random ID whenever `m` exists (including `m.deleted`).

### H12. Stale `open_file` captured across async UI-tick chunks causes open-book sidecar corruption and mass deletions
- **Locations:** [ann/sync.lua](../concordance.koplugin/concordance/ann/sync.lua#L317-L345), [ann/sync.lua](../concordance.koplugin/concordance/ann/sync.lua#L462-L519), [book/sync.lua](../concordance.koplugin/concordance/book/sync.lua#L639-L690)
- **Problem:** `AnnSync:writeAll`/`scan` and `BookSync:refresh`/`writeAll` capture `open_file` once before scheduling multi-tick chunked work. If the user opens a queued book mid-loop, `writeAll` updates its sidecar on disk and advances `ann_local`/`book_local`; when the user closes the book, KOReader overwrites the sidecar from its stale in-memory state, and `onClose` observes the missing synced items as local deletions/edits—propagating them to every device.
- **Fix:** Re-read the active `ReaderUI` document file (and `incognito()`) inside each chunked `step()`.

### H13. Restored/behind device reuses deleted pack sequence numbers on upload conflict (silent data loss)
- **Location:** [netjob.lua](../concordance.koplugin/concordance/sync/netjob.lua#L525-L536)
- **Problem:** On `put_new` conflict (`ok == false`), `netjob.lua:536` computes `freeAbove(math.max(floor, next_seq), names, def)` instead of jumping above `highest(def, names)` and `own-meta.json`'s `packed` floor. If `seg-7..20` were packed into `seg-21` and deleted, `freeAbove` picks `seg-7`—a slot every other device already recorded in `seen_segments`, so the new upload is silently ignored everywhere.
- **Fix:** On conflict, call `readOwnMeta()` if unread and set `next_seq = math.max(floor, floorOf(stream), highest(def, names), next_seq) + 1`.

### H14. `Engine:_collect` calls `stats` `markExported`/`markClean` outside `pcall`, dropping packs, other uploads, scans, and downloads on transient SQLite error
- **Location:** [engine.lua](../concordance.koplugin/concordance/sync/engine.lua#L745-L755)
- **Problem:** Unlike `ann`/`book`/`id` (lines 769-777), `d.store:markExported` and `d.store:markClean` are not wrapped in `pcall`. A transient `SQLITE_BUSY` aborts `_collect` via `_fail` before recording verified uploads for other streams, recording completed identity scans, persisting newly created packs (`_packs` -> orphaned packs on server), or starting imports.
- **Fix:** Wrap `markExported` and `markClean` in `pcall` and report failures via `self:_problem(...)`.

### H15. Protocol/parser defects in Transport & Codec (`KeepAlive` `1xx` desync, WebDAV self-closing XML, Dropbox Unicode `list_tree` & unencoded refresh token, `Codec.decodeNumber`, `NetJob.pack` O(seq) hang)
- **Locations:**
  - [keepalive.lua](../concordance.koplugin/concordance/sync/keepalive.lua#L89-L97): Only loops on `code == 100`. WebDAV `102 Processing` or `103 Early Hints` exits early, leaving the real response unread on the pooled TCP socket (connection desynchronization). Also doesn't check `if not code` after a second `receivestatusline()`, crashing in `hasBody`.
  - [webdav.lua](../concordance.koplugin/concordance/sync/webdav.lua#L203-L224): Patterns like `<[%w]*:?getetag[^>]*>%s*(.-)%s*</` match self-closing 404 propstat tags (`<D:getetag/>`), capturing subsequent XML (`<D:getlastmodified/>`) as the ETag/modified date; `[%w]*:?` also rejects valid prefixes with `-`, `_`, `.`.
  - [dropbox.lua](../concordance.koplugin/concordance/sync/dropbox.lua#L119-L130): `p:lower()` is ASCII-only while Dropbox's `path_lower` is Unicode-folded, causing empty listings and `missingOwn` on non-ASCII sync folders (e.g. `Bücher`, `Édition`).
  - [dropboxapi.lua](../concordance.koplugin/concordance/sync/dropboxapi.lua#L86): Concatenates `server.password` into `application/x-www-form-urlencoded` without URL-encoding (`+`, `&`, `=`, `%` break OAuth refresh).
  - [codec.lua](../concordance.koplugin/concordance/core/codec.lua#L190-L198): `^-?%d+%.?%d*[eE]?[-+]?%d*` accepts `"1-2"` (returning `nil` with no error) and `"1e999"` (`math.huge`), which later throws an uncaught `Codec.encode` error inside `AnnFormat`/`BookFormat` import that is misclassified as `"db"` rather than `"format"`, wedging sync forever.
  - [netjob.lua](../concordance.koplugin/concordance/sync/netjob.lua#L816), [netjob.lua](../concordance.koplugin/concordance/sync/netjob.lua#L866), [netjob.lua](../concordance.koplugin/concordance/sync/netjob.lua#L976): `while first <= top` and `for n = m[2], m[3]` iterate integer-by-integer with no upper bound on `segmentSeq`; a single stray high-numbered file (e.g. timestamp-named) hangs every full listing until killed (or infinite-loops above `2^53`).
- **Fix:** Loop `KeepAlive` on `100..199` (except `101`) and check `code`; parse only `200 OK` `<propstat>` blocks and exclude `/>` in WebDAV XML; derive Dropbox `list_tree` prefix from Dropbox's own root entry; URL-encode `refresh_token`; tighten `decodeNumber` and reject non-finite numbers; bound `segmentSeq` and iterate over sorted keys of `segs`.

### H16. `concordance-web` parity bugs: `library.py` fails to merge/deduplicate `ann_merged` across `id_pos` peers and drops all book data on title-joined books
- **Locations:** [library.py](../concordance-web/app/library.py#L572-L580), [library.py](../concordance-web/app/library.py#L608-L635), [library.py](../concordance-web/app/library.py#L385-L390)
- **Problem:**
  1. **Ghost & duplicate highlights:** `library.py:575` queries `SELECT ... FROM ann_merged WHERE deleted = 0` without merging across `id_pos` peers by `(updated, device, hash)` (unlike `ann/store.lua:loadEffective`). Deleting or editing a highlight on one `id_pos` edition leaves deleted/stale duplicates visible in `/book/{id}`, `/highlights`, and `highlights.md`.
  2. **Lost book data on title-joined unrecorded books:** When two unrecorded files join by title with no recorded anchor, `title_groups()` puts *every* member into `by_title`. Lines 627-629 then execute `if m in by_title: continue`, skipping every edition and leaving `book.props = {}` (dropping status, rating, review, metadata, collections, and history—and deleting the book entirely if it has no reading time or highlights). Conversely, `Book._synced_progress` (lines 385-390) forgets to skip `e.by_title`.
- **Fix:** Resolve `ann_merged` (including `deleted = 1` and `hash`) across `pos_of` groups using `Record.beats`. Don't discard all editions' `props` when every member of a group is in `by_title`, and exclude `e.by_title` in `_synced_progress` when recorded editions exist.

---

## Medium Findings

| # | Area | Location | Summary & Fix |
| --- | --- | --- | --- |
| **M1** | Web | [main.py](../concordance-web/app/main.py#L349-L351) | **HTTP 500 exporting Markdown for non-Latin-1 titles:** `str.isalnum()` allows Unicode letters, which fail Starlette's `latin-1` `Content-Disposition` encoding. Restrict `filename=` to ASCII and add RFC 5987 `filename*=UTF-8''...`. |
| **M2** | Web | [main.py](../concordance-web/app/main.py#L134), [main.py](../concordance-web/app/main.py#L391-L443) | **HTTP 500 & negative SVG `viewBox` on boundary/future dates:** `/stats?year=0`, `9999`, `2027`, `/day/0001-01-01`, `/?month=0001-01` raise `ValueError`/`OverflowError` or emit negative SVG widths. Validate year/date bounds. |
| **M3** | Web | [cwa.py](../concordance-web/app/cwa.py#L209-L236), [cwa.py](../concordance-web/app/cwa.py#L455-L481), [main.py](../concordance-web/app/main.py#L78-L83) | **CWA concurrency races & `snapshot()` mutation:** An in-flight crawl finishing after `forget()` overwrites the new server's `catalog_url`/`read_at`; `forget()` racing with `cover()` causes `FileNotFoundError` (500); `meta_path.write_text` is non-atomic; `snapshot()` mutates shared `Book.catalog` in place under `O(N)` lock acquisitions per request (even for `/cover/{id}`). Use a crawl generation counter, atomic writes, and immutable catalog snapshots. |
| **M4** | Web | [cwa.py](../concordance-web/app/cwa.py#L144-L162) | **Uncaught `HTTPException`/`ValueError`/`UnicodeError` in `CWA._get()`:** Invalid port/URL or `IncompleteRead` throws HTTP 500 on `/settings` (after already saving the bad URL) and `/cover/{id}`. Catch and wrap in `CWAError`. |
| **M5** | Web | [main.py](../concordance-web/app/main.py#L114), [library.py](../concordance-web/app/library.py#L733-L817) | **Blocking SQLite reads on asyncio loop & startup table race:** Per-request SQLite calls run synchronously in `async def` handlers and don't catch `OperationalError` if `statistics.sqlite3` is mid-creation. Offload via `asyncio.to_thread` and handle missing tables. |
| **M6** | Web Ingest | [ingest.lua](../concordance-web/ingest/ingest.lua#L113-L219) | **`refreshGroups()` skipped after mid-run failure:** `id` segments commit to `seen_segments` first, then `book`/`ann`/`stats` run, and `refreshGroups()` runs only at the end. A failure in `book`/`ann`/`stats` permanently leaves `id_groups`/`id_pos` stale. Call `refreshGroups()` immediately after the `id` stream. |
| **M7** | Ann / Book | [ann/format.lua](../concordance.koplugin/concordance/ann/format.lua#L65-L75), [ann/format.lua](../concordance.koplugin/concordance/ann/format.lua#L163-L169), [book/sync.lua](../concordance.koplugin/concordance/book/sync.lua#L108-L116) | **Sparse table & negative-epoch bugs:** `AnnFormat.toJson` checks `#v == count` without checking contiguous `1..n` keys (breaking sparse multi-page PDF `ext` tables with `"can't sync a nil"`). `parseTime`/`dateTime` can return negative epoch values east of UTC on unset `1970-01-01` RTCs, which `validRecord` rejects (`bad upd`), blocking the outbox. |
| **M8** | Domain Sync | [ann/sync.lua](../concordance.koplugin/concordance/ann/sync.lua#L282-L295), [ann/sync.lua](../concordance.koplugin/concordance/ann/sync.lua#L315-L458), [book/store.lua](../concordance.koplugin/concordance/book/store.lua#L229-L242), [book/sync.lua](../concordance.koplugin/concordance/book/sync.lua#L550-L674) | **Re-entrancy guard leaks & closed-book sidecar gaps:** `writing`/`refreshing`/`scanning`/`asking` flags can stick `true` forever if setup DB calls throw; `AnnSync:writeClosed` wipes `pageno` on `replace`; `BookStore:updateWrite` skips `write=1` for `progress` deletion when `has_status == false`; `setBookState({ status = false })` leaves stale `percent_finished`. |
| **M9** | Identity | [progresshook.lua](../concordance.koplugin/concordance/id/progresshook.lua#L22-L37), [progresshook.lua](../concordance.koplugin/concordance/id/progresshook.lua#L97-L102), [id/store.lua](../concordance.koplugin/concordance/id/store.lua#L274-L276), [id/store.lua](../concordance.koplugin/concordance/id/store.lua#L484-L501) | **ProgressHook crash & IdStore link flaws:** `ProgressHook` dereferences `nil` `body` when `own` is a non-table and crashes comparing non-numeric `percentage`/`timestamp`; `IdStore:usedFacts` marks `catalog[uuid]` from discarded/disagreeing links; `IdStore:link` silently drops links with `title`/`authors` > 1024 bytes (orphaning `Identity.setBookState`). |
| **M10** | EPUB Scan | [scan.lua](../concordance.koplugin/concordance/id/scan.lua#L83-L137), [scan.lua](../concordance.koplugin/concordance/id/scan.lua#L224-L262) | **EPUB XML & `ffiArchive` gaps:** Single-quoted XML attributes (`full-path='...'`), XML entities/percent-encoding in `opf_path`/`href`, and `<!-- comments -->` aren't handled; `entry.size > IdScan.BIG` throws if `size` is `nil`, and callback errors leak `file`/temp files. |
| **M11** | Core | [json.lua](../concordance.koplugin/concordance/core/json.lua#L16-L163), [schema.lua](../concordance.koplugin/concordance/core/schema.lua#L50-L63), [sqlstore.lua](../concordance.koplugin/concordance/core/sqlstore.lua#L102-L113), [segment.lua](../concordance.koplugin/concordance/core/segment.lua#L89-L159) | **Core resource & parser issues:** `json.lua` lacks nesting depth limit, drops array `null`s, mishandles lone high surrogates, and shares `Codec`'s broken number regex; `Schema.ensure` `PRAGMA schema_version` cache can collide if `state.sqlite3` is recreated; `SqlStore.transaction` leaks `conn` if `BEGIN IMMEDIATE` fails and doesn't reset cached statements before `COMMIT`/`ROLLBACK`; `Segment.read` leaks its FD if a callback throws. |
| **M12** | Subprocess / Engine | [subprocess.lua](../concordance.koplugin/concordance/subprocess.lua#L15-L38), [sync/engine.lua](../concordance.koplugin/concordance/sync/engine.lua#L518), [sync/engine.lua](../concordance.koplugin/concordance/sync/engine.lua#L678), [sync/engine.lua](../concordance.koplugin/concordance/sync/engine.lua#L1181-L1188) | **Pipe deadlock, wall-clock timeouts, and unreaped child races:** `Subprocess.start`/`collect` can deadlock if `dump()` exceeds the 64 KB Linux pipe buffer, and `decode` runs Lua expressions via `loadstring` despite its docstring; `sync/engine.lua` uses wall-clock `os.time()` (vulnerable to post-wake NTP jumps) instead of monotonic `d.clock()` for subprocess/pack/scan deadlines, and clears `self.running` before a killed subprocess is reaped. |
| **M13** | Transport | [dropboxapi.lua](../concordance.koplugin/concordance/sync/dropboxapi.lua#L79-L129), [keepalive.lua](../concordance.koplugin/concordance/sync/keepalive.lua#L58-L105), [webdav.lua](../concordance.koplugin/concordance/sync/webdav.lua#L137-L176) | **Transport reliability:** `DropboxApi:auth` drops network error details (`"Dropbox login failed (nil)"`); `DropboxApi:send` fails to retry after `401 expired_access_token` on try `MAX_TRIES`; `KeepAlive` ignores `HTTP/1.0` default-close and uses case-sensitive `Transfer-Encoding: Identity`; `WebDav:request` mutates caller `headers` and leaks FDs on error. |
| **M14** | Settings Sync | [settings/engine.lua](../concordance.koplugin/concordance/settings/engine.lua#L486-L518), [settings/engine.lua](../concordance.koplugin/concordance/settings/engine.lua#L682-L693), [settings/remote.lua](../concordance.koplugin/concordance/settings/remote.lua#L115-L137), [settings/remote.lua](../concordance.koplugin/concordance/settings/remote.lua#L306-L370) | **Symlinks, unchecked delete, `dd` hash, WebDAV XML:** `scan()` follows symlinks (leaking excluded/out-of-tree files and amplifying symlink loops 32×); unchecked `os.remove(full)` resurrects deleted direct files; `dropboxContentHash` accepts empty-input SHA-256 if `dd` fails; `settings/remote.lua` `xmlText` crashes on non-numeric `&...;` and corrupts `>= 128` via `% 256`, misclassifies `<D:iscollection>0</D:iscollection>` as a folder, and omits `/` in `MKCOL`. |
| **M15** | Plugin UI | [main.lua](../concordance.koplugin/main.lua#L188-L234), [main.lua](../concordance.koplugin/main.lua#L489-L658), [plugin.lua](../concordance.koplugin/concordance/plugin.lua#L973-L977) | **UI & lifecycle bugs:** `syncSettings` has no busy guard (gesture/menu can launch overlapping sync subprocesses); dismissing `askConflicts` by tapping outside or returning early on errors in `reportSettings` suppresses `askForRestart` for staged settings; `canRun` ignores `plugins_disabled.statistics`; `Concordance.trigger` scans highlights/books even when only one is enabled and can strand the `"Syncing…"` toast if Wi-Fi drops mid-refresh. |
| **M16** | Quickstart | [quickstart.lua](../concordance.koplugin/concordance/quickstart.lua#L90-L131) | **Stale server retry & broken Back button:** `"Try again"` retests the stale `s` table captured before editing Cloud storage instead of re-reading `Quickstart.servers()`; `"Back"` on check-failed / not-connected sub-screens runs `W:back()` (exiting the menu wizard instead of returning to the server list). |
| **M17** | Updater | [updatecore.lua](../concordance.koplugin/concordance/updatecore.lua#L77-L99), [updatecore.lua](../concordance.koplugin/concordance/updatecore.lua#L269-L298) | **Unbounded background poll & missing standby/total-timeout enforcement:** `inBackground()` polls every 0.5s with no deadline/kill fallback or `preventStandby()`, and `UpdateCore.fetch()`'s custom sink never enforces `FILE_TOTAL_TIMEOUT`. |

---

## Low Findings & Hardening

1. **Web container, auth & headers** ([Dockerfile](../concordance-web/Dockerfile#L5-L51), [main.py](../concordance-web/app/main.py#L700-L760), [settings.py](../concordance-web/app/settings.py#L37)): `--forwarded-allow-ips *` trusts spoofed `X-Forwarded-*` headers from direct clients; setting only one of `WEB_USERNAME`/`WEB_PASSWORD` silently disables auth without warning; header `.decode()` throws `UnicodeDecodeError` on non-UTF-8 `latin-1` bytes; missing `X-Content-Type-Options: nosniff` / `X-Frame-Options: DENY`; `os.fchmod(fd, 0o600)` is safer than `os.open(..., 0o600)` if `settings.tmp` already exists.
2. **Web minor bugs** ([highlights.html](../concordance-web/app/templates/highlights.html#L32), [sync.py](../concordance-web/app/sync.py#L44-L78), [library.py](../concordance-web/app/library.py#L586-L592), [library.py](../concordance-web/app/library.py#L784-L814)): Unencoded `color`/`notes` in `/highlights` pagination links; `Syncer.stop()` doesn't kill/reap an active `luajit` subprocess on shutdown; `/versions` shows withdrawn `unlink`'d Athenæum links; `daily_books()` counts `DISTINCT p.page` while `period_stats()`/`_load()` count `DISTINCT p.id_book || ':' || p.page`; defensive string-type coercion needed for numeric `meta.*` and untyped annotation fields.
3. **Identity & Store edge cases** ([identity.lua](../concordance.koplugin/concordance/identity.lua#L80-L105), [identity.lua](../concordance.koplugin/concordance/identity.lua#L255), [stats/store.lua](../concordance.koplugin/concordance/stats/store.lua#L218), [stats/store.lua](../concordance.koplugin/concordance/stats/store.lua#L610), [stats/store.lua](../concordance.koplugin/concordance/stats/store.lua#L861), [book/store.lua](../concordance.koplugin/concordance/book/store.lua#L263-L278)): `identity.lua` caches `{}` on transient DB error, calls `deps.refresh()` outside `pcall`, and skips `normalizeUuid` in `bookState`; `stats/store.lua` omits `total_pages` tie-breaker in `onEvent`, counts retracted-only links as `recorded`, and string-interpolates `state_path` in `ATTACH DATABASE`; `BookStore:snapshot` allows `{ name = ... }` on book `coll.<id>` that `BookFormat.validRecord` later rejects.
4. **Plugin lifecycle** ([main.lua](../concordance.koplugin/main.lua#L134-L135), [main.lua](../concordance.koplugin/main.lua#L1049-L1073)): `askMovedServer()` can pop up over a book opened within 20s of startup; `settings_sync` static submenu doesn't hide `"Start a list of what to sync…"` immediately on `updateItems()`; `Engine.listEmpty` skips `#` comments but not `;` comments (unlike `Engine.compile`).
5. **Dropbox empty token & minor codec/netjob polish** ([dropboxapi.lua](../concordance.koplugin/concordance/sync/dropboxapi.lua#L94-L97), [netjob.lua](../concordance.koplugin/concordance/sync/netjob.lua#L421), [netjob.lua](../concordance.koplugin/concordance/sync/netjob.lua#L460-L465), [codec.lua](../concordance.koplugin/concordance/core/codec.lua#L151)): `DropboxApi:auth` allows `nil`/empty long-lived token; `deviceName:sub(1, 64)` can split multi-byte UTF-8; `writeOwnMeta` ignores write/close errors; `Codec.decodeString` rejects RFC 8259-legal `0x7F` via `%c`.
6. **Tooling & scripts** ([concordance-dump.lua](../tools/concordance-dump.lua#L503-L507), [sync-dump-codec.sh](../scripts/sync-dump-codec.sh#L13-L20)): Embedded codec in `concordance-dump.lua` is byte-for-byte in sync with `core/codec.lua`, but `decompress()` lacks `zstd.lua`'s 32 MB cap; `sync-dump-codec.sh` silently wipes the embedded codec if `$src` is unreadable and doesn't trap `$tmp` cleanup.
7. **CI workflow permissions** ([release.yml](../.github/workflows/release.yml#L31-L33)): Top-level `contents: write` / `packages: write` grants write tokens to the read-only `plan` job; scope write permissions per-job (`image` and `release` only), and consider pinning third-party GitHub Actions to commit SHAs.

---

## Notable Strengths

- **Thoughtful distributed sync design:** Append-only sequence-numbered segments with conditional create (`MOVE Overwrite: F` / Dropbox `strict_conflict`), crash-safe `stats`-before-`state` commit ordering with per-segment savepoints, resumable UI-budgeted imports, and `Problems.report` runtime compatibility probing of upstream KOReader APIs.
- **Clean architecture & testability:** Pure-Lua core/engine modules cleanly decoupled from KOReader UI via dependency injection, plus `concordance-web` reusing the real Lua plugin stores against a read-only mount rather than reimplementing segment decoding/merging.
- **Strong web baseline hygiene:** Jinja2 autoescaping intact across all templates, `html.escape` throughout `charts.py`, `textContent`-only DOM updates in `app.js`, parameterized SQLite queries, `secrets.compare_digest` for Basic Auth, non-root Docker user (`UID 1000`), and magic-byte cover validation.

---

## Assessment of the Findings

Each finding above was checked against the code at `c4e44f6` and, where it matters, against KOReader's and LuaSocket's sources. The findings themselves are left as they were written; corrections are here.

**Result:** most are real. No Critical or High finding is wrong outright, but several are narrower than stated, some of their sub-claims are wrong, and a few are worse than stated. The ones to fix first are C1, C3, C4, H1, H2, H7, H9, H12 and part 2 of H16: each was reproduced, H12 only as the calls to the store.

How each was checked:

- **Reproduced**: a throwaway script against the repository's own modules showed the wrong result. The scripts aren't in the repository; the plan turns them into tests.
- **Read**: follows from reading the code. Not run.

"Priority" is the suggested one after checking: **1** fix first, **2** fix next, **3** when convenient, **–** nothing to do. The summary table above counts 8 Low findings; 7 are listed.

### Critical and High

| # | Verdict | Checked | Priority | Notes |
| --- | --- | --- | --- | --- |
| **C1** | Valid, narrower | Reproduced | 1 | 60 segments split in three at the cap gave a tier-2 pack marked 1–61 that held only 1–20. A new reader whose first sync stopped after that pack never got 21–60. A sync that wasn't cut short lost nothing. The loss is on the reader: the data is still on the server in the other packs, so the owner's deletion a week later doesn't destroy it, as long as those packs are there. |
| **C2** | Valid, narrower | Read | 2 | The missing checks are real, and so is the lost `cerr`. For a bad pack to be published, the disk must be full for the plain file and have room again for the compressed one, so it's unlikely. Suggested severity: High. |
| **C3** | Valid | Reproduced | 1 | One item at a time on A, two at the same time on B: the lists grew in every round of a sync and an open (A from 4 to 12 items in four more rounds). Step 4 is wrong: `applied()` records the copies as this device's, so they are **not** sent to others. Each affected device grows its own. |
| **C4** | Valid | Reproduced | 1 | With both devices syncing in lockstep the names settle at "To Read (2) (2)". Syncing one at a time in a random order, 20 of 40 runs were still growing at the end, one to over 20 suffixes. A rename chain (when the IDs sort that way) and a swap both left a wrong "(2)" name on every device. Scenario 1 needs two collections *renamed* to one name, or IDs that differ: the same name made on two devices gets the same ID and is fine. |
| **H1** | Valid | Reproduced | 1 | With the password left empty, the saved one was sent to the new address. A post with another site's `Origin` and no `Sec-Fetch-Site` was accepted. |
| **H2** | Valid, worse | Reproduced | 1 | `file://` is read. Also, `urllib` keeps the `Authorization` header on a redirect, so a redirect to **another host** gets the login. The finding only calls redirects unrestricted. |
| **H3** | Valid | 3: reproduced; 1, 2: read | 2 | Only matters when the login is part of the address (Cloud storage has its own fields for it). KeepAlive also doesn't turn a login in the address into an `Authorization` header, as LuaSocket does, so stripping it must keep the login working. |
| **H4** | Mostly valid | Read | 2 | Valid: `Remote.copyFile`, conflict copies, `saveState` before an unchecked `writePending`, the four exports, download sinks, and any decompression failure counted as a bad file. Corrections: `zstd.writeAll` does check `write` (not `close`); a failed `manifest.out` write stops the sync safely; a truncated download is not skipped for good, as its size no longer matches the listing. Only a complete download that fails to unpack for lack of space is. |
| **H5** | Partly valid | Read | 3 | Running `_meta.lua` early crosses no boundary: the zip's SHA-256 is already checked, and its `main.lua` runs with full rights at the next start. Pinning the URL, a size cap and `reader.err` are cheap hardening. **Worse than stated:** `purgeDir` follows links, so if the plugin folder is itself a symlink (a development checkout), an update empties the folder it points to. That part is priority 2. |
| **H6** | Partly valid | Read | 2 | The login is forwarded to another host on a redirect. The HTTPS→HTTP part is wrong: LuaSocket refuses that redirect. The unclosed files don't matter much (a short-lived subprocess). The missing total timeout is real. |
| **H7** | Valid, worse | Reproduced | 1 | (1) B's edit was lost: A picked "the server's version" and got its own. (2) A new file was deleted from the server after `discardPending()`. An **existing** file is affected too: the old version was sent over the new one. The menu does say the next sync sends this device's settings, so that may be intended; deleting files never put in place isn't. |
| **H8** | Valid, not reachable as far as I can see | Reproduced with forced rows | 3 | Two *foreign* rows for one MD5 wiped the book. I found no way for the plugin to make them: an import only adds a row when there is none. Suggested severity: Low, but the guard is one line. |
| **H9** | Valid | Reproduced | 1 | After a restart and a full import, a book had its 10 readings and a total time of 0. The same happens when a later part of the segment is bad. |
| **H10** | Valid | Reproduced | 3 | The two orders gave "Frank Herbert" and "N/A". It only affects shown metadata, on a tie. Fix it in `Codec.bookMetaKey`, so `Pack` agrees with `Store`. |
| **H11** | 1: valid; 2: mostly not | 1: reproduced; 2: tried | 2 | (1) Twelve deletions confirmed with "Remove everywhere" recorded nothing, and all twelve came back. (2) Making a deleted collection again worked and stayed empty on both devices. What's left is a clock running behind on a device that never had the collection. A random ID, as suggested, would give two devices different IDs for the same name. |
| **H12** | Valid, worse | Store calls reproduced; timing read | 1 | Saving the older list recorded the new item as deleted, for every device. It needn't wait for the book to close: `writeClosed` and the scan observe the sidecar themselves. More than 5 at once are held and asked about; up to 5 go silently. |
| **H13** | Valid, other cause | Reproduced | 2 | With a full listing, the number is right (23), because `meta.json` is read. It goes wrong (7) on an ordinary sync, or when listing the device's own folder fails, and there is **no conflict** then, as 7 is free. The suggested fix, on conflict only, would miss it. |
| **H14** | Valid | Read | 3 | The result is repeated uploads and packs without a record, not lost data. Unlikely, with one writer and a 5 s wait. Suggested severity: Medium. |
| **H15** | Mixed | Partly reproduced | 3 | See the next table. |
| **H16** | Valid | Reproduced | 1: 2; 2: 1 | (1) A highlight deleted under the other file of a pair was still shown. (2) Two unrecorded files with the same title and a status, but no readings or highlights, disappeared from the site altogether. With readings, they'd stay but lose their status and other book data. |

H15 in parts:

| Part | Verdict | Notes |
| --- | --- | --- |
| KeepAlive `1xx` | Valid, rare | The "crash" is caught, so it's only a failed request. |
| WebDAV self-closing tags | Valid, low impact | Only when a server leaves out the property. |
| Dropbox folder names | Valid, narrower | Only *uppercase* letters outside ASCII (`Édition`). `Bücher` works: its `ü` is already lowercase. |
| Refresh token not encoded | Hardening | Dropbox's tokens don't use those characters. |
| `decodeNumber` | Valid (reproduced) | `1e999` gives infinity; `1-2` gives nothing, and vanishes from a list. Needs a corrupt or foreign segment, but then every sync stops on it. |
| Unbounded loops | Valid | Needs a stray high-numbered file in the device's own folder. |

### Medium

| # | Verdict | Checked | Priority | Notes |
| --- | --- | --- | --- | --- |
| **M1** | Valid | Reproduced | 1 | `戦争と平和` fails to encode. Latin-1 titles don't fail. |
| **M2** | Mostly valid | Reproduced | 2 | Years 0, 1, 9999 and 10000, `/day/0001-01-01`, `/day/9999-12-31` and `/?month=0001-01` give a 500. 2030 gives a negative width; 2027 is fine today. |
| **M3** | Valid | Read | 2 | The race that files an old crawl under the new address matters most. |
| **M4** | Valid | Reproduced | 1 | A bad port, a bad IPv6 address and an over-long host name each escape as other exceptions. |
| **M5** | Valid | Read | 3 | Slow pages rather than wrong ones, for one user. |
| **M6** | Valid | Read | 2 | The groups stay out of date until another identity segment arrives. |
| **M7** | Valid | 1: reproduced; 2: read | 1: 3; 2: 2 | (1) Most tables with gaps encode correctly (`"~lua"` form), but one whose length happens to equal its count, such as `{1, 2, 4, 100}`, raises `can't sync a nil`. (2) Negative times are real, and would keep a device's own uploads from ever clearing. |
| **M8** | Mostly valid | Read | 2 | The flags that stay set are the part that matters: that work then stops until a restart. The lost `pageno` is probably harmless, as KOReader works it out again. |
| **M9** | Partly valid | Read | 3 | The hook's crash needs a reply that isn't a table. The `usedFacts` point looks intended. Dropping links with over-long titles is real, and rare. |
| **M10** | Partly valid | Read | 3 | Single quotes, entities and comments: valid. `href` percent-encoding **is** handled, and `entry.size` is never nil in KOReader's reader. |
| **M11** | Mostly minor | Read | 3 | Worth fixing: the connection left open when `BEGIN` fails, and the file left open in `Segment.read`. The schema cache collision is practically impossible, and the statement reset makes no difference. |
| **M12** | Partly valid | Read | 3 | Wall-clock deadlines are real. The pipe limit is documented and results are tiny. The timeout path does wait for the child; only the unexpected-error path doesn't. |
| **M13** | Partly valid | Read | 3 | The "(nil)" message is worth fixing. The rest has no real effect. |
| **M14** | Valid | Read | 2 | Following links and the unchecked delete come first. |
| **M15** | Valid | Read | 2 | The missing busy guard makes H7 easier to hit from one device. |
| **M16** | Valid | Read | 3 | Both parts. |
| **M17** | Valid | Read | 3 | Both parts. |

### Low

| # | Verdict | Notes |
| --- | --- | --- |
| **1** | Valid | Reproduced: a header that isn't UTF-8 gives a 500. **Also**, `compare_digest` refuses text outside ASCII, so a `WEB_PASSWORD` such as `pässword` can never log in (a 500 each time). The app doesn't use the client's address or scheme, so `--forwarded-allow-ips *` only affects logs. |
| **2** | Valid | All minor. Not killing the importer on shutdown matters little in a container. |
| **3** | Mostly valid | The three `identity.lua` points hold. The `ATTACH` path is quoted correctly: nothing to fix. Collection values on a book only come from the plugin's own code: nothing to fix. |
| **4** | Valid | All three. |
| **5** | Valid | All minor. |
| **6** | Valid | An unreadable source silently emptying the embedded codec is the part worth fixing. |
| **7** | Valid | Hardening. |

---

## Plan

Each phase can be released on its own. In every phase, write the failing test first (the reproductions above are the starting point), then the fix. Run `scripts/test.sh` and `scripts/test-concordance.sh` before each merge. Sizes: S is a few lines, M is one module, L touches the data rules or several modules.

### Phase 1: web security and errors

**Status:** done, with part 2 of H16 from phase 5.

Small, separate from the plugin, and the only findings someone else could use.

| Fix | Size | What to do | Test |
| --- | --- | --- | --- |
| H1 | M | Drop the saved password when the scheme, host or port changes, unless a new one is given. Test the new settings before saving them. Embed a signed/cookie-bound form token on GET forms and require it on POST (either unconditionally, or whenever `Sec-Fetch-Site` is absent and `Origin` is missing or differs from `Host`—prefer unconditional verification to avoid reverse-proxy `Host` edge cases). | A changed address sends no old password. Cross-site posts are refused, with and without `Sec-Fetch-Site`. |
| H2, M4 | M | Use an opener with only HTTP and HTTPS. Send the login only to the same scheme, host and port, and drop it on redirects elsewhere. Keep feed and cover links on the configured server. Turn `ValueError`, `HTTPException` and `UnicodeError` into `CWAError`. | Extend `fake_cwa.py`: a redirect to a second server, a `file://` link, an `http://` link from HTTPS. |
| M1, M2 | S | An ASCII `filename=` plus `filename*=UTF-8''…`. Give a 404 for dates out of range, and limit years to those with data, up to this one. | The titles and dates in the table above. |
| Low 1 | S | Compare credentials as bytes, and treat an unreadable header as a wrong login. Warn at start when only one of the two variables is set. Add the two headers. Use `fchmod`. | A password outside ASCII logs in. |

The web app has no request tests yet. Add `tests/test_app.py` with Starlette's test client, and run it in CI.

### Phase 2: plugin data loss and runaway growth

**Status:** done. Three choices made on the way:

- **C3:** the highlight's style (`drawer`) must be the same too for a copy to be removed, as it can be seen.
- **C1 repair:** this device's own packs aren't fetched again, as it made them from what it has. A device restored from a backup, whose first sync was cut short by the old version, needs **Rebuild from server**.
- **H13:** nothing tells a device that its record is behind, so `meta.json` is read before every upload in an ordinary sync: one more small request.

| Fix | Size | What to do | Test |
| --- | --- | --- | --- |
| C3 | L | Keep the key format, as other versions read it. When comparing a list with the records, match an item to an existing plain-time key by its position before giving it a time-and-position key. If both keys are live for one position, treat them as one item. Remove exact copies (same time, position and content) already made. | Both triggers in the finding. Let `test_concordance_converge.lua` make items with the same time, which it avoids today. |
| C4 | M | After applying, record the names now shown as this device's copy, instead of observing them as changes. Do renames in two steps, through temporary names. | Collision, chain and swap, in random sync order, on two to four devices: names agree and stop changing. |
| H12, M8 | M | Check for the open book again just before each sidecar is read or written, in both annotation and book sync, for writes and scans. Clear the busy flags when setup fails. | Open a book between two steps: nothing is recorded as deleted. |
| C1 | L | Writer: never end a tier pack where a later pack's range starts at or before that point. Reader: don't count a segment as held by a pack when another pack, outside that range, also claims it. The reader part also protects against packs already on servers while the split tier-1 packs and their markers are still present (once a later tier-2 pack deletes them after 7 days, the remaining tier-2 ranges no longer overlap). | The reproduction, with the first sync cut short after each download. |
| H13 | S | Read `meta.json` before an upload whenever the device's own folder wasn't fully listed and its record may be behind. Distinguish HTTP 404 (brand-new device with no `meta.json` yet—safe to upload) from transport/5xx errors (don't upload in that sync). Keep the check on conflict too. | An ordinary sync (with 404 vs. transport error) and a failed listing, with 7–20 deleted. |
| H9 | S | Recompute the totals of the books changed so far before each partial commit. Once, on upgrade, recompute the totals of every book, to repair those already at 0. | Stop part way, restart, import again. |
| H11 (1) | S | Use the effective records, and date the deletion after the record it removes. Mark the other files of the same text as pending. | The fast-clock reproduction. |

**Repair for C1:** a device that already skipped a pack won't fetch it again by itself, and `seen_segments` stores neither pack ranges nor whether a pack was skipped vs. imported. Because overlapping markers disappear after grace deletion (and a skipped tier-2 pack like `62..63` never overlapped `1..61`), forgetting only overlapping ranges would miss affected packs. Once, on upgrade, forget `seen_segments` for all currently listed packs (or segments of devices that have tier-2+ packs or gaps below them) on the next full listing so skipped tier-1 and tier-2 packs are imported again. Importing twice changes nothing.

### Phase 3: settings sync

**Status:** done. Choices made on the way:

- **H7 (1):** a file about to be replaced is downloaded first and compared with the file list, rather than relying on versions from a listing: a listing can't tell a version another device has just put there from the one in the file list. New files skip this where the server only makes them if they aren't there.
- **H7 (1), servers without conditional writes:** a lock file. rclone ignores `If-Match` and `If-None-Match`, and its `MKCOL` succeeds for a folder that exists, so the lock is made with `MOVE` and `Overwrite: F`. A small `PUT` that must fail shows whether a server needs it.
- **H6:** redirects are followed for downloads, without the login on another server. The total timeout only stops downloads slower than 8 KB/s, as a plain 60 seconds would stop big dictionaries that work now.
- **M14:** files behind a link are left alone on both sides. Just not scanning them would have made synced ones look deleted, on every device.
- **From phase 4:** `Remote.copyFile` checks its writes, a losing version that can't be saved isn't overwritten, and `pending.tsv` is saved before `state.tsv`.
- **Left from M15:** `canRun` and `plugins_disabled.statistics`, and `Concordance.trigger`'s scan and toast. They're about reading sync, and in none of the phases yet.

| Fix | Size | What to do | Test |
| --- | --- | --- | --- |
| H7 (1) | L | Fetch the manifest's version just before sending files, and stop if it moved. Capture per-file ETags/revs in `settings/remote.lua`'s `list()` so updates use `If-Match` / Dropbox `update` and new files use `If-None-Match: *` / Dropbox `add` (`strict_conflict = true`), and delete remote files only after the manifest is saved. A folder on a server without conditional writes needs a lock file or a copy of the replaced file—test the fallback explicitly against `rclone`. | Another device syncs in between: its edit is still there or held as a conflict (both conditional and fallback paths). |
| H7 (2) | M | On discard, restore the state from before the pull for each waiting file, clear `staging/`, and update the menu text so it matches (next sync checks the server again). | New, changed and deleted files. |
| M15, M14 | M | One settings sync at a time. Always offer the restart when files are waiting. Don't follow links in `scan()`. Check the delete. Fix `xmlText` and the `MKCOL` path. | A linked folder, a failed delete, a second sync while one runs. |
| H6 | S | `redirect = false`, or follow by hand without the login on another host. Add the total timeout. | A redirect to another host. |

### Phase 4: full disks and bad files

**Status:** done. Choices made on the way:

- **C2, packs:** a segment there was no room to unpack was left out of its pack as bad, and the original deleted a week later. Packing now stops before it.
- **C2, repair:** what's recorded as bad doesn't say reliably whether a full disk caused it, so all of it is tried again, once, on each device and in the web app. Really bad ones are just recorded again.
- **C2, web app:** a full disk stops the import. A segment that can't be read (permissions, a bad disk) is shown as an error and the others are imported. One recorded as bad is tried again when its date changes, not only its size.
- **H4:** a check that raises on a strange record now makes the segment bad too, for the same reason as the numbers.
- **M7:** negative times older versions already recorded are sent as 0, which readers accept.

C2 and H4, with the H15 parsing parts, as they share the same error handling.

1. Add one helper to `Util` that writes a file, checks `write` and `close`, and removes a partial file. Use it in `Pack`, the four exports, the download sinks (settings sync's are done), `writeOwnMeta` (M). `copyFile` was done in phase 3.
2. (Done in phase 3.) Save `pending.tsv` before `state.tsv`, and don't overwrite the losing version when its copy failed (S).
3. Have `Zstd.decompressFile` say whether the file or the disk was at fault. Only a bad file goes in `bad_segments`. Do the same in `ingest.lua` (M).
4. In `Codec.decodeNumber`, refuse malformed and infinite numbers, so a bad segment counts as bad instead of stopping every sync (S). Run `scripts/sync-dump-codec.sh` after.
5. Refuse negative times in `parseTime` (M7) (S).

Test with a file object that fails on `write` or `close`; `/dev/full` does for a quick check.

### Phase 5: web app matches the plugin

**Status:** done. Choices made on the way:

- **H16 (1):** `library.py` also joins one highlight's records under both forms of key, and exact copies, as the plugin has since phase 2 (`ann/keys.lua`). Highlights of files sharing positions are one list, under the most-read file that isn't replaced. A replaced file's highlights are now shown when another file of the book has the same text.
- **M6:** a run that only changes the groups counts as a change, so the web app loads them.
- **M3:** when the server is changed during a crawl, the new one is read right after. Covers have the same guard, and one deleted meanwhile no longer gives an error. `snapshot()` still attaches the catalog's details to the shared books on each request: it replaces them whole, so nothing is read half-changed.

- **H16 (2)** (S): only skip a title-joined file's book data when the group has a recorded file. This one is small and hides books, so it can go out with phase 1.
- **H16 (1)** (M): merge annotations across `id_pos`, deletions included, the way `loadEffective` does.
- **M6** (S): refresh the groups right after the identity segments, and on every run, not only when new ones came.
- **M3** (M): number each crawl and drop the result of an old one; write the catalog file atomically.

Test by comparing `library.py` with the Lua stores on the same database, as `test_library.py` does for the property list.

### Phase 6: the rest

**Status:** done. Choices made on the way:

- **H3:** settings sync's own WebDAV server gets the same treatment. A saved server choice that held a login is rewritten without it, since that file can be synced. A password with a plain `@` in it used to leave a part of itself in the address: that address changes once, so such a server is seen as new and everything is sent again.
- **H15, M12:** segment numbers of more than 15 digits aren't segments, and nothing counts up to the highest number any more. Time limits use a clock that isn't set. After an unexpected error, the next sync waits for the stopped subprocess to end.
- **H5, M17:** `manifest.url` must be in `https://github.com/<repo>/releases/download/`, so renaming the repository needs care (see `RELEASING.md`). An update unpacks to 32 MB at most. Each request gets 60 s, and the whole job 300 s.
- **M9, M10, Low 3:** `Store.JOIN_RULES` is 3, so every device joins its statistics once more. A book whose file was misread keeps its old record until the file is read again.
- **Low 7:** the release workflow's jobs have only the permissions they need. Its actions aren't pinned to commits.
- **M15:** two valid points were in no phase and are still open: `canRun` ignores `plugins_disabled.statistics`, and `Concordance.trigger` scans highlights and books even when only one is on, and its "Syncing…" message can stay if Wi-Fi drops meanwhile.

- **Logins in addresses and transport:** H3 (in `WebDav.new`, extract any `user:pass@` from `opts.address` into `self.auth` when `opts.username` is empty before stripping it from `self.address`, so stripping `userinfo` in `KeepAlive`, `Destination`, and `normalAddress` keeps embedded logins working), and the remaining H15 parts (`1xx`, uppercase Dropbox names, self-closing tags, bounded loops).
- **Updater:** H5's symlink fix (S; do this one early if the plugin is ever run from a linked checkout), the URL pin, the size cap, and M17's timeouts.
- **Robustness:** H8's guard, H10, H14, M5, M7 (1) (1-line contiguous `1..n` check in `AnnFormat.toJson`, since pure 1-indexed sparse tables like `{ [1]="a", [2]="b", [4]="c", [100]="d" }` do raise `can't sync a nil` in LuaJIT), M9, M10, M11 and M12, valid parts only.
- **Small things:** M13's message, M16, and Low 2 to 7.

### Not planned

- H5: running `_meta.lua` in a sandbox. It protects nothing the SHA-256 check doesn't.
- H11 (2): random collection IDs. An offline device with a book in a collection deleted and recreated before it syncs can still resurrect that membership, but random IDs would split collections that share a name—keep deterministic IDs.
- M9's `usedFacts` point, M10's `href` and `entry.size` points, M11's schema cache and statement reset, M12's pipe limit, and Low 3's `ATTACH` and collection value points.

### Decisions needed

1. **H7 (2):** after discarding pulled settings, should this device's older versions still be sent to the server, as the menu says now? The plan assumes not: it treats them as not yet pulled, so the next sync offers them again. *(Recommended: adopt the plan and update the menu text so discarding never silently deletes or overwrites server files.)*
2. **H5:** should releases be signed? It protects against a taken-over GitHub release, at the cost of keeping a key. The plan leaves it out. *(Recommended: leave signing out for now and rely on pinning `manifest.url` to `https://github.com/<repo>/releases/download/`.)*
3. **C3:** should copies already made be removed automatically? The plan assumes yes, for exact copies only. *(Recommended: yes—silently deduplicate exact copies with identical `datetime`, position, `text`, `note`, `color`, and `chapter`, preserving any copy whose note/color/text differs.)*

---

## Verification of Fixes

Audited commits `df20b4f` through `7f6013c` at `f4c349f` (`v0.92.2`).

- **`scripts/test.sh`:** 1,462 checks, 0 failures.
- **`scripts/test-concordance.sh`:** 3,976 checks across all 15 suites, 0 failures.
- **`concordance-web/tests/test_app.py`:** audited statically (`starlette` not installed on host).

**Result:** **C1, C2, C4, H1–H6, H7 (2), H8–H10, H11 (1), H12–H16, M1, M4–M7, M9–M10, M12, M14, M16–M17, and Low 1–7** are verified fixed. The audit found **5 newly introduced bugs/regressions** and **2 remaining open items** below.

### Newly introduced bugs / regressions

1. **Web `/day/{day}` HTTP 500 when `daily` is empty (M2 regression)** — [main.py](../concordance-web/app/main.py#L428)
   - `last = max(date.today(), *daily)` unpacks 0 arguments when `daily` is empty (fresh install or library with no `page_stat_data`), calling 1-arg `max(date.today())` → `TypeError: 'datetime.date' object is not iterable`.
   - **Fix:** `last = max((date.today(), *daily))`, and guard `d < date.max` before `d + timedelta(days=1)` on line 431 in case a mis-set clock records `9999-12-31`.
2. **`ann/keys.lua` tombstone reuse bypasses `taken(name)` (C3 edge-case bug)** — [keys.lua](../concordance.koplugin/concordance/ann/keys.lua#L254-L275)
   - Line 256 (`if view[name] and view[name].deleted and not snap[name] then return name end`) skips `taken(name)` (lines 265–268), which checks whether `snap[e.time]` already holds an item at `e.pos`.
   - After editing a joined `"T"`/`"T|P"` item (leaving `"T"` live and `"T|P"` tombstoned), a second non-identical highlight at `(T, P)` gets assigned `"T|P"`, causing it to either be silently deleted (when `upd <= tombstone.updated`) or merged into `"T"` while stranding the original unsynced.
   - **Fix:** Define `first` and `taken` above line 256 and check `not taken(name)`.
3. **Settings-sync WebDAV lock stolen when `Date` or `Last-Modified` is missing (H7 (1) bug)** — [remote.lua](../concordance.koplugin/concordance/settings/remote.lua#L453-L454), [remote.lua](../concordance.koplugin/concordance/settings/remote.lua#L495-L499)
   - `if lock.token ~= opts.mine and lock.age and lock.age <= Remote.LOCK_STALE` falls through to `self:delete(LOCK)` whenever `lock.age` is `nil` (a server omitting `Date`/`Last-Modified` or using a non-RFC-1123 date), deleting another device's active lock.
   - **Fix:** Treat missing `lock.age` as active (`not lock.age or lock.age <= Remote.LOCK_STALE`).
4. **15-minute self-lockout if `stopSending()` fails over the network (H7 (1) bug)** — [engine.lua](../concordance.koplugin/concordance/settings/engine.lua#L1218-L1221), [remote.lua](../concordance.koplugin/concordance/settings/remote.lua#L525-L528)
   - `engine.lua:1220` unconditionally runs `os.remove(lock_path)` even when `remote:stopSending()` fails to delete `sending.lock`, erasing `mine` so the same device locks itself out for `LOCK_STALE` (15 min) on retry.
   - **Fix:** Have `stopSending()` return `true` only when no lock was held or deletion succeeded (or `404`), and remove `lock_path` only then.
5. **Lost `result.restart` (and counts/conflicts) across retries for direct local files (H7 (1) bug)** — [engine.lua](../concordance.koplugin/concordance/settings/engine.lua#L1227), [engine.lua](../concordance.koplugin/concordance/settings/engine.lua#L1284)
   - Direct files (`plugins/`, `patches/`, `fonts/`, `data/dict/`) installed or deleted in try 1 are recorded in `ctx.placed` and merged into `ctx.state` on try 2, so try 2 skips them—while line 1227 creates a fresh `result = newResult()`, silently losing `result.restart`, download/delete counts, and conflict entries from try 1.
   - **Fix:** Preserve `result.restart`, counts, and conflicts for `ctx.placed` across retries.

### Remaining open items & minor hardening nits

- **M15 reading-sync parts (still open, as noted above):** `canRun` in [plugin.lua](../concordance.koplugin/concordance/plugin.lua#L998-L1002) still ignores `plugins_disabled.statistics`, and `Concordance.trigger` in [main.lua](../concordance.koplugin/main.lua#L188-L234) still runs both `annSync:scan` and `book/coll/hist:refresh` when only one is enabled and can strand `"Syncing…"` if Wi-Fi drops mid-refresh.
- **M8 leftover:** `Identity.setBookState(uuid, { status = false })` still removes `summary.status` without deleting `percent_finished` in [book/sync.lua](../concordance.koplugin/concordance/book/sync.lua#L556-L567).
- **H13 hardening:** [netjob.lua](../concordance.koplugin/concordance/sync/netjob.lua#L491-L508) (`readOwnMeta`) treats a `200 OK` corrupt/unparseable `meta.json` as `own_meta_known = true`, and [netjob.lua](../concordance.koplugin/concordance/sync/netjob.lua#L615) does not include `highest(def, names)` in the floor if `meta.json` lagged behind a pack.
- **Web minor nits:** [cwa.py](../concordance-web/app/cwa.py#L105) (`parts.port or ...` treats `:0` as `80`/`443`); [settings.py](../concordance-web/app/settings.py#L37-L44) (`form_key()` check-then-update outside `self.lock`); [main.py](../concordance-web/app/main.py#L103) (`FORM_COOKIE not in request.cookies` misses an empty cookie value); [library.py](../concordance-web/app/library.py#L737) (`recorded` for `superseded` still includes withdrawn-only links).
- **Intentionally kept as-is per Plan:** `snapshot()` in-place `Book.catalog` update (M3), `json.lua` nesting depth / array-`null` handling (M11), and the non-auth parts of M13.

### Assessment of this section

Checked against `f4c349f`. **All five bugs are valid**; the suggested fix for 3 needs changing, and those for 4 and 5 need widening. All five are in 0.92.2. "Reproduced" and "Read" are as in the first assessment. **Bugs 1 to 5 and M8 are now fixed**, each with a test that fails on `f4c349f`; see the end of this section.

| # | Verdict | Checked | Priority | Notes |
| --- | --- | --- | --- | --- |
| **1** | Valid | Reproduced | 1 | Every `/day/…` page gives a 500 until there's a reading. With a reading dated 9999-12-31, that day's page does too. The suggested fix is right. |
| **2** | Valid, rare | Reproduced | 2 | Both outcomes: the second highlight was removed on the device that made it; and with a later edit time, the first one's note was lost on the other device, leaving the two different. It needs two highlights made in the same second at the same place with different contents: in practice, a copy left by the old C3 bug and edited since. The suggested fix works: with it, both highlights survive on both devices and the annotation tests pass. |
| **3** | Valid; change the fix | Reproduced | 2 | A second device took a lock in use. It needs a server that ignores `If-Match` and also leaves out a date; rclone sends both. **Treating a lock without an age as active would lock the folder for ever** once a device stops part way there, as nothing could tell that its lock is old. Instead, compare the lock's `Last-Modified` with that of the file just sent, when only `Date` is missing. With no usable dates at all, stay locked out but say so, naming `sending.lock` as the file to delete. |
| **4** | Valid, wider | Reproduced | 1 | The next sync was refused by this device's own lock, "Another device (K4) is sending", for up to 15 minutes. **There's a second way in:** when the `MOVE` that takes the lock succeeds but reading it back fails, `send()` also forgets the token. The fix has to cover both: forget it only when the lock is known to be gone, or another device's. |
| **5** | Valid | Reproduced | 1 | A plugin was installed on the first try, another device synced meanwhile, and the result had no restart and one download too few. The same happens when all five tries are used up, as that makes a new result too. So keep `restart`, the counts and the settled conflicts in `ctx`, outside the tries, and add them at the end in both cases. |

The open items and nits:

| Item | Verdict | Priority | Notes |
| --- | --- | --- | --- |
| M15 | Valid | 3 | As already noted under phase 6. `Plugin.statsPluginOff` does the right check already: `canRun` can use it. |
| M8, `percent_finished` | Valid | 2 | Read. Missed in phase 2. ZenOS takes a book with a percentage but no status for one being read, so a book marked unread isn't shown as unread. The caller can't clear it: `setBook` skips `progress`. Remove it wherever a closed book's status is cleared. |
| H13, corrupt `meta.json` | Valid; add a fallback | 3 | Read. Only treating it as unknown would stop this device's uploads for good, as the file is then never written again. Number from a listing of the device's folder instead, and write the file again. |
| H13, listing in the floor | Valid | 3 | Read. The newest pack is never deleted and has a higher number than everything in it, so the highest number listed is a safe floor. It also answers the point above. It takes a device restored from a backup to matter. |
| `cwa.py`, port 0 | No effect | – | Nothing can be reached on port 0. |
| `settings.py`, `form_key()` | Not a bug today | – | Every page is an `async` function and calls it without waiting in between, so two can't run at once. |
| `main.py`, empty cookie | Valid | 3 | Reproduced: no new cookie is sent, so forms are refused until it's cleared. Nothing in the app sets an empty one. |
| `library.py`, `recorded` | Valid, rare | 3 | Read. A file whose only links were withdrawn can still count as replaced, hiding its highlights. Use the same set as `by_title` does. |
| Kept as planned | Agreed | – | M3, M11 and M13. |

**Fixed: 1 to 5 and M8.** Choices made on the way:

- **3:** as in the table. On a server that gives no dates at all, a lock left by a stopped sync stays until this device syncs again or `sending.lock` is deleted by hand, and the message says so.
- **4:** the tokens of all the locks that may still be on the server are kept, not only the last. That also covers a `MOVE` whose answer is lost.
- **5:** the log keeps what earlier tries did, too. A sync that ends with an error now also asks for the restart, when it had put a plugin, patch, font or dictionary in place.
- **M8:** only on devices where the book is closed, and the place in the book is kept.

The other valid items (M15, H13, the empty cookie and `recorded`) are still open.

---

## Follow-up Review (`v0.92.3` / `08b195c`)

Full-repository review at `08b195c` covering `concordance.koplugin`, `concordance-web`, `tools/`, `scripts/`, `.github/workflows/`, and the test suites.

- **`scripts/test.sh`:** 1,472 checks, 0 failures.
- **`scripts/test-concordance.sh`:** 3,942 checks across 14 executed suites, 0 failures (`test_concordance_keepalive.lua` skipped).
- **`concordance-web/tests/test_app.py`:** audited statically (`starlette` not installed on host).

**Result:** No Critical defects remain; all previous Criticals (`C1`–`C4`) and `v0.92.2` regressions (`1`–`5`) remain verified fixed. The 4 remaining open items above (`M15`, `H13`, empty `FORM_COOKIE`, and `recorded` for `superseded`) are still open. Below are **newly identified findings** (`6 High`, `21 Medium`, `14 Low / Hardening`).

### High

#### R2-H1. Settings sync retry deletes a concurrently restored direct file from the server
- **Location:** [settings/engine.lua](../concordance.koplugin/concordance/settings/engine.lua#L738-L757), [settings/engine.lua](../concordance.koplugin/concordance/settings/engine.lua#L1305)
- **Problem:** When `fetch()` downloads a direct file (`plugins/`, `patches/`, `fonts/`, `data/dict/`, `styletweaks/`, `sync.txt`), line 644 records `ctx.placed[path] = { kind = kind, h = hash }` so `runOnce()` (line 1305) updates `ctx.state` on retries. When `syncTwoWay` deletes a direct file locally (lines 744–756), it calls `os.remove(full)` and `doneHere(...)` without recording the deletion in `ctx.placed`.
  - If Device A deletes `P` (`H1`) locally on Try 1, Device B concurrently restores `P` (`H1`) and updates `manifest.tsv`, and Device A retries on Try 2, `runOnce()` reloads `state.tsv` (`sync[P] = H1`), scans disk (`L[P] = nil`), sees `R[P].h = H1`, and queues a remote delete—permanently deleting B's restored file from the server.
- **Fix:** After `os.remove(full)` succeeds on a direct file (line 752), record `ctx.placed[path] = { kind = "sync", deleted = true }`, and in `runOnce()` (line 1305) apply `ctx.state[p.kind][path] = p.deleted and nil or p.h`.

#### R2-H2. False-pass unit test leaves `Segment.read`'s raising-checker guard (`checked()`) untested
- **Location:** [test_concordance.lua](../tests/test_concordance.lua#L2777-L2779)
- **Problem:** The test passes `{ major = 1, book = function() error("boom") end, ... }` without `format` or `versions`. `Segment.read` ([segment.lua](../concordance.koplugin/concordance/core/segment.lua#L145-L146)) immediately fails on line 1 with `"line 1: missing header"`, so `spec.book` is never called, while the assertion checks only that `err` is truthy.
- **Fix:** Pass `format = Codec.FORMAT, versions = { [Codec.VERSION] = true }` and assert `err:find("boom", 1, true)`.

#### R2-H3. False-pass HTTP assertions in Docker smoke test
- **Location:** [smoke.sh](../concordance-web/tests/smoke.sh#L44), [smoke.sh](../concordance-web/tests/smoke.sh#L60-L66), [smoke.sh](../concordance-web/tests/smoke.sh#L132-L154)
- **Problem:**
  1. `lacks()` (lines 140–142) runs `if curl -sf "$base$1" | grep -qF -- "$2"; then ... else echo "200 $3"; fi` under POSIX `sh` without `pipefail`. If `curl -sf` fails (HTTP 500/404 or connection error), stdout is empty, `grep` exits 1, and `lacks()` prints `"200 $3"` as a pass. Lines 61–66 (`curl -sf "$base$path" | grep -q 'uuid:'`) have the same bug.
  2. Lines 44, 60, 132, 154 capture `book`, `moby`, and `cover` from `grep -o ... | head -1` without verifying non-empty output; if `grep` matches nothing, subsequent requests hit `/` (HTTP 200) instead of failing.
- **Fix:** Fetch `body=$(curl -sf "$base$1") || { ...; fail=1; return; }` before `grep`, and assert `[ -n "$book" ]`, `[ -n "$moby" ]`, `[ -n "$cover" ]`.

#### R2-H4. CI/Release workflow hazards: unpinned KOReader HEAD, tag-downgrade of `:latest`/`plugin.json`, and publish ordering
- **Locations:** [ci.yml](../.github/workflows/ci.yml#L18-L25), [release.yml](../.github/workflows/release.yml#L62-L77), [release.yml](../.github/workflows/release.yml#L86-L170), [test-concordance.sh](../scripts/test-concordance.sh#L22-L30)
- **Problem:**
  1. `scripts/test-concordance.sh:22-30` clones `koreader/koreader` and `koreader/koreader-base` at unpinned `--depth 1` HEAD and executes their Lua code during both `ci.yml` and `release.yml`, unlike [Dockerfile](../concordance-web/Dockerfile#L15-L16) which pins `KOREADER_BASE_REV` and `KOREADER_REV`.
  2. In `release.yml:62-68`, the `refs/tags/*` path has no check that `v$version` isn't already released or older than the current release; pushing an older `vX.Y.Z` tag unconditionally overwrites `ghcr.io/...:latest` (line 108) and `plugin.json` on the rolling `concordance` release (line 170).
  3. The `image` job pushes `:X.Y.Z` and `:latest` to GHCR *before* `release` creates the GitHub release/tag; if `gh release create` fails, `:latest` is already live with no matching plugin release.
- **Fix:** Share pinned `KOREADER_REV` / `KOREADER_BASE_REV` between `Dockerfile` and `scripts/test-concordance.sh`; guard `refs/tags/*` against already-released or older versions; only push `:latest` and update rolling `plugin.json` after both the versioned image and `vX.Y.Z` release succeed.

#### R2-H5. `test_concordance_keepalive.lua` silently skipped on every CI run (0% CI coverage)
- **Locations:** [test_concordance_keepalive.lua](../tests/test_concordance_keepalive.lua#L18-L35), [ci.yml](../.github/workflows/ci.yml#L22)
- **Problem:** `test_concordance_keepalive.lua` requires `socket.http` from a KOReader emulator build (`KOREADER_EMULATOR`) and exits `0` when absent. `ci.yml` doesn't install `lua-socket` or an emulator, leaving [keepalive.lua](../concordance.koplugin/concordance/sync/keepalive.lua) and real-LuaSocket `settings/remote.lua` tests with 0% CI coverage.
- **Fix:** Install `lua-socket` in `ci.yml`, let `test_concordance_keepalive.lua` fall back to system `socket.http`/`mime`, and fail CI when any test skips (`CONCORDANCE_NO_SKIP=1`).

#### R2-H6. `tools/concordance-dump.lua` zstd decompression error-handling bugs
- **Location:** [concordance-dump.lua](../tools/concordance-dump.lua#L515-L538)
- **Problem:**
  1. On upstream LuaJIT builds without `LUAJIT_ENABLE_LUA52COMPAT`, `io.popen(...):close()` returns `true` even on non-zero exit; if `zstd -dcq` outputs partial bytes before failing on a corrupt/truncated frame, `concordance-dump.lua` silently accepts truncated output.
  2. Line 520 (`size < 0xFFFFFFFFFFFFFFFEULL`) conflates `ZSTD_CONTENTSIZE_ERROR` (`-2ULL`) with `ZSTD_CONTENTSIZE_UNKNOWN` (`-1ULL`), falling through to the `zstd` CLI on corrupt frames and reporting a misleading `"no libzstd or zstd command?"`.
  3. Line 528 omits the `tonumber(got) ~= n` check (`core/zstd.lua:43`), and a valid 0-byte zstd frame under the CLI fallback triggers `out == ""` and reports `"can't decompress"` instead of `"empty file"`.
- **Fix:** Distinguish `0xFFFFFFFFFFFFFFFEULL` from `0xFFFFFFFFFFFFFFFFULL`, check `tonumber(got) == n`, and capture CLI exit status portably instead of relying on `p:close()`.

### Medium

#### Core, Sync Engine & Domain Stores

- **R2-M1. Tier packing downloads and re-uploads big non-pack segments (and 1-pack runs) as tier-2 packs** — [netjob.lua](../concordance.koplugin/concordance/sync/netjob.lua#L1185-L1201), [netjob.lua](../concordance.koplugin/concordance/sync/netjob.lua#L1273-L1285)
  - Non-pack segments with `size > Pack.SMALL` (e.g., 20,000-event first-sync segments) start with `takes = true` and get `unit.n = cap` while remaining `takes = true`; because `#g == 1`, lines 1221 and 1268 never mark them `too_big`, so tier-2 downloads and re-uploads them as tier-2 packs (forcing every other device to re-download and re-import them). Similarly, a single tier-1 pack sitting before a `takes = false` boundary flushes as a 1-pack tier-2 pack (zero reduction).
  - **Fix:** Set `unit.takes = false` for non-pack segments with `(segs[n].size or 0) > Pack.SMALL`, and don't emit a tier pack in `flush()` when the accumulated batch covers fewer than 2 files.
- **R2-M2. `Store:export()` WAL read race can crash if KOReader resets a book mid-export** — [stats/store.lua](../concordance.koplugin/concordance/stats/store.lua#L215-L256)
  - `Store:export()` runs in the subprocess concurrently with KOReader's main process and executes `fingerprint(conn)`, `page_stat_data JOIN book`, and `SELECT ... FROM book WHERE md5 = ?` as separate auto-commit read transactions. If a book is deleted between lines 238 and 248, `b` is `nil` and line 249 (`b[1]`) throws.
  - **Fix:** Wrap the export reads in a single `BEGIN DEFERRED;` ... `COMMIT;` snapshot (and guard `if b then`).
- **R2-M3. Same-device sibling versions of a book are not marked pending/write after local edits** — [ann/store.lua](../concordance.koplugin/concordance/ann/store.lua#L264-L358), [book/store.lua](../concordance.koplugin/concordance/book/store.lua#L301-L368)
  - Unlike `importSegment`, `resolveHeld`, and `setBook`, `AnnStore:observe` and `BookStore:_observeIn` don't mark `peersOf`/`groupOf` siblings on the same device as `pending = 1` / `write = 1`, leaving closed sibling sidecars (and file-browser badges) stale until reopened or touched remotely.
  - **Fix:** Propagate `pending = 1` to `peersOf(conn, md5)` (`WHERE observed = 1`) in `AnnStore:observe` when `recorded`, and call `updateWriteGroups(conn, { [md5] = true })` in `BookStore:_observeIn` when `res.changed > 0`.
- **R2-M4. `Zstd.decompressFile()` does not catch LuaJIT `ffi.new` OOM** — [zstd.lua](../concordance.koplugin/concordance/core/zstd.lua#L39-L44), [zstd.lua](../concordance.koplugin/concordance/core/zstd.lua#L74-L83)
  - `ffi.new("uint8_t[?]", n)` raises `"not enough memory"` instead of returning `nil, err`, escaping `Zstd.decompressFile` (which doesn't wrap `Zstd.decompress` in `pcall`) and crashing `NetJob.pack` instead of returning `nil, err, "memory"`.
  - **Fix:** Wrap `ffi.new` / `Zstd.decompress` in `pcall` and classify OOM as `"memory"`.

#### Settings Sync, Plugin Wiring & UI

- **R2-M5. `settings/remote.lua` `Dropbox:list()` still uses ASCII-only `:lower()` prefix matching** — [settings/remote.lua](../concordance.koplugin/concordance/settings/remote.lua#L306-L310)
  - Missed H15 parity fix (`sync/dropbox.lua:121-125`). Non-ASCII uppercase/mixed-case folder names under Dropbox (e.g., `/Édition` vs `/édition`) fail `:lower()` comparison, returning `{}` and dropping pull-only entries from `manifest.tsv`.
  - **Fix:** Strip leading path segments by slash depth matching `sync/dropbox.lua:124-125`.
- **R2-M6. `settings/remote.lua` `WebDav:keepSending()` ignores renewal `PUT` failures and uses wall-clock `os.time()`** — [settings/remote.lua](../concordance.koplugin/concordance/settings/remote.lua#L114-L118), [settings/remote.lua](../concordance.koplugin/concordance/settings/remote.lua#L505-L537)
  - Line 533 ignores the renewal `PUT` status code and unconditionally advances `lock.renewed`, letting a failed renewal go stale while uploads continue. Using `os.time()` instead of monotonic uptime also lets backward NTP steps skip renewals past `LOCK_STALE` and forward NTP steps abort downloads in `Remote.request` (lines 114–118) as `"too slow"`.
  - **Fix:** Use a monotonic `uptime()` helper (as in `updatecore.lua:69-73`) and check for `2xx` on the renewal `PUT`.
- **R2-M7. `settings/engine.lua` `applyPending()` skips symlink checks, ignores `saveTsv()`/`os.remove()` failures, and leaks `.concordance-tmp`** — [settings/engine.lua](../concordance.koplugin/concordance/settings/engine.lua#L1473-L1512)
  - Omits `linkedCheck(paths.kodir)` and uses `lfs().attributes` (follows symlinks) on delete; leaks `dest .. TEMP_SUFFIX` if `os.rename` fails; ignores `saveTsv`/`os.remove(paths.pending)` return values after already deleting `src` of earlier entries, which on `ENOSPC` causes permanent startup errors on every subsequent boot.
  - **Fix:** Check `linkedCheck(paths.kodir)`, use `symlinkattributes`, remove `dest .. TEMP_SUFFIX` on rename failure, check `saveTsv`/`os.remove(paths.pending)`, and defer removing `src` until `pending.tsv` is updated.
- **R2-M8. `settings/remote.lua` `WebDav:listInto()` XML parser does not trim `<href>` whitespace or drop failed `<propstat>` / self-closing tags** — [settings/remote.lua](../concordance.koplugin/concordance/settings/remote.lua#L588-L591), [settings/remote.lua](../concordance.koplugin/concordance/settings/remote.lua#L616-L636)
  - Pretty-printed `<d:href>` values break absolute-URL stripping and `folder .. "/"` prefix matching, silently returning `{}` and purging pull-only entries from `manifest.tsv`.
  - **Fix:** Trim whitespace in `tag()` and strip non-2xx `<propstat>` blocks and self-closing `<get%a+[^>]*/>` tags (matching `sync/webdav.lua:223-242`).
- **R2-M9. `main.lua` reader lifecycle hooks run `annSync`, `bookSync`, and `collSync` even when disabled in "What to sync"** — [main.lua](../concordance.koplugin/main.lua#L298-L361)
  - `onReadSettings`, `onReaderReady`, and `onCloseDocument` invoke `bookSync`, `collSync`, and `annSync` unconditionally without checking `Plugin.syncBooks()` / `Plugin.syncHighlights()`, so disabled streams still observe/apply changes and can pop up `askHeld()`.
  - **Fix:** Guard `bookSync`/`collSync` with `Plugin.syncBooks()` and `annSync` with `Plugin.syncHighlights()`.
- **R2-M10. `quickstart.lua` `"Connect and check"` races with Cancel / Back / double-tap while Wi-Fi connects** — [quickstart.lua](../concordance.koplugin/concordance/quickstart.lua#L136-L154)
  - `"Connect and check"` uses `keep_open = true` and schedules `NetworkMgr:runWhenOnline(...)`; if the user cancels, chooses `"Use it without checking"`, or double-taps while connecting, the callback later closes whatever dialog is active and resurrects or double-advances the wizard.
  - **Fix:** Capture `local dialog` from `W:screen{...}`, guard against double-tap, and check `if W.cancelled or W.dialog ~= dialog then return end` inside `runWhenOnline`.

#### Concordance Web & Ingest

- **R2-M11. Dark-mode CSS specificity bug makes the top-bar "Check for new data" button unreadable** — [style.css](../concordance-web/app/static/style.css#L98-L100), [style.css](../concordance-web/app/static/style.css#L128-L129), [base.html](../concordance-web/app/templates/base.html#L38-L43)
  - `:root[data-theme="dark"] button:not(.theme)` and `:root:not([data-theme="light"]) button:not(.theme)` (specificity `(0,3,1)`) override `.check button` (`(0,1,1)`), painting `#0d1a2b` text on `#1a1a19` background (~1.07:1 contrast).
  - **Fix:** Wrap the theme-root selectors in `:where(...)` or exclude `.check button`.
- **R2-M12. `ingest.lua` truncates `deviceName` mid-UTF-8 codepoint, corrupting `devices.json` and wiping `/status` devices** — [ingest.lua](../concordance-web/ingest/ingest.lua#L135), [main.py](../concordance-web/app/main.py#L520-L525)
  - `m.deviceName:sub(1, 64)` can emit invalid UTF-8 into `devices.json`, causing `main.py:523` (`read_text()`) to raise `UnicodeDecodeError` (caught as `ValueError`) and return `[]`, hiding all devices on `/status` and `/versions`.
  - **Fix:** Use `Util.cutUtf8(m.deviceName, 64)`.
- **R2-M13. Unbounded week iteration in `_book_chart()` can allocate huge SVGs and stall the event loop** — [main.py](../concordance-web/app/main.py#L307-L325), [main.py](../concordance-web/app/main.py#L338-L340)
  - When `span > 90` days, `_book_chart()` emits `(last - start).days // 7 + 1` weekly SVG bars synchronously on the event loop with no cap (a mis-set `1970-01-01` or `9999-12-31` reading generates thousands to ~416,000 bars).
  - **Fix:** Fall back to monthly (e.g. `> 156` weeks) and yearly (`> 120` months) buckets.
- **R2-M14. Out-of-range timestamps break `library.reload()` and return HTTP 500 on pages** — [library.py](../concordance-web/app/library.py#L854-L857), [library.py](../concordance-web/app/library.py#L915-L966), [formatting.py](../concordance-web/app/formatting.py#L40-L73), [main.py](../concordance-web/app/main.py#L495)
  - Timestamps `>= 253402300800` (allowed by segment validators up to `2^53 - 1`) make SQLite's `date()`/`strftime()` return `NULL`, crashing `date.fromisoformat(None)` / `hours[None]` / `(None + 6) % 7` in `library.py`; `formatting.py` and `main.py:495` also call `datetime.fromtimestamp(ts)` without catching `(OSError, OverflowError, ValueError)`.
  - **Fix:** Skip `None` date/hour/weekday rows in `library.py`, and use a safe `_fromtimestamp(ts)` helper in `formatting.py` and `main.py`.
- **R2-M15. Transient `library.reload()` failure leaves newly imported data permanently unloaded and clears the error** — [sync.py](../concordance-web/app/sync.py#L107-L116)
  - If Run 2 imports segments (`changed = True`) and `library.reload()` fails transiently while `library.loaded_at` is already set, Run 3 sees `changed = False`, clears `st.last_error = ""`, and skips `library.reload()`, leaving Run 2's data unloaded with a green status dot.
  - **Fix:** Track `self._needs_reload = True` whenever a reload is needed and clear it only after `reload()` succeeds.
- **R2-M16. Saving updated CWA credentials for the same URL does not refresh or purge cached catalog/covers** — [main.py](../concordance-web/app/main.py#L733-L738)
  - Changing `cwa_username` or `cwa_password` on the same `cwa_url` skips `cwa.forget()` and leaves `cwa.read_at` fresh, so no crawl runs despite the `"Reading the catalog for covers…"` banner and the previous account's catalog/covers stay served.
  - **Fix:** Call `cwa.forget()` when either `url` or `user` changes; clear `cwa.read_at = None` under `cwa.lock` when re-saving or updating only the password.
- **R2-M17. `Settings.update()` mutates in-memory state before disk write succeeds, leaks `.tmp`, and raises HTTP 500 on `OSError`** — [settings.py](../concordance-web/app/settings.py#L46-L55), [main.py](../concordance-web/app/main.py#L708-L736)
  - `self.values.update(...)` runs before writing `settings.tmp` / `os.replace()`. On `ENOSPC`/permission error, memory diverges from disk, `settings.tmp` is leaked, and `settings_save()` returns HTTP 500 before `cwa.forget()` runs.
  - **Fix:** Write `new_values = {**self.values, ...}` to `tmp` inside `try/except OSError` (unlinking `tmp` on error), assign `self.values = new_values` only after `os.replace()` succeeds, and catch `OSError` in `settings_save()`.

#### Tools & Test Infrastructure

- **R2-M18. `support.lua` `startWebDav` port collision, silent readiness timeout, and leaked `rclone` daemons** — [support.lua](../tests/concordance/support.lua#L395), [support.lua](../tests/concordance/support.lua#L431-L451)
  - Picks a port from a transient subshell `$$` without checking availability, continues silently after readiness timeout, crashes if `pidfile` wasn't written, doesn't ensure `server.stop()` on uncaught test errors, and doesn't retry `poll`/`recv`/`send` on `EINTR`.
- **R2-M19. `tools/concordance-dump.lua` filename matching, line-1 heading, `--dates`, and CLI edge cases** — [concordance-dump.lua](../tools/concordance-dump.lua#L546-L549), [concordance-dump.lua](../tools/concordance-dump.lua#L592-L665)
  - `segmentFiles` matches unanchored `%.jsonl` (picking up `.tmp`/`.bak`), a malformed line 1 suppresses `# <path>` headings for later valid lines, `dateOf` encodes out-of-range timestamps as `"null"` instead of falling back to `v`, `--` is rejected as an unknown option, and empty/unreadable directories silently exit `0`.
- **R2-M20. Test runner temp leaks, `$LUA` propagation gaps, and narrow syntax checks** — [test-concordance.sh](../scripts/test-concordance.sh#L32-L56), [test.sh](../scripts/test.sh#L18-L21), [test_library.py](../concordance-web/tests/test_library.py#L66), [test_concordance_dump.lua](../tests/test_concordance_dump.lua#L19-L23)
  - `test-concordance.sh` never removes script-created `CONCORDANCE_TMP` (leaking DBs and a 33 MB zstd bomb per run); `test_library.py` hardcodes `"luajit"` ignoring `$LUA`; `test_concordance_dump.lua` neither receives nor shell-quotes `$LUA`; syntax checks omit `tools/*.lua`, `concordance-web/ingest/*.lua`, and `tests/**/*.lua`.
- **R2-M21. `test_library.py` collection-prop parity blind spot, conditional false-pass, and top-level `sys.exit()` breaking `pytest`** — [test_library.py](../concordance-web/tests/test_library.py#L44-L47), [test_library.py](../concordance-web/tests/test_library.py#L152), [test_library.py](../concordance-web/tests/test_library.py#L225), [library.py](../concordance-web/app/library.py#L118-L119)
  - `library.is_group_prop` checks `prop.startswith("coll.")` instead of `^coll\.[A-Za-z0-9_-]{1,40}$` (diverging from `BookFormat.collId`, and `coll` query params in `book.html:14` / `collections.html:8` aren't `| urlencode`d); line 152 silently passes if `A` is missing from `lib.by_md5`; top-level `sys.exit(...)` breaks `pytest` collection.

### Low / Hardening

1. **R2-L1 (`updatecore.lua`):** `unpack()` ([updatecore.lua](../concordance.koplugin/concordance/updatecore.lua#L210-L239)) caps only header-declared `entry.size`, not actual extracted `#data`; `U.install` ([updatecore.lua](../concordance.koplugin/concordance/updatecore.lua#L473-L480)) runs outside `pcall` before removing `.new.zip` and closing `"Downloading…"`; trailing `/` on `plugin_path` isn't stripped.
2. **R2-L2 (`settings/engine.lua`):** Step 4 manifest conflict ([settings/engine.lua](../concordance.koplugin/concordance/settings/engine.lua#L1069), [settings/engine.lua](../concordance.koplugin/concordance/settings/engine.lua#L1168-L1170)) retries without setting `ctx.look_at_all = true` (or checking `not ctx.sent[path]`), causing Try 2 to re-upload its own new files and immediately hit `412`.
3. **R2-L3 (`settings/remote.lua`):** `WebDav:startSending()` ([settings/remote.lua](../concordance.koplugin/concordance/settings/remote.lua#L510-L515)) returns `not lock.made` instead of `not lock.age` for `undated` and ignores `self:delete(LOCK)` errors; `normalizeRoot("/")` ([settings/remote.lua](../concordance.koplugin/concordance/settings/remote.lua#L174-L178)) returns `""`, producing missing leading `/` if ever called without `/Files`.
4. **R2-L4 (`plugin.lua`):** `Plugin.deviceName()` ([plugin.lua](../concordance.koplugin/concordance/plugin.lua#L189)) uses `host:sub(1, 64)` instead of `Util.cutUtf8`; `useLocation()` + `requeueAll()` ([plugin.lua](../concordance.koplugin/concordance/plugin.lua#L987-L996)) isn't atomic, so a `requeueAll()` failure leaves the new location saved without requeueing `ann`/`book`/`id`.
5. **R2-L5 (`sync/engine.lua`):** If `d.store.forgetSegments` fails transiently in `_collect` ([sync/engine.lua](../concordance.koplugin/concordance/sync/engine.lua#L751-L768)), `self.status.packs_again` isn't set while `result.downloads` still imports the re-fetched packs without `keep_deleted = true`.
6. **R2-L6 (`quickstart.lua`):** `readAgain(s)` ([quickstart.lua](../concordance.koplugin/concordance/quickstart.lua#L90-L100)) returns `nil` early on duplicate names before checking `Plugin.isChosen` across all servers; `"Use it anyway"` (line 127) saves stale `s`; `maybeRun()` (line 372) doesn't check `ReaderUI.instance.document`; `checkServer` (line 46) isn't wrapped in `pcall`.
7. **R2-L7 (Web `"N/A"` metadata):** [library.py](../concordance-web/app/library.py#L631-L652) reads `statistics.sqlite3` first and accepts `"N/A"` placeholders as real titles/authors, shadowing `ann_books`/`book_books`/`id_facts` and listing `"N/A"` on `/authors`.
8. **R2-L8 (Web `?notice=` spoofing):** [main.py](../concordance-web/app/main.py#L682) echoes raw `?notice=` query text into the banner above the CWA credentials form on `/settings` (map fixed notice codes instead).
9. **R2-L9 (Web `NaN` sort & stale `by_md5`):** `Book.series_order` ([library.py](../concordance-web/app/library.py#L394-L402)) can return `float("nan")` (breaking Timsort); empty-book pruning ([library.py](../concordance-web/app/library.py#L833-L837)) omits `uuid:` cloud keys from `by_md5` cleanup (301→404).
10. **R2-L10 (Web SQLite/ingest/sync/form/UI nits):** SQLite URI `f"file:{path}?mode=ro"` ([library.py](../concordance-web/app/library.py#L595), [main.py](../concordance-web/app/main.py#L596)) breaks on `?`/`#`/`%`; `ingest.lua:109` omits `busy_timeout` and line 136 omits finiteness check on `createdAt`; `sync.py:76-89` misses `OSError` / `ProcessLookupError`; `main.py:690` buffers full `request.body()` before `> 64 KB` check and line 704 mutates `cwa.read_at` outside `cwa.lock`; `app.js:11-15` doesn't clamp left-flipped tooltips and line 87 polls 25 min on server restart; dark-mode `button.danger` contrast (~2.6:1); `"1 days"` / `"1 pages"` pluralization.
11. **R2-L11 (Container & CI):** `main.py:106` now uses `request.url.scheme == "https"` for the `Secure` cookie flag (so `--forwarded-allow-ips *` affects cookie flags too); `compose.yaml` can add `cap_drop: [ALL]`, `no-new-privileges`, `read_only`; `release.yml:60` regex allows `".."`, line 71 conflates `git ls-remote` network failure (`128`) with missing tag (`2`), and line 158 doesn't lowercase `$GITHUB_REPOSITORY_OWNER` in release notes.
12. **R2-L12 (Scripts & tools):** [sync-dump-codec.sh](../scripts/sync-dump-codec.sh#L12-L21) doesn't verify marker count/order or trap `INT TERM`; [2-concordance-signature-timing.lua](../tools/2-concordance-signature-timing.lua#L55-L112) drifted from `id/scan.lua`; [make_fixture.lua](../concordance-web/tests/make_fixture.lua#L24) doesn't escape single quotes in `os.execute` and hardcodes `NOW = 1794000000`.
13. **R2-L13 (Test hygiene):** Silent `exit 0` skips across 7 Lua test suites (including silent no-notice skip of real-filesystem `UpdateCore.install` tests in [test_updatecore.lua](../tests/test_updatecore.lua#L285-L341)); [test_app.py](../concordance-web/tests/test_app.py#L39-L40) import-time `TODAY` midnight flake and unquoted `pid_file`; unsynchronized class-level `Handler.hits` in [fake_cwa.py](../concordance-web/tests/fake_cwa.py#L71); `smoke.sh` fixed `sleep 1` for `fake_cwa.py` and missing `INT TERM` trap; GNU-only `base64 -w0` in `test_concordance_settings_dav.lua:39`.
14. **R2-L14 (Coverage gaps):** `concordance/subprocess.lua` (0% coverage); `updatecore.lua` `fetchManifest`, redirect/HTTPS-downgrade, and SHA-256/rollback paths; `concordance-web/app/sync.py` normal `run_once()` flow; `app/cwa.py` `image_type`, `MAX_COVER`/`MAX_PAGES`/`MAX_SERIES`, and `304` revalidation; `app/main.py` `POST /sync` `next` sanitization and `/cover/{id}` error paths.

### Assessment of the follow-up review

Checked against `08b195c`. "Reproduced", "Read" and the priorities are as in the first assessment. **H1 to H5, M3, M5, M7 to M9, M11, M13 to M16, M20, L4 and L7 are now fixed**; see the end of this section.

**Result:** most are real, but the severities are too high. Only **R2-H1** can lose something of the user's, and it's worse than stated. The other five High findings are about tests, the release workflow and a developer tool: Medium or Low. Fix first: R2-H1, R2-M11 and R2-M15.

#### High

| # | Verdict | Checked | Priority | Notes |
| --- | --- | --- | --- | --- |
| **H1** | Valid, worse | Reproduced | 1 | The restored plugin was deleted from the server on the retry. **It also happens without a retry:** a sync deletes the file here, then ends with an error before `state.tsv` is saved. If another device puts the file back before the next sync, that sync deletes it from the server. The suggested fix only covers retries, so the deletion must also be saved when a sync ends with an error. |
| **H2** | Valid; Low | Reproduced | 2 | A false pass, but the code is right: with a proper header the test gets "bad record: … boom". |
| **H3** | Part 1 valid, part 2 not; Low | Read | 3 | `lacks()` and the `uuid:` check do pass when the request fails. But an empty `$book`, `$moby` or `$cover` already fails the test: `/highlights.md` is a 404, the home page doesn't list two files, and it isn't a PNG. |
| **H4** | Partly valid; Medium | Read | 2 | (1) Valid. (2) Narrower: `gh release create` refuses a version that has a release, so `plugin.json` is only replaced by an older version that has none, and devices never install a lower version. `:latest` can go back, as the image is pushed first. (3) Valid. |
| **H5** | Valid; Medium | The 0.92.3 run's log | 2 | "skipped (needs a KOReader emulator build and rclone)". Ubuntu's `lua-socket` package should do. |
| **H6** | Partly valid; Low | Read | 3 | It only affects the tool, and only without libzstd or for a frame that doesn't give its size, which the plugin always writes. (1) depends on how LuaJIT was built, and cut-short output is still reported as "no trailer (truncated?)". (2) is a misleading message. In (3), the size check changes nothing, as libzstd checks it. |

#### Medium

| # | Verdict | Checked | Priority | Notes |
| --- | --- | --- | --- | --- |
| **M1** | Valid, narrower | Read | 3 | A big segment between packs is copied once more. A first sync's come before the packs, so it's rare. Other devices don't normally download it again: `skipPacked` leaves out a pack holding only what they have. |
| **M2** | Valid; Low | Read | 3 | The error is caught and the next sync exports again. |
| **M3** | Valid | Read | 2 | Two files of one book on one device: the closed one keeps its old status or highlights until it's opened or another device's change arrives. |
| **M4** | Valid; Low | Read | 3 | Sizes are capped at 32 MB. The error is caught further up, so that sync fails and the file isn't recorded as bad. |
| **M5** | Valid, narrow | Read | 2 | Only when the folder is typed with other capitals than Dropbox shows, outside ASCII. The same fix as for H15. |
| **M6** | Valid; Low | Read | 3 | Losing the lock takes 15 minutes of failed renewals while uploads work, or a clock set back during a sync. |
| **M7** | Partly valid | Read | 2 | The part that matters: on a full disk, `pending.tsv` can go on naming files already put in place. Every start then reports an error, and settings sync is refused until the pulled settings are discarded. Links were already checked by the sync itself, so that part is hardening. |
| **M8** | Valid | Read | 2 | Only on servers that put spaces or line breaks inside `<href>`. No file is lost, but the file list forgets the `<` files. |
| **M9** | Partly valid; a decision | Read | 2 | Applying changes and asking about deletions while a kind is off is wrong. Recording may be wanted: changes made while it's off are then sent once it's on again. See below. |
| **M10** | Valid | Read | 3 | `W.cancelled` is set, but nothing looks at it here. |
| **M11** | Valid | Read | 1 | Not a rare case: the button is dark on dark on every page in dark mode. |
| **M12** | Valid, rare | Read; the web side reproduced | 3 | Needs a device name over 64 bytes, cut inside a letter. The plugin cuts it the same way (L4). |
| **M13** | Valid | Reproduced | 2 | A reading in 1970 gives a 550 KB page, which is harmless. One in 9999 gives 77 MB in 4.5 s. |
| **M14** | Valid, rare | Reproduced | 2 | One time after the year 9999 and the web app never loads new data again. Unlikely, but it stops everything. |
| **M15** | Valid | Reproduced | 1 | The failed load wasn't tried again, and the error disappeared. |
| **M16** | Valid | Read | 2 | The message says the catalog is being read, and it isn't. |
| **M17** | Valid, rare | Read | 3 | |
| **M18** | Mostly valid; Low | Read | 3 | An `rclone` from a test run hours earlier was still running. |
| **M19** | Valid; Low | Read | 3 | |
| **M20** | Valid | Seen | 2 | 12 old test folders are in `/tmp` now, and they filled the disk quota during phase 6. |
| **M21** | Mostly not | Read | – | Collection IDs are checked by the importer before the web app sees them, so they need no encoding. The tests are scripts, not meant for pytest. The false pass is real, but the next check covers it. |

#### Low

| # | Verdict | Priority | Notes |
| --- | --- | --- | --- |
| **L1** | Partly valid | 3 | Worth fixing: a message left open if `install` raises. The rest has no effect: the zip's SHA-256 is checked, and `plugin.path` has no trailing slash. |
| **L2** | Valid | 3 | Costs one extra try of the five. |
| **L3** | Not valid | – | `not lock.made` is meant: with a date, the next sync can still work out the age. A failed delete is tried again. Settings sync always adds `/Files` to the folder. |
| **L4** | Valid | 2 | The second part matters most: after changing the server, a failed `requeueAll` leaves highlights, book data and identity unsent for good. |
| **L5** | Valid, rare | 3 | Could bring back statistics deleted here. |
| **L6** | Mostly valid | 3 | "Use it anyway" with an old address is the part to fix. |
| **L7** | Valid | 2 | Reproduced: "N/A" is listed as an author. |
| **L8** | Valid | 3 | Reproduced. The text is escaped, so it's only misleading. |
| **L9** | Valid, rare | 3 | |
| **L10** | Mostly valid | 3 | All minor. |
| **L11** | Mostly not | – | A client can only change its own cookie's flag, and the owner's name is already lowercase. The `ls-remote` and `compose.yaml` points are reasonable hardening. |
| **L12**, **L13** | Mostly valid | 3 | All minor. The timing tool only measures speed. |
| **L14** | Not checked one by one | 3 | Tests to add along with other changes there, updater first. |

#### Suggested plan

1. **0.92.4:** H1, M11, M15, M14, M13, L4 and M7, each with a test that fails on `08b195c` where one can be written.
2. **Tests and releases:** H5, H4, H2, H3 and M20. No release needed.
3. **Next:** M3, M5, M8, M9, M16, L7, and what's still open from before (M15's reading sync parts, H13, the empty cookie and `recorded`).
4. The rest when working on that code.

**Decided (R2-M9):** when a kind is off in "What to sync", changes made meanwhile are still recorded, and sent once it's on again. Nothing is applied and no deletions are asked about while it's off. Done in step 3.

**Fixed: step 1.** Each has a test that fails on `08b195c`, except M11, which was checked by eye in Firefox, and the device name in L4. Choices made on the way:

- **H1:** a deletion is saved in `state.tsv` as soon as it's made, so it also holds when the sync is cancelled or ends with an error.
- **M7:** a file that has left `staging/` and is in its place counts as put in place. It isn't written again, as it may have been changed since. The hardening against links isn't done.
- **L4:** everything is queued before the new location is saved. If that fails, the next sync does it all again.
- **M13:** a book's chart is by month after three years, by year after ten, and over a century only years with reading are shown.
- **M14:** a reading after the year 9999 counts in the totals, but has no day.
- **M15:** a failed load is tried again after every import run, and the problem is shown until it works.

**Fixed: step 2.** Only tests, scripts and workflows changed. Choices made on the way:

- **H2:** the test gives the reader a format and versions, and checks that the error is the one raised.
- **H3:** `smoke.sh` ends when a page it searches can't be fetched, or has no book or cover link. It also waits for the stand-in CWA server instead of one second, and cleans up when interrupted.
- **H4:** `test-concordance.sh` uses the KOReader commits pinned in `concordance-web/Dockerfile`, so there is one place to change them. The release workflow refuses a version older than the newest release, does nothing for one already released, and stops if GitHub can't be asked. `:latest` and the updater's `plugin.json` are moved by a last job of their own, once the release exists; it can be run again by itself.
- **H5:** the keep-alive test falls back to the system's LuaSocket, which CI now installs. CI sets `CONCORDANCE_NO_SKIP=1`, so a test that can't run there fails (`tests/concordance/skip.lua`).
- **M20:** `test-concordance.sh` removes the folder it made, unless a test failed. `$LUA` is used everywhere, and the syntax check covers the tools, the ingester and the tests.

The release workflow's version checks were run against stand-ins for `gh` and `git`. The workflow itself is only proven by the next release.

**Fixed: step 3.** Each has a test that fails on `8eb9421`. This also closes what was open from before (M15's reading sync parts, H13, the empty cookie and `recorded`). Choices made on the way:

- **M3:** the other versions are only marked. They're written after the next sync, like changes from other devices.
- **M8:** as in `sync/webdav.lua`, properties the server says it doesn't have are left out too.
- **M9:** the check is in the parts that apply and ask, not in `main.lua`'s hooks, so it also holds for work already under way. The menu's "Removed highlights waiting for you" is hidden while highlights are off.
- **M15 (reading sync):** the history is only read for highlights when they're on, and collections and the history only looked at when book data is. Changed sidecars are still read with book data off: the changes are kept for later, and highlights need to know the books' files to match versions of a book. "Syncing…" goes away before KOReader asks for Wi-Fi.
- **M16:** another username drops the catalog and covers, as another address does. Otherwise the catalog is read again and the old one shown meanwhile.
- **L7:** only exactly "N/A", as KOReader writes it.
- **H13:** when a device's own `meta.json` is damaged, its folder is listed, the highest number there is used, and the file is written again with it, so that other devices look past a gap. The listing isn't used when the file can be read. That was tried: one stray `seg-900` made the device go on at 901, and the others missed what it sent until their next full listing. It isn't needed either, as `meta.json` is written with a pack's number before a later sync deletes what the pack holds. What's left is a file that can never be written while deletions work.
