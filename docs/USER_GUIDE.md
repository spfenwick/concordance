# Concordance — User Guide

## Overview

Concordance keeps your KOReader reading the same on every device through your own Dropbox or WebDAV server. It works on plain KOReader on its own; with [Athenæum](https://github.com/spfenwick/athenaeum) (an optional companion plugin that puts a Calibre-Web or Calibre-Web Automated OPDS catalog in KOReader's file browser, requiring the ZenOS UI plugin), the two also share what you've read across cloud books and book versions.

|  | Concordance | Athenæum *(optional)* |
| --- | --- | --- |
| What it does | Syncs settings, reading statistics, highlights, bookmarks, book status, collections and history | Lists every book in your Calibre-Web or Calibre-Web Automated OPDS catalog, downloaded or not |
| Needs | A Dropbox or WebDAV server in Cloud storage | ZenOS (a third-party KOReader UI plugin, with book sources) and a Calibre-Web or Calibre-Web Automated OPDS catalog in KOReader's OPDS plugin (other OPDS servers aren't supported; tested only with Calibre-Web Automated) |
| Menu | Tools → Concordance | Athenæum |
| Settings files | `settings/concordance/` | `settings/athenaeum/settings.lua` (this device), `settings/athenaeum/shared.lua` (can be synced) |

Concordance also has an optional web app, **Concordance web**, for browsing your books, highlights and reading statistics in a browser.

<a id="athenaeum"></a>

## Athenæum

