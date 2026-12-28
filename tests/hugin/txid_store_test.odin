package hugin_tests

// The txid store (hugin/txid_store.odin): what it gives back is what was
// put in, for the block it was put in for and no other; damage is noticed
// and never served; and an index answers the same with it, without it,
// and with it damaged.

import "core:fmt"
import "core:log"
import "core:os"
import "core:testing"
import "core:thread"

import hugin "../../hugin"

@(private = "file")
store_ids :: proc(n: int, seed: u8, allocator := context.temp_allocator) -> [][32]u8 {
	ids := make([][32]u8, n, allocator)
	for &id, i in ids {
		for &b, j in id {b = u8(i * 7 + j * 13) ~ seed ~ u8(i >> 8)}
	}
	return ids
}

@(test)
test_txid_store_round_trip_and_damage :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "hugin_txids_*", context.allocator)
	testing.expect_value(t, derr, nil)
	defer {
		os.remove_all(dir)
		delete(dir)
	}

	// Nothing there: reading is not an error, there is just no store.
	none, nerr := hugin.txid_store_open(dir, false)
	testing.expect_value(t, nerr, nil)
	testing.expect(t, none == nil, "a store that does not exist must open as nil for reading")
	_, nok := hugin.txid_store_get(none, 0, {}, 0)
	testing.expect(t, !nok, "a nil store stores nothing")

	// Sizes around the group boundary; heights out of order, with a gap.
	sizes := [?]int{1, 2, 63, 64, 65, 127, 128, 129, 1000}
	heights := [?]u32{5, 0, 3, 9, 1, 12, 7, 2, 30}
	hashes: [len(sizes)][32]u8
	for &h, i in hashes {
		for &b, j in h {b = u8(i * 31 + j + 1)}
	}
	{
		w, werr := hugin.txid_store_open(dir, true)
		testing.expect_value(t, werr, nil)
		if werr != nil {return}
		defer hugin.txid_store_close(w)
		for n, i in sizes {
			testing.expect_value(t, hugin.txid_store_put(w, heights[i], hashes[i], store_ids(n, u8(i))), nil)
		}
		testing.expect_value(t, hugin.txid_store_sync(w), nil)
	}

	r, rerr := hugin.txid_store_open(dir, false)
	testing.expect_value(t, rerr, nil)
	if rerr != nil || r == nil {return}
	defer hugin.txid_store_close(r)

	for n, i in sizes {
		want := store_ids(n, u8(i))
		count, ok := hugin.txid_store_count(r, heights[i], hashes[i])
		testing.expectf(t, ok && count == n, "height %d: count %d ok %v, want %d", heights[i], count, ok, n)
		got := make([][32]u8, n, context.temp_allocator)
		testing.expectf(t, hugin.txid_store_block(r, heights[i], hashes[i], got), "height %d: block read failed", heights[i])
		for id, k in want {
			one, gok := hugin.txid_store_get(r, heights[i], hashes[i], u32(k))
			if !gok || one != id || got[k] != id {
				testing.expectf(t, false, "height %d txnum %d: wrong txid (single ok %v)", heights[i], k, gok)
				break
			}
		}
		_, past := hugin.txid_store_get(r, heights[i], hashes[i], u32(n))
		testing.expectf(t, !past, "height %d: a txnum past the end was answered", heights[i])
	}

	// Heights never written: inside a gap, and past the end of the index.
	for h in ([]u32{4, 6, 8, 31, 1_000_000}) {
		_, ok := hugin.txid_store_count(r, h, hashes[0])
		testing.expectf(t, !ok, "height %d was never written but is reported stored", h)
	}
	// Another block at a stored height (a reorg): not this record's block.
	other := hashes[0]
	other[0] ~= 0xFF
	_, wrong_block := hugin.txid_store_get(r, heights[0], other, 0)
	testing.expect(t, !wrong_block, "a record was served for a different block at its height")
	// Same first bytes, different block: the index record matches, the
	// group checksum (bound to the whole hash) must not.
	near := hashes[8]
	near[31] ~= 0x01
	near_err_ok: bool
	{
		context.logger = log.nil_logger() // the store reports the mismatch by design
		_, near_err_ok = hugin.txid_store_get(r, heights[8], near, 0)
	}
	testing.expect(t, !near_err_ok, "a group was served for a block with a different hash")

	// Damage: flip one bit in the middle of the 1000-txid record. Lookups
	// in the damaged group must fail; the rest of the record still reads.
	dat_path := fmt.tprintf("%s/%s", dir, hugin.TXID_DAT_NAME)
	data, ferr := os.read_entire_file(dat_path, context.temp_allocator)
	testing.expect_value(t, ferr, nil)
	want := store_ids(1000, 8)
	needle := want[500]
	pos := -1
	for i in 0 ..< len(data) - 32 {
		if data[i] == needle[0] && string(data[i:i + 32]) == string(needle[:]) {
			pos = i
			break
		}
	}
	testing.expect(t, pos > 0, "the stored txid was not found in txids.dat")
	if pos > 0 {
		data[pos + 5] ~= 0x10
		testing.expect_value(t, os.write_entire_file(dat_path, data), nil)
		d, oerr := hugin.txid_store_open(dir, false)
		testing.expect_value(t, oerr, nil)
		if d != nil {
			defer hugin.txid_store_close(d)
			damaged_ok, block_ok, clean_ok: bool
			{
				context.logger = log.nil_logger() // reported at error level by design
				_, damaged_ok = hugin.txid_store_get(d, heights[8], hashes[8], 500)
				all := make([][32]u8, 1000, context.temp_allocator)
				block_ok = hugin.txid_store_block(d, heights[8], hashes[8], all)
				_, clean_ok = hugin.txid_store_get(d, heights[8], hashes[8], 10)
			}
			testing.expect(t, !damaged_ok, "a txid from a damaged group was served")
			testing.expect(t, !block_ok, "a block with a damaged group was served whole")
			testing.expect(t, clean_ok, "an undamaged group of the same record must still read")
		}
	}

	// A file from a later version is refused outright.
	idx_path := fmt.tprintf("%s/%s", dir, hugin.TXID_IDX_NAME)
	idata, ierr := os.read_entire_file(idx_path, context.temp_allocator)
	testing.expect_value(t, ierr, nil)
	if len(idata) > 12 {
		idata[8] = 2
		testing.expect_value(t, os.write_entire_file(idx_path, idata), nil)
		f, verr := hugin.txid_store_open(dir, false)
		testing.expectf(t, f == nil && verr != nil, "a store with an unknown version must not open (store %p, error %v)", f, verr)
	}
}

