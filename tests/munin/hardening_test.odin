package munin_tests

// Input that is well-formed enough to pass its checksum but describes
// something impossible. A checksum says the bytes are the ones that were
// written, not that they make sense; every length and offset read from
// disk must be bounded before it is used. Each case here used to end in a
// panic or an attempt to allocate most of the address space.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

import munin "../../munin"

@(private = "file")
put_u32 :: proc(buf: ^[dynamic]byte, x: u32) {
	append(buf, byte(x), byte(x >> 8), byte(x >> 16), byte(x >> 24))
}

@(private = "file")
put_u64_at :: proc(buf: []byte, x: u64) {
	for i in 0 ..< 8 {buf[i] = byte(x >> uint(8 * i))}
}

@(test)
test_block_rejects_impossible_entry_lengths :: proc(t: ^testing.T) {
	// One entry whose "shared prefix" length is 2^63: as a signed int it
	// is negative and slipped past the check.
	{
		payload := make([dynamic]byte)
		defer delete(payload)
		munin.uvarint_append(&payload, 1 << 63) // shared
		munin.uvarint_append(&payload, 1) // unshared
		append(&payload, 'k')
		put_u32(&payload, 0) // restart[0]
		put_u32(&payload, 1) // restart count

		b: munin.Block
		testing.expect_value(t, munin.block_init(&b, payload[:], true), nil)
		it: munin.Block_Iter
		munin.block_iter_init(&it, &b)
		defer munin.block_iter_destroy(&it)
		munin.block_iter_seek_first(&it)
		testing.expect(t, !it.valid, "an impossible entry must not be valid")
		testing.expect_value(t, it.err, munin.Error(munin.Corruption.Bad_Block))
	}
	// A restart offset pointing past the entries.
	{
		payload := make([dynamic]byte)
		defer delete(payload)
		munin.uvarint_append(&payload, 0)
		munin.uvarint_append(&payload, 1)
		append(&payload, 'k')
		put_u32(&payload, 100_000)
		put_u32(&payload, 1)

		b: munin.Block
		testing.expect_value(t, munin.block_init(&b, payload[:], true), nil)
		it: munin.Block_Iter
		munin.block_iter_init(&it, &b)
		defer munin.block_iter_destroy(&it)
		munin.block_iter_seek(&it, []byte{'a'})
		testing.expect(t, !it.valid, "a restart outside the block must not be valid")
		testing.expect_value(t, it.err, munin.Error(munin.Corruption.Bad_Block))
	}
}

// A footer whose index range wraps around 2^64 passed the bounds check
// (offset + length came out small) and the reader then tried to allocate
// the "length".
@(test)
test_run_rejects_footer_ranges_that_wrap :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "munin_hard_*", context.allocator)
	testing.expect_value(t, derr, nil)
	defer {os.remove_all(dir); delete(dir)}
	path := fmt.aprintf("%s/r.run", dir)
	defer delete(path)

	w: munin.Run_Writer
	testing.expect_value(
		t,
		munin.run_writer_begin(&w, path, {block_size = 512, restart_interval = 8, key_only = true}),
		nil,
	)
	for i in 0 ..< 100 {
		k := [4]byte{1, byte(i >> 8), byte(i), 7}
		testing.expect_value(t, munin.run_writer_add(&w, k[:], nil), nil)
	}
	_, ferr := munin.run_writer_finish(&w)
	testing.expect_value(t, ferr, nil)
	munin.run_writer_destroy(&w)

	good, rerr := os.read_entire_file(path, context.allocator)
	testing.expect_value(t, rerr, nil)
	defer delete(good)

	patch :: proc(t: ^testing.T, path: string, good: []byte, index_offset, index_length: u64) -> munin.Error {
		data := make([]byte, len(good))
		defer delete(data)
		copy(data, good)
		footer := data[len(data) - munin.RUN_FOOTER_SIZE:]
		put_u64_at(footer[16:], index_offset)
		put_u64_at(footer[24:], index_length)
		crc := munin.crc32c(footer[:56])
		footer[56], footer[57], footer[58], footer[59] = byte(crc), byte(crc >> 8), byte(crc >> 16), byte(crc >> 24)
		testing.expect_value(t, os.write_entire_file(path, data), nil)
		r, err := munin.run_open(path)
		if err == nil {
			err = munin.run_ensure_loaded(r)
			munin.run_close(r)
		}
		return err
	}

	testing.expect_value(t, patch(t, path, good, 10, max(u64) - 12), munin.Error(munin.Corruption.Truncated))
	testing.expect_value(t, patch(t, path, good, max(u64) - 3, 40), munin.Error(munin.Corruption.Truncated))
	testing.expect_value(t, patch(t, path, good, u64(len(good)), 1), munin.Error(munin.Corruption.Truncated))
}