Athenæum is optional and has its own repository and user guide: [spfenwick/athenaeum](https://github.com/spfenwick/athenaeum/blob/main/USER_GUIDE.md). This guide covers Concordance, and what the two do together ([Using them together](#using-them-together)).

## Concordance

Concordance keeps KOReader the same on all your devices through your own server: your settings, reading time, highlights and the state of every book. Syncing only ever adds reading time, and a change made on one device (a deletion too) is made on the others, with the later change winning. Removing many highlights at once asks first.

This relies on two things: each device's clock being roughly right (KOReader sets it from the network), and a server and connection you trust, since what's on the server is what devices take.

### Setting up

1. **Install the plugin.** Download `concordance.koplugin.zip` from [Releases](https://github.com/spfenwick/concordance/releases), unzip `concordance.koplugin` into KOReader's `plugins/` folder (for example, `.adds/koreader/plugins/` on Kobo, `/mnt/us/koreader/plugins/` on Kindle, or `/sdcard/koreader/plugins/` on Android) and restart KOReader. After that it updates itself from GitHub (Tools → Concordance → **Updates**). For reading statistics, make sure KOReader's **Reading statistics** plugin is enabled (Tools → More tools → Plugin management, and turned on in Tools → Reading statistics).
2. **Add your server in Cloud storage.** In KOReader, open file browser → **Cloud storage** and add a Dropbox or WebDAV server (such as Nextcloud, Synology or a self-hosted WebDAV server). Either works for everything Concordance syncs. *(If you skip this, the setup wizard has an **Open Cloud storage** button to take you there.)*
3. **Run the setup wizard.** Open the file browser (if KOReader starts straight into your last book, exit to the file browser first) and wait a few seconds: the setup wizard asks for the server (checking that it answers), the folder on it (`/KOReader` by default) and what to sync (with Athenæum installed, after Athenæum's own steps). Nothing is saved until **Finish**, which runs the first sync. You can run it again any time from Tools → Concordance → Server → **Set up…**.

**Or set it up manually:**
- Tools → Concordance → **Server**: choose your server. Nothing syncs until a server is chosen. For WebDAV, use the same address and username on every device (the name can differ); if the server's address changes, Concordance asks whether the server with the old name is the one to use. For Dropbox, give the server the same name in Cloud storage on every device: that's how Concordance knows it.
- Tools → Concordance → Server → **Folder on server**: `/KOReader` unless you change it. Use the same folder on every device.

**Adding another device:** Repeat the steps above on each device using the same server and folder. A device's first sync scans its existing history and merges with what's already on the server — it won't overwrite your other devices' statistics, highlights or book status. (If you also use settings sync, see [Settings sync](#settings-sync) below for which device to sync first.)

**Before your first sync, check these KOReader settings:**
- Turn off **Export annotations on book closing** (reader menu → Bookmarks → Bookmark settings) — the import that goes with it deletes highlights that aren't in the exported file, which can include highlights synced from other devices.
- Turn off Reading statistics' own **Cloud sync** (Tools → Reading statistics → Cloud sync) on synced devices — the two disagree about deletions.
- Leave **Write highlights into PDF** off for synced PDFs — highlights written into the PDF file would appear twice alongside synced ones.

### What syncs

| What | When |
| --- | --- |
| Settings, plugins, patches, fonts, dictionaries, style tweaks | Only when you ask |
| Reading statistics (time per page) | Automatically |
| Highlights, notes and page bookmarks | Automatically |
| Book status, rating, review, custom metadata | Automatically |
| Reading progress (the percentage shown in the file browser — not your open page) | Automatically |
| Handmade table of contents, hidden flows | Automatically |
| Collections, favorites and reading history | Automatically |

**What Concordance doesn't sync:**
- **Your book files.** Put your books on each device yourself (or use Athenæum, Calibre or OPDS). Each device can organise them into different folders.
- **Your exact page / reading position.** Concordance syncs the progress percentage shown in the file browser, not where a book opens. Keep using KOReader's built-in **Progress sync** (KOSync) for your place in the book.
- **KOReader's main settings (`settings.reader.lua`).** KOReader writes it back from memory, so settings sync skips it.

Each automatic item can be turned off in Tools → Concordance → **What to sync** (settings sync has its own menu). Automatic syncs run when a book is opened (only if Wi-Fi is already on) or closed, on wake-up, when the network connects, and 20 seconds after KOReader starts. Book status and the rest also sync a few seconds after you change a book's status, rating, review or metadata (only if Wi-Fi is already on). They run in the background, so reading isn't interrupted. Without a network they're skipped and the next sync catches up, unless you turn on More → **Turn on Wi-Fi for automatic syncs**. You rarely need to sync by hand; when you do, **Sync now** is on the Status page.

### Dropbox or WebDAV

Both keep the same files and sync the same things. The details and differences:

- **Folder layout on the server.** Inside your chosen folder (default `/KOReader`), Concordance keeps two subfolders: `Reading/` (reading statistics, highlights, book data and book versions) and `Files/` (settings sync).
- **Moving between them.** Choosing another server (or folder) makes each device send everything it has to the new place at its next sync, and take what's there. A device that's no longer in use can't send its part, so to keep everything (including settings sync), copy the whole `<folder>` to the new server first (with a file-sync tool like `rclone`, for example), then choose it.
- **Dropbox's folder** is relative to what KOReader's Dropbox app can see: the whole Dropbox, or for a custom app with its own App folder, `Apps/<app name>/`. So the default `/KOReader` is `Apps/<app name>/KOReader` in the latter case.
- **Concordance web** reads the files from a folder on the machine it runs on, so with Dropbox it needs a copy of them there (see [Concordance web](#concordance-web)).

### Settings sync

To get started, choose Tools → Concordance → Settings sync → **Start a list of what to sync…** to create a starter `settings/concordance/sync.txt` on your first device. (If your other devices already sync settings, skip this and tap **Sync now** instead: it fetches their list.)

You can edit `settings/concordance/sync.txt` (over USB or a file manager) to list one pattern per line, starting with `/` from KOReader's folder:

```
/settings/gestures.lua
# if you use ZenOS
/settings/ZenOS/**
/styletweaks/**
/data/dict/**
< /fonts/**
```

- Every line must start with `/`. Use `/**` to match files inside a folder (not a trailing `/`). `*` matches within a name, `**` across folders, and `#` starts a comment. Anything not listed is left alone.
- A line starting with `<` is pull only: put the files on the server yourself under `<folder>/Files/files/` mirroring KOReader's folder (for example, `<folder>/Files/files/fonts/` for `< /fonts/**`), and devices download them.
- The list itself syncs too, so change it on one device and the others follow.
- **Preview changes** shows what a sync would do without doing it.
- When a file changed on both sides, the sync asks which to keep: the server's versions, this device's, or the newest. The others are saved in `settings/concordance/settings-sync/conflicts/`. "Decide later" leaves them as they are until the next sync.
- A listed file you delete on one device is deleted on the server and the other devices.
- KOReader's main settings file, `settings.reader.lua`, is never synced: KOReader writes it back from memory, so a pulled copy would be lost. Concordance also automatically skips its own per-device files (`device.lua`, `state.sqlite3`) and self-updating plugins (`concordance.koplugin`).
- Pulled settings are put in place at the next start, and the sync offers to restart.

Sync first from the device whose settings you want to keep.

### Reading statistics

Each device uploads only its own new reading, and merges everyone else's. Your Reading statistics then show time read on every device. Statistics you reset on one device are not reset on the others.

Don't also use Reading statistics' own "Cloud sync" (Tools → Reading statistics → Cloud sync) on the same devices: the two disagree about deletions.

### Highlights, notes and bookmarks

- Edits sync too: note text, colour, style and adjusted ends. If the same highlight changes on two devices, the later change wins.
- They arrive in the book you're reading right after a sync, and in other books the next time they're opened.
- Removing one removes it everywhere.
- **Removing many at once asks first.** If more than 5 of a book's highlights disappear together (say its settings were reset), you choose: **Restore them here**, **Remove everywhere** or **Ask later**. Five or fewer are removed everywhere without asking.
- Two highlights made in the same book in the same second on different devices count as one: one replaces the other.

Turn off KOReader's "Export annotations on book closing" (reader menu → Bookmarks → Bookmark settings), and leave "Write highlights into PDF" off for synced PDFs (embedded highlights would appear twice alongside synced ones).

### Book status, collections and history

- Mark a book finished, rate or review it, or edit its metadata on one device, and the others match. Clearing a rating or review, or taking a book out of a collection, clears it on the others too.
- Collections and favorites follow the book, not its folder, so devices can organise files differently. Each device keeps its own sort order.
- Books read on another device appear in this device's History at the time they were read: after that device has synced (on opening the book if its Wi-Fi is on, otherwise at its next sync) and this one syncs next. The latest book read anywhere is the one KOReader reopens. Without Athenæum, a book read elsewhere appears in History here only if this device already knows about that file (it has been opened here before, or is in a collection or history).
- A device's first sync doesn't overwrite what other devices already have.
- How far you've read shows in the file browser on every device, without opening the book (only for books that already have a reading status on that device, so untouched books aren't marked as in progress). It's for display: Concordance doesn't sync your place in the book, so where a book opens is up to KOReader's Progress sync. Opening a book doesn't send your older place unless you move. Marking a book unread (in ZenOS) clears its progress on the other devices. If you use KOReader's Wallabag plugin, an article at 100% on another device is archived as if you'd finished it here.

### Book versions

Editing a book on your server or in Calibre (a new cover, new tags) rewrites its file, so KOReader would normally see a brand-new book. Concordance reads the book ID Calibre writes into each EPUB and treats files sharing it as versions of one book.

| Shared between versions | Same book ID | Same text too |
| --- | --- | --- |
| Status, rating, review, custom metadata | Yes | Yes |
| Reading progress (percentage) | No | Yes |
| Reading statistics | Yes | Yes |
| Highlights, bookmarks, handmade table of contents, hidden flows | No | Yes |
| Reading position (KOReader's Progress sync) | No | Yes |

Highlights and positions only cross between versions with the same text, so a different edition keeps its own.

Files sharing a book ID count as one book when their titles agree, their text is the same, or they share both of Calibre's IDs. A retitled new edition with different text and only one ID in common is kept apart; so are different books that share an ID by mistake.

With Athenæum installed, catalog books in its folder are recognised whether or not they've been opened. A file with no book ID of its own (a PDF, or an EPUB without one) that Athenæum matches by title shares status, rating and statistics with its catalog book; an EPUB with its own ID goes by that instead. If Athenæum stops matching a file to a book, the device that made the match withdraws it at its next sync.

Tools → Concordance → **Status** shows how many books are known in more than one version; Concordance web's **Versions** page lists them.

### Menu

Tools → Concordance, in the file browser and the reader:

| Item | What it does |
| --- | --- |
| Server: *name* | Where your data is kept: **Set up…** (the setup wizard), the server, and **Folder on server** |
| What to sync | **Reading statistics**, **Highlights, notes and bookmarks**, **Book status, collections and history**, all on by default. Each applies to every sync. While highlights or book data are off, your changes are still noted and sent once they're on again; nothing from other devices is put into your books |
| Status: synced … | When it last synced, or what's wrong. Opens the Status page (server, last syncs and errors, devices seen, books in several versions) with **Sync now** |
| Settings sync → Start a list of what to sync… / Sync now / Preview changes / Log / Discard pulled settings waiting for a restart | Settings sync (*Start a list…* appears when no `sync.txt` exists; *Discard…* appears while pulled settings await a restart) |
| More → Turn on Wi-Fi for automatic syncs | Off by default |
| More → Troubleshooting → Rebuild from server | Imports every device's files again; deletes nothing |
| More → Troubleshooting → Reset device ID | For a device restored from another's backup |
| Updates (*version*) → Check for updates / Automatic updates | Concordance's own updates; Athenæum checks for its own |

Each sync is also a gesture under General ("Concordance: sync statistics and highlights", "Concordance: sync settings", and so on).

**Device names:** Each device is identified by the **Device hostname** set in KOReader's Progress sync plugin (falling back to the device model). Setting a distinct hostname is helpful if you own two devices of the same model.

### Concordance web

An optional web app that shows what Concordance keeps on your server. It runs as a Docker container on a machine that has the server's files in a folder (the WebDAV server itself, or a copy of the Dropbox folder kept with a tool like `rclone`) and only reads them.

- **Home**: reading time today, this week, month and year, streaks, a 12-month calendar, books in progress, recent highlights.
- **Books**: filter by status, collection, author, series or tag, search and sort, with tabs listing Authors, Series and Tags; each book shows its review, rating, reading time, highlights by chapter (downloadable as Markdown) and sessions.
- **Highlights**: every highlight and note, newest first, with search and a colour filter.
- **Statistics**: per year or all time, by month, time of day and day of the week.
- **Versions**: books known in more than one file, and how they were matched.
- Covers, descriptions, tags and series can come from your Calibre-Web or Calibre-Web Automated server.

Start it using `concordance-web/compose.yaml` with `docker compose up -d` (or directly with `docker run`), setting `READING_DIR` to your server's `<folder>/Reading` and `TZ` to your timezone (it defaults to `Pacific/Auckland`), then open `http://<server>:8080`. Set both `WEB_USERNAME` and `WEB_PASSWORD` to require a password. With Dropbox, keep a copy of `<folder>/Reading` on that machine with `rclone`, and point `READING_DIR` at it. See [concordance-web/README.md](../concordance-web/README.md) for the `docker run` command, `compose.yaml` and a ready-to-use `rclone` setup.

## Using them together

With both Concordance and Athenæum installed, Athenæum knows what you've read on every device, and a book counts as one book however many times its file has changed (see [Book versions](#book-versions)).

### What you see

- **Downloaded books show it too, before you open them.** In ZenOS, a book downloaded into the library but not opened here yet shows its status and rating from your other devices. Once you open it, it has its own, kept in step by Concordance.
- **Details show your history.** A cloud book's details sheet adds a line such as "Finished · ★★★★☆ · Last read 12 Oct 2026 on Kobo Forma".
- **Mark cloud books from their details.** A cloud book's details sheet has a **Read status** menu, as in ZenOS's book menu (Unread, Reading, On hold or Finished), so you can mark a book you've read elsewhere (on paper, say) without downloading it. It syncs like any other status. Unread removes the book's status on every device, so it shows as new; opening it again marks it as reading.
- **History includes cloud books.** A book you read on another device appears in History under its title even if it isn't downloaded here; tap it to see its details and download it, or long-press it to remove it from History (in ZenOS, also from Home's Recently read). Once downloaded, the entry becomes the file.
- **The sleep screen shows it too.** With the sleep screen set to show the book cover, a book you read more recently on another device shows its cover here even if it isn't downloaded (Athenæum 0.11.4 or later). Athenæum fetches a full-size cover for it in the background; until then the smaller list cover is used. The cover updates the next time the device goes to sleep after a sync.
- **Metadata edits sync.** With Concordance syncing (a Dropbox or WebDAV server set up), ZenOS's metadata editor keeps an EPUB's edits in KOReader's custom metadata rather than writing them into the file, so they reach your other devices. On library books they show over the catalog's metadata.
- **Downloads open where you left off.** A book Athenæum has just downloaded is matched at once, so it opens with its status and highlights from other devices.

## Tips and troubleshooting

| Problem | What to do |
| --- | --- |
| Statistics missing on a device | Concordance → More → Troubleshooting → Rebuild from server (adds only, never deletes) |
| Device restored from another device's backup | Concordance → More → Troubleshooting → Reset device ID |
| "Removed highlights waiting for you" in the menu | Choose whether to restore them here or remove them everywhere |
| Pulled settings waiting for a restart | Restart KOReader, or discard them from the menu to keep this device's settings until the next settings sync |
| Moving to another server | Copy the whole folder to the new server, then choose it under Concordance → Server on each device |

Things to avoid:

- Don't sync books' `.sdr` folders or `docsettings/` (KOReader's per-book metadata folders), `history.lua` or `collection.lua` with settings sync or another file sync; Concordance already handles them.
- Don't copy Concordance or Athenæum between devices with settings sync; they update themselves.
- Reading statistics and history entries you remove on one device stay on the others: to clear statistics everywhere, reset them on every device and remove the server's files by hand. Other deletions (highlights, ratings, reviews, collections, listed settings files) do sync.
- Notes and reviews are sent as plain text to your server; passwords are never logged.

Log lines start with `Athenaeum:` or `Concordance:` in KOReader's `crash.log` (in KOReader's folder).