// An index built and caught up writes the store for exactly the blocks of
// its main body, and answers the same whether the store is there, absent
// or damaged.
@(test)
test_txid_store_is_written_and_only_trusted_when_sound :: proc(t: ^testing.T) {
	w: Catchup_World
	world_init(t, &w, 1) // horizon 1, promote_batch 1
	defer world_destroy(&w)

	COIN :: u64(100_000_000)
	sbufA, sbufB: [22]byte
	script_a := bb_script(0xE1, sbufA[:])
	script_b := bb_script(0xE2, sbufB[:])
	sh_a := hugin.scripthash(script_a)

	// Six blocks; block 2 has several transactions.
	h0, cb0_id := world_coinbase(t, &w, {}, script_a, 1)
	h1, cb1_id := world_coinbase(t, &w, h0, script_a, 2)
	cb2, _ := bb_tx(nil, {{50 * COIN, script_a}}, 3)
	append(&w.tx_raws, cb2)
	s1, s1_id := bb_tx({{prev = {cb0_id, 0}}}, {{20 * COIN, script_a}, {29 * COIN, script_b}})
	append(&w.tx_raws, s1)
	s2, s2_id := bb_tx({{prev = {cb1_id, 0}}}, {{49 * COIN, script_a}})
	append(&w.tx_raws, s2)
	blk2, h2 := bb_block(h1, {cb2, s1, s2}, 3)
	append(&w.blocks, blk2)
	world_flush(t, &w)
	testing.expect_value(t, hugin.build_index(w.cfg), nil)
	testing.expect_value(t, hugin.catchup_run(w.cfg), nil)
	h3, _ := world_coinbase(t, &w, h2, script_b, 4)
	h4, _ := world_coinbase(t, &w, h3, script_b, 5)
	_, _ = world_coinbase(t, &w, h4, script_b, 6)
	world_flush(t, &w)
	testing.expect_value(t, hugin.catchup_run(w.cfg), nil)

	Seen :: struct {
		rows:   []hugin.Resolved_History_Entry,
		pos:    u32,
		branch: [][32]u8,
		height: u32,
	}
	look :: proc(t: ^testing.T, cfg: hugin.Config, sh: [32]u8, txid: [32]u8) -> (s: Seen, stored: int, tier_from: u32) {
		idx, oerr := hugin.index_open(cfg)
		testing.expect_value(t, oerr, nil)
		if oerr != nil {return}
		defer hugin.index_close(idx)
		err: hugin.Error
		s.rows, err = hugin.query_history_resolved(idx, sh, 0, -1, context.temp_allocator)
		testing.expect_value(t, err, nil)
		found: bool
		s.height, s.pos, s.branch, found, err = hugin.query_merkle(idx, txid, context.temp_allocator)
		testing.expect_value(t, err, nil)
		testing.expect(t, found, "the transaction was not found")
		tier_from = max(u32)
		if idx.recent != nil && len(idx.recent.blocks) > 0 {
			tier_from = idx.recent.blocks[0].height
		}
		for h in 0 ..< len(idx.chain) {
			if _, ok := hugin.txid_store_count(idx.txids, u32(h), idx.chain[h].hash); ok {
				stored += 1
				testing.expectf(t, u32(h) < tier_from, "height %d is in the recent tier but has a stored record", h)
			}
		}
		return
	}
	same :: proc(t: ^testing.T, what: string, a, b: Seen) {
		testing.expectf(t, len(a.rows) == len(b.rows), "%s: %d history rows, then %d", what, len(a.rows), len(b.rows))
		if len(a.rows) == len(b.rows) {
			for r, i in a.rows {
				testing.expectf(t, r == b.rows[i], "%s: history row %d differs", what, i)
			}
		}
		testing.expectf(t, a.height == b.height && a.pos == b.pos && len(a.branch) == len(b.branch), "%s: merkle proof differs", what)
		if len(a.branch) == len(b.branch) {
			for n, i in a.branch {
				testing.expectf(t, n == b.branch[i], "%s: merkle branch node %d differs", what, i)
			}
		}
	}

	with_store, stored, tier_from := look(t, w.cfg, sh_a, s2_id)
	testing.expectf(t, tier_from != max(u32) && tier_from >= 3, "the fixture should have promoted block 2 (tier starts at %d)", tier_from)
	testing.expect_value(t, stored, int(tier_from))
	testing.expect_value(t, with_store.height, u32(2))
	testing.expect_value(t, with_store.pos, u32(2))
	// A's history names s1 and s2 by the ids they were built with.
	names_s1, names_s2 := false, false
	for r in with_store.rows {
		names_s1 ||= r.txid == s1_id
		names_s2 ||= r.txid == s2_id
	}
	testing.expect(t, names_s1 && names_s2, "the history does not name the transactions in block 2")

	dat_path := fmt.tprintf("%s/%s", w.index_dir, hugin.TXID_DAT_NAME)
	idx_path := fmt.tprintf("%s/%s", w.index_dir, hugin.TXID_IDX_NAME)
	dat, derr := os.read_entire_file(dat_path, context.temp_allocator)
	testing.expect_value(t, derr, nil)
	idxf, ierr := os.read_entire_file(idx_path, context.temp_allocator)
	testing.expect_value(t, ierr, nil)

	// Every txid in the file replaced by a wrong one, checksums left as
	// they were: nothing of it may be believed.
	{
		bad := make([]byte, len(dat), context.temp_allocator)
		copy(bad, dat)
		for i in 16 ..< len(bad) {bad[i] ~= 0x5A}
		testing.expect_value(t, os.write_entire_file(dat_path, bad), nil)
		damaged: Seen
		n: int
		{
			context.logger = log.nil_logger() // the damage is reported at error level by design
			damaged, n, _ = look(t, w.cfg, sh_a, s2_id)
		}
		_ = n
		same(t, "with every stored txid damaged", with_store, damaged)
	}

	// No store at all: an index from before it existed.
	testing.expect_value(t, os.remove(dat_path), nil)
	testing.expect_value(t, os.remove(idx_path), nil)
	without, none_stored, _ := look(t, w.cfg, sh_a, s2_id)
	testing.expect_value(t, none_stored, 0)
	same(t, "without a store", with_store, without)

	// Put back intact, it is used again.
	testing.expect_value(t, os.write_entire_file(dat_path, dat), nil)
	testing.expect_value(t, os.write_entire_file(idx_path, idxf), nil)
	again, restored, _ := look(t, w.cfg, sh_a, s2_id)
	testing.expect_value(t, restored, stored)
	same(t, "with the store restored", with_store, again)

	// txids = off: nothing is written by a build or by promotion.
	off: Catchup_World
	world_init(t, &off, 1)
	defer world_destroy(&off)
	off.cfg.txids_off = true
	g0, _ := world_coinbase(t, &off, {}, script_a, 1)
	g1, _ := world_coinbase(t, &off, g0, script_a, 2)
	world_flush(t, &off)
	testing.expect_value(t, hugin.build_index(off.cfg), nil)
	testing.expect_value(t, hugin.catchup_run(off.cfg), nil)
	g2, _ := world_coinbase(t, &off, g1, script_a, 3)
	_, _ = world_coinbase(t, &off, g2, script_a, 4)
	world_flush(t, &off)
	testing.expect_value(t, hugin.catchup_run(off.cfg), nil)
	testing.expect(t, !os.exists(fmt.tprintf("%s/%s", off.index_dir, hugin.TXID_DAT_NAME)), "txids = off still wrote txids.dat")
	expect_balance(t, off.cfg, sh_a, i64(4 * 50 * COIN))
}

