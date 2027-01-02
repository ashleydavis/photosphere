# A faster database layout for Photosphere

This is a proposal for how Photosphere stores the information about photos. The photos, display copies and thumbnails stay exactly where they are. Only the contents of the `.db` directory change.

The layout was tried out before this was written. A throwaway prototype stored the 102,050 real records that were in the test import database on 2 January 2027. Each number below is marked as measured or estimated, and [What is not proven](#what-is-not-proven) lists what the prototype did not cover.

## The idea

- Write small files that never change. To add photos, add files.
- Now and then, join several small files into bigger ones in the background.
- Keep one small list of which files are in use. An import takes effect when that list is replaced.
- Save each edit as one tiny file, so editing never waits for the rest of the database.
- Keep one full copy of each photo's record. Everything else is built from it and can be rebuilt at any time.

Large databases such as [RocksDB](https://github.com/facebook/rocksdb/wiki/RocksDB-Overview) are built on the same idea: add sorted files, join them later and keep a list of the files in use.

## The problem with version 6

Version 6 is the format this proposal replaces.

- **Records are mixed into 100 files by id.** A batch of 250 photos touches nearly all 100 files, and each touched file is rewritten in full. At 16,000 photos, each batch rewrote about 66% of `.db/bson` (measured).
- **Each record is stored three times in full**, once in the record files and once in each of the two sort orders. At about 102,000 photos `.db` was 986 MB (measured).
- **The gallery loads every record before it is complete.** On a Pixel 6 with 8,109 photos, the first photo appeared after 86 seconds and the last after more than 10 minutes (measured).

Two parts make up most of a record (measured): the tiny preview picture is about 1,390 bytes of 3,200, and the camera details are about 1,180. The gallery never uses the camera details.

## What is stored

| Table | What it holds for each photo | Sorted by | Size for 102,050 photos |
|---|---|---|---|
| Records | Everything, with the time each field last changed. **The source of truth.** | Photo id | 113 MB |
| Files | Hash, size and date of the original, display copy and thumbnail. **The source of truth for files.** | Photo id | 16 MB |
| Cards | What the gallery shows, including the tiny preview, without the camera details | Sort order | 90 MB |
| Outline | Width and height only | Sort order | 2 MB |
| Search text | File name, path, description, place and labels | Date | 3 MB |
| File hashes | The hash of the original, to spot duplicates | Hash | 5 MB |

- The total was 229 MB with one sort order (measured), against 986 MB for `.db` in version 6, which has two.
- The Files sizes use made-up hashes of the right length. The Records sizes leave out the field times, which add about 24 bytes a record before compression.
- Each further sort order, such as location, needs its own Cards and Outline. That adds about 92 MB (estimated from the date order).
- Each table is split into files of up to 1 MB before compression for Records, Files and Search text, and 256 KB for the rest. Many photos share each file.
- Each file is compressed and ends with a checksum, so damage is found when it is read.
- The tiny preview is stored as raw bytes instead of text, which makes it a quarter smaller.

Four more small things complete the database:

- **The list of files in use.** It also holds the format version, a change number, the number of photos in each month and the top hash. It was 60 KB (measured).
- **The hash tree**, described below. It is always about 130 KB.
- **The first page:** the newest 100 cards in one file, ready to show.
- **The edits folder:** edits that have not been added to the tables yet.

## How each job works

### Importing

1. Store the original, display copy and thumbnail. Assets are always secured first.
2. Write one small file per table for the batch of 250 photos.
3. Write the hash tree, then replace the list of files in use.

If the import stops before step 3, the database is unchanged. The next program to take the write lock removes the files left over, because they are not in the list.

Photos and their file entries take effect together, because one list covers both.

Joins run in the background. When a table has eight groups of files of a similar age, they are joined into one larger group. Joining reads the groups side by side and keeps one file from each in memory.

| Measured on the desktop | 102,050 photos | 510,000 photos |
|---|---|---|
| Written per batch of 250, on average | about 1.8 MB | about 2.3 MB |
| Time per batch, on average | 75 ms | 110 ms |
| Longest single join | 1.9 seconds | 6.1 seconds |
| Record data held in memory while joining | 10 MB at most | Not measured |

- The time covers only the database work, not copying photos or making thumbnails.
- The 510,000 photos are the real records repeated five times with different ids.
- The memory row counts record data only. The whole prototype used 78 MB above its starting point when it cleaned up memory often, and 307 MB when it did not.

Duplicates are looked up for a whole batch at once, so the hash table is read at most once per batch.

### Opening the gallery

1. Read the list of files in use.
2. Read the first page file and show it, with its tiny previews.
3. Read the edits folder and apply its edits to what is shown.
4. Read the outline in the background, so the scroll bar and page length are exact.

### Jumping anywhere

The outline gives the size and order of every photo, so the gallery can work out the position of each one without loading it. It then loads only the cards on screen.

The gallery keeps the outline in memory and only the cards near the screen. The outline is 28 bytes a photo, or about 3 MB for 102,050 photos.

| Measured on the desktop, files not in memory beforehand | 102,050 photos | 510,000 photos |
|---|---|---|
| Open and read the first 100 photos | 21 ms, 0.5 MB | 32 ms, 1.1 MB |
| Jump and read 100 photos | 25 to 38 ms | 67 to 112 ms |
| Read the whole outline | 23 ms | 254 ms |
| Search the text of every photo | 73 ms | 652 ms |

The time to draw the page is not included. These times were measured without the first page file, which cuts opening from 6 files to 2, plus any waiting edits.

### Editing and deleting

Editing must feel instant, so an edit does the least work possible:

1. Show the change on screen straight away.
2. Write one tiny file to the edits folder. It holds the photo ids, the changed fields and the time. The edit is safe once this file is written.

That is all the user waits for. The edit does not read the full record, rewrite a table, update the hash tree, take the write lock or wait for an import, a join or the network. Its cost is the same however large the library is.

- **Editing many photos at once** writes one file for the whole action.
- **Reading:** edits in the folder are applied on top of the tables, so every screen and search shows them.
- **Two programs editing at once** write files with different names, so neither overwrites the other. The field times decide which value wins.
- **If an edit cannot be saved,** the screen puts the old value back and shows the error.

Later, in the background, the waiting edits are added to the tables together:

1. Take the write lock and write the changed records as new small files. The newest copy wins when files are read or joined.
2. For a photo whose sort position changed, write a marker that removes the old position. This is what stops a photo from appearing twice.
3. For a deleted photo, write a marker in each table. The Records table keeps its marker permanently, so a sync cannot bring the photo back.
4. Replace the list. It names the edit files that were added, so an interruption cannot add one twice. Then remove those edit files.

A sync adds the waiting edits to the tables first, so they are included. Each field time follows the version 6 rule: always later than the time it replaces.

In the prototype, which had no edits folder, 200 single edits to 102,200 photos all read back correctly and took 68 ms on average. One waited 7.6 seconds for a join. The edits folder removes both the table writes and that wait.

### The hash tree

- Each record has its own hash, made from its contents.
- Photos are divided into 4,096 groups by id. Each group has one hash, made by combining the hashes of its records with XOR, as [Cassandra](https://raw.githubusercontent.com/apache/cassandra/trunk/src/java/org/apache/cassandra/utils/MerkleTree.java) does. Group hashes show where two databases differ.
- The top hash covers every record. It uses [LtHash](https://engineering.fb.com/2019/03/01/security/homomorphic-hashing/), a published method that can add or remove one record without reading the others. Its authors give it [at least 200 bits of security](https://eprint.iacr.org/2019/227), so nobody can practically build fake records to match it. The top hash is 2 KB.
- The hash depends only on the contents. Two databases with the same photos get the same top hash, even when their files were joined differently. The prototype confirmed this for the group hashes.
- Adding or editing a photo updates one group, without reading the other photos.
- The Files table has a hash tree of its own, made the same way.

If the top hashes still differ after the differing groups are synced, the sync compares every record. Weak group hashes can therefore cost time but cannot hide a difference.

### Syncing and merging

1. Compare the two top hashes. If they match, stop.
2. Compare the 4,096 group hashes, which is one 128 KB file from each side.
3. Read only the records in groups that differ.
4. Merge field by field, with the same rules as version 6: the newest change to each field wins.
5. Compare the top hashes again. If they still differ, compare every record.

Records keep a time for each field because the merge needs it. After 200 random edits, 195 of the 4,096 groups differed (measured).

### Checking and repairing

`psi verify` checks each file's checksum, recalculates the hash tree from the records and compares the two. `psi repair` can rebuild Cards, Outline, Search text, File hashes and the first page from the records. Damaged records or file entries have to come from another copy of the database.

### Mobile copies

A mobile keeps the list, the hash tree and the outline. It fetches cards as the user looks at them. A fetched file never changes, so it is never fetched twice while it is in use. The largest files are about 1 MB, where version 6 has files of 13 MB that time out on mobile.

### Encryption and cloud storage

- Files are written once and whole, so the encryption and S3 storage that Photosphere has work without change.
- Amazon S3 [shows a write to all readers straight away](https://docs.aws.amazon.com/AmazonS3/latest/userguide/Welcome.html), so a reader gets either the old list or the replacement.
- The write lock stays. Amazon S3 and Cloudflare R2 can also [refuse to replace the list if someone else changed it first](https://docs.aws.amazon.com/AmazonS3/latest/userguide/conditional-writes.html). [DigitalOcean Spaces](https://docs.digitalocean.com/reference/api/spaces/) does not document this for uploads, so there the lock is the only protection.
- After a join, the replaced files are kept for a while before they are deleted, because another program may still be reading them. A program that finds a file gone reads the list again.

## How it meets each requirement

| Requirement | How it is met | State |
|---|---|---|
| Works for the CLI, desktop and mobile | One format for all three. A mobile fetches only the files it needs. | Desktop reads measured. Mobile not measured. |
| Fast import of huge libraries | A batch adds files and does not rewrite the whole database. | Measured at 102,050 and 510,000 photos, database work only. |
| Low memory during import | Holds one batch, the list of files in use, the hash tree and one file from each group being joined. | Record data measured. The Zig version is not built. |
| First page practically instantly | Reads the list and one ready-made file. | Measured on the desktop. Mobile and S3 not measured. |
| Jump anywhere practically instantly | The outline gives every position, then only the cards on screen are read. | Measured on the desktop. Mobile and S3 not measured. |
| Sort by any index | Each sort order has its own Cards and Outline, built from Records. | Date order measured. Location order not built. |
| Storage efficient, with records grouped together | Many photos share each file, and the camera details are stored once. | Measured with one sort order. |
| Editing is practically instant | An edit is shown at once and saved as one tiny file. The rest happens in the background. | Part of the design. Not measured. |
| One source of truth | Records and Files, plus edits waiting to be added to them. Every other table can be rebuilt from Records. | Part of the design. The rebuild is not tested. |
| The merkle tree stays | A hash per record, a hash per group and a top hash. | Record and group hashes checked against a full recalculation. The LtHash top hash is not tested. |
| Per-field versions stay | Each record keeps its field times, and the merge rules do not change. | Part of the design. The prototype left the field times out. |

## Nothing gets worse than version 6

Each way this design could be worse than version 6, and what prevents it. Where the prototype did not cover it, the table says so.

| Possible problem | Why it is no worse than version 6 | State |
|---|---|---|
| Joins could hold up edits. | An edit writes one tiny file and waits for no other work. | Follows from the design. Not measured. |
| A small edit could write a lot. | Version 6 rewrites whole files of about 3 MB each. This design writes the edit alone, then adds waiting edits to the tables together. | Version 6 file sizes measured. |
| More files: 1,029 for 102,050 photos with one sort order, against about 420 with two. | The photos already take three files each, so this adds well under 1%. Opening the gallery needs two, plus any waiting edits. | File counts measured. |
| A mobile could fetch joined files again. | Version 6 makes a mobile fetch a whole index page again after any change to it, about 6% of the date index for each batch. Here the cards written for each batch, joins included, came to about 0.7 MB. | Measured. The version 6 figure is from 16,000 photos. |
| A damaged list could stop the database opening. | Version 6 has the same risk with `.db/files.dat`. Here the previous list is kept as a spare, and file names hold the table and age, so `psi repair` can rebuild it. | Not tested. |
| Interrupted work could leave files behind. | The next program to take the write lock removes them. The list never names them, so they are never read. | Not tested. |
| The hash tree could be easier to fool. | The top hash uses LtHash, and a mismatch there is never ignored. | From published research. |

One cost comes with any format change: older versions of Photosphere cannot open an upgraded database. They refuse to open it, so they cannot damage it. Update the app on every device before upgrading the database, and no device is locked out.

## What is not proven

| Question | How to settle it |
|---|---|
| Is it fast on a mobile? Every time above is from a desktop with a fast disk. | Run the same reads on the Pixel 6, from its own storage and from S3. |
| How long does the first page take from S3? It needs two files. | Measure it from a mobile. |
| How long does saving an edit take on a mobile, with encryption on? | Time the write of one edit file on the Pixel 6, including during an import. |
| How much memory does the Zig version use? The prototype was TypeScript. | Import the full photo library and record memory. |
| Do removal markers work when photos are deleted or change date? | Test deletes, date changes and joins together. |
| Are waiting edits added to the tables exactly once? | Interrupt the work at each step and compare every record. |
| Does it work with two programs writing at once? | Run two writers and check that no change is lost. |

The first three decide whether the design meets its goals on mobile. Answer them before building the rest.

## Moving from version 6

### Upgrading one database

`psi upgrade` does all of this. No photo, display copy or thumbnail is touched.

1. Take the write lock and run the version 6 checks. Stop if the database is damaged.
2. Check there is enough free space. The finished tables take about a third of the size of `.db`, and joining files needs extra room while it runs, so allow half (estimated).
3. Read the 100 record files one at a time and write the Records table to `.db/v7/`, beside the version 6 files.
4. Write the Files table from `.db/files.dat`.
5. Build the other tables from Records.
6. Check the result: the same number of records, every field and field time equal to version 6, every file entry equal and a hash tree that matches when recalculated.
7. Switch over. Copy `.db/files.dat` to `.db/files-v6.dat`, then replace `.db/files.dat` with a small file marked version 7.

- **If it stops before step 7,** the version 6 database still works. Running the upgrade again starts from the beginning.
- **Older versions of Photosphere refuse to open the upgraded database,** because they do not recognise version 7. This comes from reading the code and needs a test.
- **To go back,** restore `.db/files-v6.dat`. Changes made after the upgrade are lost, so this is only for a problem found straight away.
- **The version 6 files stay** until the user removes them with a separate command, which first verifies the version 7 database.

The prototype built all its tables from the real record files in about 31 seconds on the desktop. The full upgrade takes longer because of the checks. An upgrade straight to S3 has not been measured.

### Upgrading copies of a database

1. Update the app on every device.
2. Sync every copy, if possible.
3. Upgrade the main database.
4. Upgrade each full copy separately. Copies with the same photos get the same hashes, so the next sync finds them equal and copies no photos.
5. A mobile copy sends its unsynced changes first, then fetches the version 7 list and outline. It keeps the photos and thumbnails it already has.

A mobile may hold unsynced changes when the main database has already been upgraded. The app therefore has to read its own version 6 records and merge them field by field into the version 7 database. Otherwise those changes would be lost.

Photosphere refuses to sync a version 6 database with a version 7 one in any other case, and the message says to run the upgrade.

### Order of the work

1. Build the table reader and writer in Zig, as a package of its own.
2. Measure it on the Pixel 6 and S3. Include saving an edit. **Stop here if the first page or an edit is not fast enough.**
3. Build the upgrade and its checks. Test it on a copy of a large version 6 database.
4. Move importing over, then run the full photo library import and record memory, speed and failures.
5. Move the gallery over: first page, outline, jumping and search.
6. Move editing and deleting over, with the edits folder and the background work that empties it.
7. Move syncing, mobile copies and the merge of unsynced version 6 changes over.
8. Move `psi verify`, `psi repair` and the other commands over.
9. Run every test on each platform, including an interrupted upgrade, an interrupted join, a full disk and encrypted databases.
10. Release it. Keep the version 6 reader for as long as people may still have version 6 databases.

Version 6 stays the default until step 9 passes.

## Sources

### Published research and documentation

| Source | What it supports here | How it was read |
|---|---|---|
| [RocksDB overview](https://github.com/facebook/rocksdb/wiki/RocksDB-Overview) | Sorted files whose blocks are never modified once written | Read |
| [RocksDB manifest](https://github.com/facebook/rocksdb/wiki/MANIFEST) | Keeping a record of which files are added and removed | Read |
| [RocksDB universal compaction](https://github.com/facebook/rocksdb/wiki/Universal-Compaction) | Joining groups of files means less writing, in exchange for reading more files | Read |
| [Cassandra merkle tree source code](https://raw.githubusercontent.com/apache/cassandra/trunk/src/java/org/apache/cassandra/utils/MerkleTree.java) | Combining record hashes into a group hash with XOR | Read in part, including the code that does this |
| [Facebook on LtHash](https://engineering.fb.com/2019/03/01/security/homomorphic-hashing/) | The 2 KB top hash that records can be added to and removed from | Search extract only |
| [Securing Update Propagation with Homomorphic Hashing](https://eprint.iacr.org/2019/227) | The 200 bits of security | Search extract of the summary only |
| [Amazon S3 user guide](https://docs.aws.amazon.com/AmazonS3/latest/userguide/Welcome.html) | Readers see a write straight away | Read |
| [Amazon S3 conditional writes](https://docs.aws.amazon.com/AmazonS3/latest/userguide/conditional-writes.html) | Refusing to replace a file that someone else changed | Read |
| [Cloudflare R2 S3 compatibility](https://developers.cloudflare.com/r2/api/s3/api/) | The same protection on R2 | Read |
| [DigitalOcean Spaces reference](https://docs.digitalocean.com/reference/api/spaces/) | That protection is not documented for uploads | Read |

### Measurements and code

| Source | What it supports here |
|---|---|
| File sizes and change times in the test import database at 16,000 photos | How much version 6 rewrites for each batch |
| [Mobile sync at scale](performance/mobile-sync-at-scale.md) | The Pixel 6 figures |
| The version 6 test import database, read on 2 January 2027 | Version 6 file sizes and what fills a record |
| A throwaway TypeScript prototype, run on 2 January 2027 on a Linux desktop with an NVMe disk, while an import was running | Every figure for the proposed layout marked as measured. The prototype has been deleted, so repeating the figures means writing it again. |
| The Photosphere Zig source: `bdb-zig`, `merkle-tree-zig`, `serialization-zig`, `storage-zig` and `node-api-zig` | How version 6 stores, merges, syncs and checks data |

The edits folder, the first page file and the LtHash top hash are this proposal's own design choices. They were not in the prototype that produced the figures.
