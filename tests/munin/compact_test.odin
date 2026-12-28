package munin_tests

import "core:bytes"
import "core:fmt"
import "core:slice"
import "core:os"
import "core:strings"
import "core:testing"

import munin "../../munin"

count_run_files :: proc(dir: string) -> int {
	entries, err := os.read_directory_by_path(dir, -1, context.temp_allocator)
	if err != nil {return -1}
	n := 0
	for e in entries {
		if strings.has_suffix(e.name, ".run") {n += 1}
	}
	return n
}

@(test)
test_compact_bucket :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "munin_compact_*", context.allocator)
	testing.expect_value(t, derr, nil)
	defer {os.remove_all(dir); delete(dir)}
	dbdir := fmt.aprintf("%s/db", dir)
	defer delete(dbdir)

	all := gen_db_keys(3000, {9})
	defer {
		for k in all {delete(k)}
		delete(all)
	}
	// Three generations, interleaved thirds.
	gens: [3][dynamic][]byte
	defer for &g in gens {delete(g)}
	for k, i in all {
		append(&gens[i % 3], k)
	}

	db, err := munin.db_create(dbdir, TEST_CFG)
	testing.expect_value(t, err, nil)
	if err != nil {return}
	defer munin.db_close(db)

	for &g in gens {
		ingest_all(t, db, g[:])
		testing.expect_value(t, munin.db_commit(db), nil)
	}
	testing.expect_value(t, munin.db_bucket_run_count(db, 9), 3)
	testing.expect_value(t, count_run_files(dbdir), 3)

	// Open an iterator BEFORE compaction: it pins the old runs and must
	// keep reading correct data afterwards.
	pinned := munin.iter_make(db)
	testing.expect_value(t, munin.iter_seek(pinned, []byte{}), nil)
	// Consume a few entries now; the rest after compaction.
	for _ in 0 ..< 10 {
		testing.expect(t, munin.iter_valid(pinned))
		testing.expect_value(t, munin.iter_next(pinned), nil)
	}

	testing.expect_value(t, munin.db_compact_bucket(db, 9), nil)
	testing.expect_value(t, munin.db_bucket_run_count(db, 9), 1)

	// Old files must still exist while pinned (3 old + 1 new).
	testing.expect_value(t, count_run_files(dbdir), 4)

	// The pinned iterator keeps walking the old runs to the end.
	count := 10
	for munin.iter_valid(pinned) {
		count += 1
		testing.expect_value(t, munin.iter_next(pinned), nil)
	}
	testing.expect_value(t, count, len(all))
	munin.iter_close(pinned)
	free(pinned)

	// Releasing the iterator deletes the retired files.
	testing.expect_value(t, count_run_files(dbdir), 1)

	// Fresh reads see everything.
	verify_db(t, db, all)

	// Reopen from disk: manifest must reflect the compacted state.
	munin.db_close(db)
	db2, oerr := munin.db_open(dbdir)
	testing.expect_value(t, oerr, nil)
	if oerr != nil {return}
	testing.expect_value(t, munin.db_bucket_run_count(db2, 9), 1)
	verify_db(t, db2, all)
	munin.db_close(db2)
	// Re-close guard for the deferred close above.
	db = nil
}

@(test)
test_compact_single_run_noop :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "munin_compact_*", context.allocator)
	testing.expect_value(t, derr, nil)
	defer {os.remove_all(dir); delete(dir)}
	dbdir := fmt.aprintf("%s/db", dir)
	defer delete(dbdir)

	keys := gen_db_keys(200, {4})
	defer {
		for k in keys {delete(k)}
		delete(keys)
	}

	db, err := munin.db_create(dbdir, TEST_CFG)
	testing.expect_value(t, err, nil)
	if err != nil {return}
	defer munin.db_close(db)

	ingest_all(t, db, keys)
	testing.expect_value(t, munin.db_commit(db), nil)
	testing.expect_value(t, munin.db_compact_bucket(db, 4), nil)
	testing.expect_value(t, munin.db_bucket_run_count(db, 4), 1)
	verify_db(t, db, keys)

	// Compacting an untouched bucket is also a no-op.
	testing.expect_value(t, munin.db_compact_bucket(db, 200), nil)
}