// A key longer than the manifest can record must be refused when it is
// added — written, the manifest would hold a truncated length and the
// database would never open again. And an ingest that added nothing must
// not leave an empty run file (and its open handle) behind.
@(test)
test_ingest_refuses_oversized_key_and_cleans_up_empty :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "munin_hard_*", context.allocator)
	testing.expect_value(t, derr, nil)
	defer {os.remove_all(dir); delete(dir)}
	dbdir := fmt.aprintf("%s/db", dir)
	defer delete(dbdir)

	run_files :: proc(dir: string) -> int {
		entries, err := os.read_directory_by_path(dir, -1, context.temp_allocator)
		if err != nil {return -1}
		n := 0
		for e in entries {
			if strings.has_suffix(e.name, ".run") {n += 1}
		}
		return n
	}

	db, err := munin.db_create(dbdir, TEST_CFG)
	testing.expect_value(t, err, nil)
	if err != nil {return}
	defer munin.db_close(db)

	big := make([]byte, munin.MAX_KEY_LEN + 1)
	defer delete(big)
	big[0] = 9
	ing, berr := munin.ingest_begin(db, 9)
	testing.expect_value(t, berr, nil)
	testing.expect_value(t, munin.ingest_add(ing, big, big[:1]), munin.Error(munin.Usage_Error.Key_Too_Long))
	// At the limit it is accepted.
	testing.expect_value(t, munin.ingest_add(ing, big[:munin.MAX_KEY_LEN], big[:1]), nil)
	munin.ingest_abort(ing)
	testing.expect_value(t, run_files(dbdir), 0)

	empty, eerr := munin.ingest_begin(db, 9)
	testing.expect_value(t, eerr, nil)
	_, ferr := munin.ingest_finish(empty)
	testing.expect(t, ferr != nil, "finishing an ingest with no entries must fail")
	testing.expect_value(t, run_files(dbdir), 0)

	// The bucket is free again and the database still commits and reopens.
	ok_ing, oerr := munin.ingest_begin(db, 9)
	testing.expect_value(t, oerr, nil)
	testing.expect_value(t, munin.ingest_add(ing = ok_ing, key = []byte{9, 1, 2, 3, 4}, value = []byte{1}), nil)
	_, ferr2 := munin.ingest_finish(ok_ing)
	testing.expect_value(t, ferr2, nil)
	testing.expect_value(t, munin.db_commit(db), nil)

	bad := TEST_CFG
	bad.filter_prefix_len = munin.MAX_KEY_LEN + 1
	testing.expect_value(t, munin.config_validate(bad), munin.Error(munin.Usage_Error.Bad_Config))
}

// A commit whose manifest rename succeeded but whose directory sync failed
// is published: every reader sees it. The handle must agree with the disk
// (it used to roll back and carry on from a manifest that no longer
// existed), and a merge published that way must not delete the runs it
// replaced — if the rename is lost in a crash, the old manifest returns
// and names them.
@(test)
test_commit_published_but_not_durable :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "munin_hard_*", context.allocator)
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
	for g in 0 ..< 2 {
		ingest_all(t, db, gens[g][:])
		testing.expect_value(t, munin.db_commit(db), nil)
	}

	// An ingest commit.
	db.debug_fail_dir_sync = true
	ingest_all(t, db, gens[2][:])
	testing.expect(t, munin.db_commit(db) != nil, "the failed directory sync must be reported")
	testing.expect_value(t, munin.db_bucket_run_count(db, 9), 3)
	verify_db(t, db, all) // this handle sees what the disk says

	// A merge.
	testing.expect(t, munin.db_compact_bucket(db, 9) != nil, "the failed directory sync must be reported")
	testing.expect_value(t, munin.db_bucket_run_count(db, 9), 1)
	verify_db(t, db, all)
	testing.expect_value(t, count_run_files(dbdir), 4) // the three replaced runs are still there
	munin.db_close(db)
	testing.expect_value(t, count_run_files(dbdir), 4)

	// The next owner finds the published state and clears the leftovers.
	db2, oerr := munin.db_open(dbdir)
	testing.expect_value(t, oerr, nil)
	if oerr != nil {return}
	defer munin.db_close(db2)
	testing.expect_value(t, munin.db_bucket_run_count(db2, 9), 1)
	testing.expect_value(t, count_run_files(dbdir), 1)
	verify_db(t, db2, all)
}

// The cache size is the opener's to choose; nothing recorded it and
// db_open had no way to be told, so every handle took the default.
@(test)
test_open_takes_cache_size :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "munin_hard_*", context.allocator)
	testing.expect_value(t, derr, nil)
	defer {os.remove_all(dir); delete(dir)}
	dbdir := fmt.aprintf("%s/db", dir)
	defer delete(dbdir)

	keys := gen_db_keys(500, {9})
	defer {
		for k in keys {delete(k)}
		delete(keys)
	}
	db, err := munin.db_create(dbdir, TEST_CFG)
	testing.expect_value(t, err, nil)
	if err != nil {return}
	ingest_all(t, db, keys)
	testing.expect_value(t, munin.db_commit(db), nil)
	munin.db_close(db)

	small, serr := munin.db_open(dbdir, context.allocator, true, 1 << 20)
	testing.expect_value(t, serr, nil)
	if serr != nil {return}
	testing.expect_value(t, small.cfg.cache_bytes, 1 << 20)
	verify_db(t, small, keys) // a small cache changes speed, never answers
	munin.db_close(small)

	dflt, oerr := munin.db_open(dbdir, context.allocator, true)
	testing.expect_value(t, oerr, nil)
	if oerr != nil {return}
	testing.expect_value(t, dflt.cfg.cache_bytes, 256 << 20)
	munin.db_close(dflt)
}