// Proofs read from the store fold to the block's merkle root for every
// position, at sizes around every boundary of the grouping, and are
// refused when what is stored does not lead to the root asked for.
@(test)
test_txid_store_proofs :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "hugin_txproof_*", context.allocator)
	testing.expect_value(t, derr, nil)
	defer {
		os.remove_all(dir)
		delete(dir)
	}
	// The plain way: every level of the tree, last node paired with itself.
	reference_root :: proc(ids: [][32]u8) -> [32]u8 {
		level := make([][32]u8, len(ids), context.temp_allocator)
		copy(level, ids)
		n := len(level)
		for n > 1 {
			for i in 0 ..< (n + 1) / 2 {
				buf: [64]byte
				copy(buf[0:32], level[2 * i][:])
				copy(buf[32:64], level[min(2 * i + 1, n - 1)][:])
				level[i] = hugin.sha256d(buf[:])
			}
			n = (n + 1) / 2
		}
		return level[0]
	}
	fold :: proc(id: [32]u8, pos: u32, branch: [][32]u8) -> [32]u8 {
		acc, p := id, pos
		for &sib in branch {
			buf: [64]byte
			if p & 1 == 1 {
				copy(buf[0:32], sib[:])
				copy(buf[32:64], acc[:])
			} else {
				copy(buf[0:32], acc[:])
				copy(buf[32:64], sib[:])
			}
			acc = hugin.sha256d(buf[:])
			p >>= 1
		}
		return acc
	}

	sizes := [?]int{1, 2, 3, 5, 31, 63, 64, 65, 66, 100, 127, 128, 129, 130, 191, 192, 193, 1000, 4096, 4097, 4161}
	hash: [32]u8
	for &b, j in hash {b = u8(j * 3 + 1)}
	w, werr := hugin.txid_store_open(dir, true)
	testing.expect_value(t, werr, nil)
	if werr != nil {return}
	for n, i in sizes {
		testing.expect_value(t, hugin.txid_store_put(w, u32(i), hash, store_ids(n, u8(i))), nil)
	}
	hugin.txid_store_close(w)

	r, rerr := hugin.txid_store_open(dir, false)
	testing.expect_value(t, rerr, nil)
	if rerr != nil || r == nil {return}
	defer hugin.txid_store_close(r)
	for n, i in sizes {
		ids := store_ids(n, u8(i))
		root := reference_root(ids)
		step := 1 if n <= 200 else 37
		for p := 0; p < n; p += step {
			pos, branch, ok := hugin.txid_store_proof(r, u32(i), hash, root, ids[p], context.temp_allocator)
			if !ok || int(pos) != p || fold(ids[p], pos, branch) != root {
				testing.expectf(t, false, "%d txids, position %d: proof ok %v, position %d, folds to root %v", n, p, ok, pos, ok && fold(ids[p], pos, branch) == root)
				break
			}
		}
		// The last position, whatever the step.
		pos, branch, ok := hugin.txid_store_proof(r, u32(i), hash, root, ids[n - 1], context.temp_allocator)
		testing.expectf(t, ok && int(pos) == n - 1 && fold(ids[n - 1], pos, branch) == root, "%d txids: proof of the last transaction", n)

		// Not in the block; and a root the record does not lead to.
		absent: [32]u8 = 0xEE
		_, _, in_block := hugin.txid_store_proof(r, u32(i), hash, root, absent, context.temp_allocator)
		testing.expectf(t, !in_block, "%d txids: a proof was given for a txid that is not in the block", n)
		wrong_root := root
		wrong_root[7] ~= 1
		refused: bool
		{
			context.logger = log.nil_logger() // reported at error level by design
			_, _, refused = hugin.txid_store_proof(r, u32(i), hash, wrong_root, ids[0], context.temp_allocator)
		}
		testing.expectf(t, !refused, "%d txids: a proof was given that does not lead to the header's root", n)
	}
}