// A manifest write that fails mid-compaction must roll back cleanly. It
// used to free the dropped records' keys BEFORE the write and then restore
// those same records, so the retry encoded freed memory into the manifest
// and freed the keys a second time (the tracking allocator reports the bad
// frees and fails this test).
@(test)
test_compact_manifest_write_failure_rolls_back :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "munin_compact_fail_*", context.allocator)
	testing.expect_value(t, derr, nil)
	defer {os.remove_all(dir); delete(dir)}
	dbdir := fmt.aprintf("%s/db", dir)
	defer delete(dbdir)

	all := gen_db_keys(1500, {9})
	defer {
		for k in all {delete(k)}
		delete(all)
	}
	gens: [3][dynamic][]byte
	defer for &g in gens {delete(g)}
	for k, i in all {
		append(&gens[i % 3], k)
	}

	db, err := munin.db_create(dbdir, TEST_CFG)
	testing.expect_value(t, err, nil)
	if err != nil {return}
	defer munin.db_close(db)
	for &g in gens {
		ingest_all(t, db, g[:])
		testing.expect_value(t, munin.db_commit(db), nil)
	}

	// A directory where the tmp manifest goes makes the write fail.
	blocker := fmt.aprintf("%s/MANIFEST.tmp", dbdir)
	defer delete(blocker)
	testing.expect_value(t, os.make_directory(blocker), nil)
	cerr := munin.db_compact_bucket(db, 9)
	testing.expect(t, cerr != nil, "compaction must report the failed manifest write")
	testing.expect_value(t, munin.db_bucket_run_count(db, 9), 3)
	verify_db(t, db, all)

	// With the obstacle gone the same handle compacts normally.
	testing.expect_value(t, os.remove(blocker), nil)
	testing.expect_value(t, munin.db_compact_bucket(db, 9), nil)
	testing.expect_value(t, munin.db_bucket_run_count(db, 9), 1)
	verify_db(t, db, all)
}

// keep_retired_files: compaction leaves its inputs on disk so a second,
// read-only handle that still lists them keeps working; the owner's next
// open removes them.
@(test)
test_compact_keeps_retired_files_for_other_readers :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "munin_compact_keep_*", context.allocator)
	testing.expect_value(t, derr, nil)
	defer {os.remove_all(dir); delete(dir)}
	dbdir := fmt.aprintf("%s/db", dir)
	defer delete(dbdir)

	all := gen_db_keys(1500, {9})
	defer {
		for k in all {delete(k)}
		delete(all)
	}
	gens: [3][dynamic][]byte
	defer for &g in gens {delete(g)}
	for k, i in all {
		append(&gens[i % 3], k)
	}

	db, err := munin.db_create(dbdir, TEST_CFG)
	testing.expect_value(t, err, nil)
	if err != nil {return}
	for &g in gens {
		ingest_all(t, db, g[:])
		testing.expect_value(t, munin.db_commit(db), nil)
	}

	// A reader opened before the compaction; it has touched nothing yet,
	// so every run is still unopened.
	reader, rerr := munin.db_open(dbdir, context.allocator, true)
	testing.expect_value(t, rerr, nil)
	if rerr != nil {return}

	db.keep_retired_files = true
	testing.expect_value(t, munin.db_compact_bucket(db, 9), nil)
	testing.expect_value(t, count_run_files(dbdir), 4) // 3 retired + 1 merged
	verify_db(t, reader, all) // old generation, files still there
	verify_db(t, db, all)
	munin.db_close(reader)
	munin.db_close(db)

	owner, oerr := munin.db_open(dbdir)
	testing.expect_value(t, oerr, nil)
	if oerr != nil {return}
	defer munin.db_close(owner)
	testing.expect_value(t, count_run_files(dbdir), 1)
	verify_db(t, owner, all)
}