// A scan confined to a prefix skips the runs whose filter rules the prefix
// out, and returns exactly what an unfiltered scan returns for it.
@(test)
test_prefix_scan_skips_runs_by_filter :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "munin_hard_*", context.allocator)
	testing.expect_value(t, derr, nil)
	defer {os.remove_all(dir); delete(dir)}
	dbdir := fmt.aprintf("%s/db", dir)
	defer delete(dbdir)

	db, err := munin.db_create(dbdir, TEST_CFG) // filter over 4-byte prefixes
	testing.expect_value(t, err, nil)
	if err != nil {return}
	defer munin.db_close(db)

	// Eight runs in bucket 9. Run g holds 4-byte prefixes {9, g, 0, p} for
	// 200 values of p, six keys each; prefix {9, 0xEE, 0, 1} is in runs 2
	// and 5 only.
	RUNS :: 8
	key_of :: proc(a, b, c, d, e, f: byte) -> []byte {
		k := make([]byte, 6, context.temp_allocator)
		k[0], k[1], k[2], k[3], k[4], k[5] = a, b, c, d, e, f
		return k
	}
	for g in 0 ..< RUNS {
		ing, ierr := munin.ingest_begin(db, 9)
		testing.expect_value(t, ierr, nil)
		if ierr != nil {return}
		for p in 0 ..< 200 {
			for n in 0 ..< 6 {
				k := key_of(9, byte(g), 0, byte(p), byte(n), byte(g))
				testing.expect_value(t, munin.ingest_add(ing, k, k), nil)
			}
		}
		if g == 2 || g == 5 {
			for n in 0 ..< 3 {
				k := key_of(9, 0xEE, 0, 1, byte(n), byte(g))
				testing.expect_value(t, munin.ingest_add(ing, k, k), nil)
			}
		}
		_, ferr := munin.ingest_finish(ing)
		testing.expect_value(t, ferr, nil)
		testing.expect_value(t, munin.db_commit(db), nil)
	}
	testing.expect_value(t, munin.db_bucket_run_count(db, 9), RUNS)

	collect :: proc(t: ^testing.T, it: ^munin.Iter, prefix: []byte) -> [dynamic]string {
		out := make([dynamic]string, context.temp_allocator)
		testing.expect_value(t, munin.iter_seek(it, prefix), nil)
		for munin.iter_valid(it) {
			k := munin.iter_key(it)
			if !strings.has_prefix(string(k), string(prefix)) {break}
			append(&out, strings.clone(string(k), context.temp_allocator))
			if munin.iter_next(it) != nil {break}
		}
		return out
	}

	for prefix in ([][]byte{{9, 0xEE, 0, 1}, {9, 3, 0, 77}, {9, 0xDD, 0, 0}}) {
		plain := munin.iter_make_bucket(db, 9)
		narrow := munin.iter_make_bucket(db, 9, context.allocator, prefix)
		want := collect(t, plain, prefix)
		got := collect(t, narrow, prefix)
		testing.expect_value(t, len(got), len(want))
		for i in 0 ..< min(len(got), len(want)) {
			testing.expect_value(t, got[i], want[i])
		}
		testing.expectf(
			t,
			len(narrow.backends) < len(plain.backends),
			"prefix %v: %d of %d runs consulted; the filter should have ruled most out",
			prefix,
			len(narrow.backends),
			len(plain.backends),
		)
		munin.iter_close(plain)
		free(plain)
		munin.iter_close(narrow)
		free(narrow)
	}
	// The interesting case really has rows, from two runs.
	both := munin.iter_make_bucket(db, 9, context.allocator, []byte{9, 0xEE, 0, 1})
	testing.expect_value(t, len(collect(t, both, []byte{9, 0xEE, 0, 1})), 6)
	testing.expect(t, len(both.backends) >= 2, "both runs holding the prefix must be consulted")
	munin.iter_close(both)
	free(both)

	// A prefix shorter than the filter's cannot be answered by it: nothing
	// is skipped, nothing is lost.
	short := munin.iter_make_bucket(db, 9, context.allocator, []byte{9, 3})
	testing.expect_value(t, len(short.backends), RUNS)
	testing.expect_value(t, len(collect(t, short, []byte{9, 3})), 1200)
	munin.iter_close(short)
	free(short)
}