// Two writers that know nothing of each other — two opens of the store,
// as a daemon promoting blocks and a backfill are — never write over one
// another: every record of both reads back whole.
@(test)
test_txid_store_two_writers :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "hugin_txtwo_*", context.allocator)
	testing.expect_value(t, derr, nil)
	defer {
		os.remove_all(dir)
		delete(dir)
	}
	PER :: 400
	Writer :: struct {
		store: ^hugin.Txid_Store,
		which: int,
		err:   hugin.Error,
	}
	two_ids :: proc(h: int, buf: [][32]u8) -> [][32]u8 {
		n := 1 + (h * 37) % len(buf)
		for &id, i in buf[:n] {
			for &b, j in id {b = u8(i * 5 + j * 11 + h * 3) ~ u8(h >> 8)}
		}
		return buf[:n]
	}
	two_hash :: proc(h: int) -> (hash: [32]u8) {
		for &b, j in hash {b = u8(h + j * 17) ~ u8(h >> 8)}
		return
	}
	writers: [2]Writer
	threads: [2]^thread.Thread
	for &w, i in writers {
		store, oerr := hugin.txid_store_open(dir, true)
		testing.expect_value(t, oerr, nil)
		if oerr != nil {return}
		w.store = store
		w.which = i
	}
	for &w, i in writers {
		threads[i] = thread.create(proc(th: ^thread.Thread) {
			w := (^Writer)(th.data)
			buf: [150][32]u8
			for k in 0 ..< PER {
				h := k * 2 + w.which
				if err := hugin.txid_store_put(w.store, u32(h), two_hash(h), two_ids(h, buf[:])); err != nil {
					w.err = err
					return
				}
			}
		})
		threads[i].init_context = context
		threads[i].data = &w
		thread.start(threads[i])
	}
	for th in threads {
		thread.join(th)
		thread.destroy(th)
	}
	for &w in writers {
		testing.expect_value(t, w.err, nil)
		hugin.txid_store_close(w.store)
	}

	r, rerr := hugin.txid_store_open(dir, false)
	testing.expect_value(t, rerr, nil)
	if rerr != nil || r == nil {return}
	defer hugin.txid_store_close(r)
	bad := 0
	{
		context.logger = log.nil_logger() // damage would be reported at error level
		buf, got: [150][32]u8
		for h in 0 ..< PER * 2 {
			want := two_ids(h, buf[:])
			count, ok := hugin.txid_store_count(r, u32(h), two_hash(h))
			if !ok || count != len(want) || !hugin.txid_store_block(r, u32(h), two_hash(h), got[:count]) {
				bad += 1
				continue
			}
			for id, i in want {
				if got[i] != id {
					bad += 1
					break
				}
			}
		}
	}
	testing.expectf(t, bad == 0, "%d of %d records did not read back", bad, PER * 2)
}