// Staged compaction: any number of buckets merged, one manifest rewrite.
// Until db_compact_commit the directory must be exactly what the manifest
// on disk describes — another handle opening it, or this process dying,
// sees the old runs, all present. Afterwards the merged runs are the
// database and the old files are gone.
@(test)
test_compact_staged_publishes_once :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "munin_compact_*", context.allocator)
	testing.expect_value(t, derr, nil)
	defer {os.remove_all(dir); delete(dir)}
	dbdir := fmt.aprintf("%s/db", dir)
	defer delete(dbdir)

	all := gen_db_keys(4000, {9, 40, 200})
	defer {
		for k in all {delete(k)}
		delete(all)
	}
	gens: [3][dynamic][]byte
	defer for &g in gens {delete(g)}
	for k, i in all {
		append(&gens[i % 3], k)
	}

	db, err := munin.db_create(dbdir, TEST_CFG)
	testing.expect_value(t, err, nil)
	if err != nil {return}
	defer if db != nil {munin.db_close(db)}
	for &g in gens {
		ingest_all(t, db, g[:])
		testing.expect_value(t, munin.db_commit(db), nil)
	}
	testing.expect_value(t, count_run_files(dbdir), 9)

	manifest_path := fmt.aprintf("%s/MANIFEST", dbdir)
	defer delete(manifest_path)
	before, berr := os.read_entire_file(manifest_path, context.allocator)
	testing.expect_value(t, berr, nil)
	defer delete(before)

	for b in ([]u32{9, 40, 200}) {
		testing.expect_value(t, munin.db_compact_bucket(db, b, true), nil)
		testing.expect_value(t, munin.db_bucket_run_count(db, b), 1)
	}
	testing.expect_value(t, munin.db_compact_staged(db), 3)
	// This handle already reads the merged runs.
	verify_db(t, db, all)

	// Nothing published: manifest byte-identical, every old file present.
	staged, serr := os.read_entire_file(manifest_path, context.allocator)
	testing.expect_value(t, serr, nil)
	testing.expect(t, string(staged) == string(before), "staging must not touch the manifest")
	delete(staged)
	testing.expect_value(t, count_run_files(dbdir), 12)
	{
		other, oerr := munin.db_open(dbdir, context.allocator, true)
		testing.expect_value(t, oerr, nil)
		if oerr == nil {
			testing.expect_value(t, munin.db_bucket_run_count(other, 9), 3)
			verify_db(t, other, all)
			munin.db_close(other)
		}
	}

	// A bucket merged again before any publish: the first merged run must
	// never reach the manifest.
	extra := gen_db_keys(50, {9})
	defer {
		for k in extra {delete(k)}
		delete(extra)
	}
	fresh := make([dynamic][]byte)
	defer delete(fresh)
	have := make(map[string]struct {})
	defer delete(have)
	for k in all {have[string(k)] = {}}
	for k in extra {
		if string(k) not_in have {append(&fresh, k)}
	}
	ingest_all(t, db, fresh[:])
	testing.expect_value(t, munin.db_commit(db), nil)
	testing.expect_value(t, munin.db_bucket_run_count(db, 9), 2)
	testing.expect_value(t, munin.db_compact_bucket(db, 9, true), nil)
	testing.expect_value(t, munin.db_bucket_run_count(db, 9), 1)

	testing.expect_value(t, munin.db_compact_commit(db), nil)
	testing.expect_value(t, munin.db_compact_staged(db), 0)
	testing.expect_value(t, count_run_files(dbdir), 3)
	// verify_db compares a full scan, so it needs every key, in order.
	merged := make([dynamic][]byte)
	defer delete(merged)
	append(&merged, ..all)
	append(&merged, ..fresh[:])
	slice.sort_by(merged[:], proc(a, b: []byte) -> bool {return bytes.compare(a, b) < 0})
	verify_db(t, db, merged[:])

	munin.db_close(db)
	db = nil
	db2, oerr := munin.db_open(dbdir)
	testing.expect_value(t, oerr, nil)
	if oerr != nil {return}
	defer munin.db_close(db2)
	for b in ([]u32{9, 40, 200}) {
		testing.expect_value(t, munin.db_bucket_run_count(db2, b), 1)
	}
	testing.expect_value(t, munin.db_run_count(db2), 3)
	verify_db(t, db2, merged[:])
}

// Staged merges that are never published cost nothing: the next open sees
// the old runs, intact, and clears away the merged files.
@(test)
test_compact_staged_abandoned_is_harmless :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "munin_compact_*", context.allocator)
	testing.expect_value(t, derr, nil)
	defer {os.remove_all(dir); delete(dir)}
	dbdir := fmt.aprintf("%s/db", dir)
	defer delete(dbdir)

	all := gen_db_keys(2000, {9})
	defer {
		for k in all {delete(k)}
		delete(all)
	}
	gens: [3][dynamic][]byte
	defer for &g in gens {delete(g)}
	for k, i in all {
		append(&gens[i % 3], k)
	}
	db, err := munin.db_create(dbdir, TEST_CFG)
	testing.expect_value(t, err, nil)
	if err != nil {return}
	for &g in gens {
		ingest_all(t, db, g[:])
		testing.expect_value(t, munin.db_commit(db), nil)
	}
	testing.expect_value(t, munin.db_compact_bucket(db, 9, true), nil)
	testing.expect_value(t, count_run_files(dbdir), 4)
	munin.db_close(db) // no db_compact_commit

	db2, oerr := munin.db_open(dbdir)
	testing.expect_value(t, oerr, nil)
	if oerr != nil {return}
	defer munin.db_close(db2)
	testing.expect_value(t, munin.db_bucket_run_count(db2, 9), 3)
	testing.expect_value(t, count_run_files(dbdir), 3)
	verify_db(t, db2, all)
}