// An index built without the store gets one from a backfill: a record for
// every main-body block and none for a block still in the recent tier,
// answers unchanged, and a second run with nothing left to do.
@(test)
test_txid_backfill :: proc(t: ^testing.T) {
	w: Catchup_World
	world_init(t, &w, 1) // horizon 1, promote_batch 1
	defer world_destroy(&w)
	w.cfg.txids_off = true

	COIN :: u64(100_000_000)
	sbufA, sbufB: [22]byte
	script_a := bb_script(0xE1, sbufA[:])
	script_b := bb_script(0xE2, sbufB[:])
	sh_a := hugin.scripthash(script_a)

	h0, cb0_id := world_coinbase(t, &w, {}, script_a, 1)
	h1, cb1_id := world_coinbase(t, &w, h0, script_a, 2)
	cb2, _ := bb_tx(nil, {{50 * COIN, script_a}}, 3)
	append(&w.tx_raws, cb2)
	s1, _ := bb_tx({{prev = {cb0_id, 0}}}, {{20 * COIN, script_a}, {29 * COIN, script_b}})
	append(&w.tx_raws, s1)
	s2, s2_id := bb_tx({{prev = {cb1_id, 0}}}, {{49 * COIN, script_a}})
	append(&w.tx_raws, s2)
	blk2, h2 := bb_block(h1, {cb2, s1, s2}, 3)
	append(&w.blocks, blk2)
	world_flush(t, &w)
	testing.expect_value(t, hugin.build_index(w.cfg), nil)
	testing.expect_value(t, hugin.catchup_run(w.cfg), nil)
	h3, _ := world_coinbase(t, &w, h2, script_b, 4)
	h4, _ := world_coinbase(t, &w, h3, script_b, 5)
	_, _ = world_coinbase(t, &w, h4, script_b, 6)
	world_flush(t, &w)
	testing.expect_value(t, hugin.catchup_run(w.cfg), nil)

	Seen :: struct {
		rows:      []hugin.Resolved_History_Entry,
		pos:       u32,
		branch:    [][32]u8,
		stored:    int,
		tier_from: u32,
	}
	look :: proc(t: ^testing.T, cfg: hugin.Config, sh: [32]u8, txid: [32]u8) -> (s: Seen) {
		idx, oerr := hugin.index_open(cfg)
		testing.expect_value(t, oerr, nil)
		if oerr != nil {return}
		defer hugin.index_close(idx)
		err: hugin.Error
		found: bool
		s.rows, err = hugin.query_history_resolved(idx, sh, 0, -1, context.temp_allocator)
		testing.expect_value(t, err, nil)
		_, s.pos, s.branch, found, err = hugin.query_merkle(idx, txid, context.temp_allocator)
		testing.expect_value(t, err, nil)
		testing.expect(t, found, "the transaction was not found")
		s.tier_from = max(u32)
		if idx.recent != nil && len(idx.recent.blocks) > 0 {
			s.tier_from = idx.recent.blocks[0].height
		}
		for h in 0 ..< len(idx.chain) {
			if _, ok := hugin.txid_store_count(idx.txids, u32(h), idx.chain[h].hash); ok {
				s.stored += 1
				testing.expectf(t, u32(h) < s.tier_from, "height %d is in the recent tier but has a stored record", h)
			}
		}
		return
	}

	before := look(t, w.cfg, sh_a, s2_id)
	testing.expect_value(t, before.stored, 0)
	testing.expectf(t, before.tier_from != max(u32) && before.tier_from >= 3, "the fixture should have promoted block 2 (tier starts at %d)", before.tier_from)

	one := w.cfg
	one.workers = 1 // a lone worker must do all of it
	stats, berr := hugin.txid_backfill_run(one)
	testing.expect_value(t, berr, nil)
	testing.expect_value(t, stats.stored, int(before.tier_from))
	testing.expect_value(t, stats.present, 0)
	testing.expect_value(t, stats.failed, 0)

	after := look(t, w.cfg, sh_a, s2_id)
	testing.expect_value(t, after.stored, int(before.tier_from))
	testing.expect_value(t, after.pos, before.pos)
	testing.expect_value(t, len(after.rows), len(before.rows))
	if len(after.rows) == len(before.rows) {
		for r, i in after.rows {
			testing.expectf(t, r == before.rows[i], "history row %d differs after the backfill", i)
		}
	}
	testing.expect_value(t, len(after.branch), len(before.branch))
	if len(after.branch) == len(before.branch) {
		for n, i in after.branch {
			testing.expectf(t, n == before.branch[i], "merkle branch node %d differs after the backfill", i)
		}
	}

	again, aerr := hugin.txid_backfill_run(w.cfg)
	testing.expect_value(t, aerr, nil)
	testing.expect_value(t, again.stored, 0)
	testing.expect_value(t, again.present, int(before.tier_from))

	// A stopped run does nothing and says what is left.
	stop := true
	os.remove(fmt.tprintf("%s/%s", w.index_dir, hugin.TXID_DAT_NAME))
	os.remove(fmt.tprintf("%s/%s", w.index_dir, hugin.TXID_IDX_NAME))
	stopped, serr := hugin.txid_backfill_run(w.cfg, &stop)
	testing.expect_value(t, serr, nil)
	testing.expect_value(t, stopped.stored, 0)
	testing.expect_value(t, stopped.pending, int(before.tier_from))
}
