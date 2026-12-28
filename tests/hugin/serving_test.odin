package hugin_tests

// The pieces the serving path leans on for speed, each checked against the
// slow way of getting the same answer: merged tier appends against a full
// sort, tier lookups through the prefix directory, merkle branches read
// off a block's cached entry, and address summaries carried across new
// blocks and a reorg.

import "core:bytes"
import "core:fmt"
import "core:math/rand"
import "core:os"
import "core:testing"

import hugin "../../hugin"

@(test)
test_rows_merge_in_matches_full_sort :: proc(t: ^testing.T) {
	ROW :: 16
	KEY :: 6
	rand.reset(0x5eed)
	merged := make([dynamic]byte)
	all := make([dynamic]byte)
	scratch := make([dynamic]byte)
	defer {delete(merged); delete(all); delete(scratch)}

	serial := u32(0)
	for batch in 0 ..< 40 {
		n := 1 + int(rand.uint32() % 300) if batch % 7 != 0 else 0
		add := make([]byte, n * ROW)
		defer delete(add)
		for r in 0 ..< n {
			row := add[r * ROW:(r + 1) * ROW]
			// Few distinct keys, so equal keys meet both within a batch
			// and across batches; the value records arrival order.
			for k in 0 ..< KEY {row[k] = u8(rand.uint32() % 3)}
			serial += 1
			row[KEY] = u8(serial >> 24)
			row[KEY + 1] = u8(serial >> 16)
			row[KEY + 2] = u8(serial >> 8)
			row[KEY + 3] = u8(serial)
		}
		hugin.rows_merge_in(&merged, add, ROW, KEY, &scratch)
		append(&all, ..add)
	}

	want := make([]byte, len(all))
	tmp := make([]byte, len(all))
	defer {delete(want); delete(tmp)}
	copy(want, all[:])
	hugin.radix_sort_rows(want, ROW, KEY, tmp)
	testing.expect_value(t, len(merged), len(want))
	testing.expect(t, bytes.equal(merged[:], want), "merging block by block must give exactly what one stable sort of every row gives")
}

@(test)
test_recent_lookups_through_directory :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "hugin_rowdir_*", context.allocator)
	testing.expect_value(t, derr, nil)
	if derr != nil {return}
	defer {os.remove_all(dir); delete(dir)}

	rt, oerr := hugin.recent_open(dir)
	testing.expect_value(t, oerr, nil)
	if oerr != nil {return}
	defer hugin.recent_close(rt)

	rand.reset(0xd1c7)
	BLOCKS :: 12
	TXS :: 500
	txids := make([dynamic][32]u8)
	defer delete(txids)
	for b in 0 ..< BLOCKS {
		t_rows := make([]byte, TXS * hugin.TXLOC_ROW_SIZE)
		defer delete(t_rows)
		for i in 0 ..< TXS {
			id: [32]u8
			for &x in id {x = u8(rand.uint32())}
			// Crowd some prefixes and leave most empty, both of which the
			// directory has to get right.
			if i % 3 == 0 {id[0] = 0xAB; id[1] = u8(i % 2)}
			append(&txids, id)
			hugin.txloc_row_encode(t_rows[i * hugin.TXLOC_ROW_SIZE:], id, u16(b), u32(i), 100, u32(b))
		}
		hash: [32]u8
		hash[0] = u8(b + 1)
		testing.expect_value(t, hugin.recent_append_block(rt, u32(b), hash, nil, t_rows, nil), nil)
	}

	check :: proc(t: ^testing.T, rt: ^hugin.Recent_Tier, txids: [][32]u8, what: string) {
		for id, n in txids {
			loc, found := hugin.recent_lookup_txloc(rt, id)
			if !found || loc.offset != u32(n % 500) || loc.height != u32(n / 500) {
				testing.expectf(t, false, "%s: transaction %d not found where it was put (found=%v)", what, n, found)
				return
			}
		}
		for _ in 0 ..< 2000 {
			id: [32]u8
			for &x in id {x = u8(rand.uint32())}
			if _, found := hugin.recent_lookup_txloc(rt, id); found {
				testing.expectf(t, false, "%s: found a transaction that was never added", what)
				return
			}
		}
	}
	check(t, rt, txids[:], "appended tier")

	snap, cerr := hugin.recent_clone(rt)
	testing.expect_value(t, cerr, nil)
	if cerr == nil {
		check(t, snap, txids[:], "cloned tier")
		hugin.recent_close(snap)
	}

	// What a fresh open of the log builds must agree with what the
	// appends built in memory.
	fresh, ferr := hugin.recent_open(dir, context.allocator, true)
	testing.expect_value(t, ferr, nil)
	if ferr == nil {
		testing.expect(t, bytes.equal(fresh.txloc[:], rt.txloc[:]), "replaying the log and merging appends must give the same rows")
		check(t, fresh, txids[:], "reopened tier")
		hugin.recent_close(fresh)
	}
}

// Every transaction of blocks of awkward sizes gets a branch that folds to
// the header's merkle root — sizes below, at and above the level from
// which the cached entry stores nodes instead of recomputing them.
@(test)
test_merkle_branches_from_block_entry :: proc(t: ^testing.T) {
	for n_txs in ([]int{1, 2, 3, 5, 16, 17, 31, 33, 100}) {
		w: Catchup_World
		world_init(t, &w, 2)
		defer world_destroy(&w)
		sbuf: [22]byte
		script := bb_script(0x41, sbuf[:])

		// Height 0 funds one output per later transaction.
		outs := make([]BB_Output, max(n_txs - 1, 1))
		defer delete(outs)
		for &o in outs {o = {1000, script}}
		cb0, cb0_id := bb_tx(nil, outs, 1)
		append(&w.tx_raws, cb0)
		blk0, h0 := bb_block({}, {cb0}, 1)
		append(&w.blocks, blk0)

		txs := make([dynamic][]byte)
		ids := make([dynamic][32]u8)
		defer {delete(txs); delete(ids)}
		cb1, cb1_id := bb_tx(nil, {{5000, script}}, 2)
		append(&w.tx_raws, cb1)
		append(&txs, cb1)
		append(&ids, cb1_id)
		for i in 0 ..< n_txs - 1 {
			raw, id := bb_tx({{prev = {cb0_id, u32(i)}}}, {{900, script}})
			append(&w.tx_raws, raw)
			append(&txs, raw)
			append(&ids, id)
		}
		blk1, _ := bb_block(h0, txs[:], 2)
		append(&w.blocks, blk1)
		world_flush(t, &w)
		testing.expect_value(t, hugin.build_index(w.cfg), nil)
		testing.expect_value(t, hugin.catchup_run(w.cfg), nil)

		idx, oerr := hugin.index_open(w.cfg)
		testing.expect_value(t, oerr, nil)
		if oerr != nil {continue}
		defer hugin.index_close(idx)
		hdr, hok := hugin.query_header(idx, 1)
		testing.expect(t, hok)
		if !hok {continue}
		root: [32]u8
		copy(root[:], hdr.raw[36:68])

		// Twice over: the first pass builds the block's entry, the second
		// reads it from the cache.
		for pass in 0 ..< 2 {
			for id, i in ids {
				height, pos, branch, found, merr := hugin.query_merkle(idx, id)
				defer delete(branch)
				if merr != nil || !found || height != 1 || int(pos) != i {
					testing.expectf(t, false, "%d txs, pass %d, tx %d: err=%v found=%v height=%d pos=%d", n_txs, pass, i, merr, found, height, pos)
					break
				}
				acc := id
				p := i
				for sib in branch {
					s := sib
					if p & 1 == 0 {
						acc = hugin.sha256d_parts({acc[:], s[:]})
					} else {
						acc = hugin.sha256d_parts({s[:], acc[:]})
					}
					p >>= 1
				}
				if acc != root {
					testing.expectf(t, false, "%d txs, pass %d: the branch for tx %d does not fold to the merkle root", n_txs, pass, i)
					break
				}
			}
		}
	}
}

// A summary remembered for an address must follow the chain: new blocks
// add to it, a spend shows in it, and a reorg takes back what the orphaned
// blocks had added — through a cache shared from one index generation to
// the next, as the daemon shares it.
@(test)
test_addr_summary_follows_chain_and_reorg :: proc(t: ^testing.T) {
	w: Catchup_World
	world_init(t, &w, 3)
	defer world_destroy(&w)
	COIN :: i64(100_000_000)
	sa, sg: [22]byte
	script_a := bb_script(0x51, sa[:])
	script_g := bb_script(0x52, sg[:])
	sh_a := hugin.scripthash(script_a)

	// Enough blocks paying A for its history to be worth remembering.
	N :: hugin.ADDR_SUMMARY_MIN_ENTRIES + 6
	prev: [32]u8
	first_cb: [32]u8
	tag := u32(0)
	for i in 0 ..< N {
		tag += 1
		h, cb := world_coinbase(t, &w, prev, script_a, tag)
		if i == 0 {first_cb = cb}
		prev = h
	}
	world_flush(t, &w)
	testing.expect_value(t, hugin.build_index(w.cfg), nil)
	testing.expect_value(t, hugin.catchup_run(w.cfg), nil)

	expect_state :: proc(t: ^testing.T, idx: ^hugin.Index, sh: [32]u8, balance: i64, utxos: int, what: string) {
		// Each asked twice: once computing, once from what was remembered.
		for pass in 0 ..< 2 {
			bal, berr := hugin.query_balance(idx, sh)
			testing.expectf(t, berr == nil && bal == balance, "%s (pass %d): balance %d (err %v), want %d", what, pass, bal, berr, balance)
			us, uerr := hugin.query_utxos(idx, sh)
			testing.expectf(t, uerr == nil && len(us) == utxos, "%s (pass %d): %d unspent outputs (err %v), want %d", what, pass, len(us), uerr, utxos)
			sum := i64(0)
			for u in us {sum += i64(u.amount)}
			testing.expectf(t, sum == balance, "%s (pass %d): unspent outputs sum to %d, balance is %d", what, pass, sum, balance)
			delete(us)
		}
	}

	idx1, e1 := hugin.index_open(w.cfg)
	testing.expect_value(t, e1, nil)
	if e1 != nil {return}
	expect_state(t, idx1, sh_a, i64(N) * 50 * COIN, N, "initial chain")
	sm, serr := hugin.addr_summary(idx1, sh_a)
	testing.expect_value(t, serr, nil)
	testing.expect_value(t, sm.entries, N)
	testing.expect_value(t, sm.spent_count, 0)

	// Two more blocks: one spends A's first coinbase to G, then one pays A.
	tag += 1
	cb_y, _ := bb_tx(nil, {{50 * u64(COIN), script_g}}, tag)
	append(&w.tx_raws, cb_y)
	spend, _ := bb_tx({{prev = {first_cb, 0}}}, {{49 * u64(COIN), script_g}})
	append(&w.tx_raws, spend)
	blk_y, h_y := bb_block(prev, {cb_y, spend}, tag)
	append(&w.blocks, blk_y)
	tag += 1
	world_coinbase(t, &w, h_y, script_a, tag)
	world_flush(t, &w)
	testing.expect_value(t, hugin.catchup_run(w.cfg), nil)

	idx2, e2 := hugin.index_open(w.cfg)
	testing.expect_value(t, e2, nil)
	if e2 != nil {hugin.index_close(idx1); return}
	hugin.index_adopt_txid_cache(idx2, idx1)
	hugin.index_close(idx1)
	expect_state(t, idx2, sh_a, i64(N) * 50 * COIN, N, "after a payment and a spend")

	// Reorg: both of those blocks are replaced by three heavier ones. The
	// second again pays A from its coinbase, but 7 coins instead of 50:
	// its history row has the very key the orphaned block's row had — the
	// last row the summary counted — so only the block hash tells the
	// summary that what it counted is gone. The spend is orphaned too.
	HEAVY :: u32(0x1f00ffff)
	tag += 1
	fork, _ := world_coinbase(t, &w, prev, script_g, tag, HEAVY)
	tag += 1
	cb_r, _ := bb_tx(nil, {{7 * u64(COIN), script_a}}, tag)
	append(&w.tx_raws, cb_r)
	blk_r, h_r := bb_block(fork, {cb_r}, tag, HEAVY)
	append(&w.blocks, blk_r)
	tag += 1
	world_coinbase(t, &w, h_r, script_g, tag, HEAVY)
	world_flush(t, &w)
	testing.expect_value(t, hugin.catchup_run(w.cfg), nil)

	idx3, e3 := hugin.index_open(w.cfg)
	testing.expect_value(t, e3, nil)
	if e3 != nil {hugin.index_close(idx2); return}
	hugin.index_adopt_txid_cache(idx3, idx2)
	hugin.index_close(idx2)
	expect_state(t, idx3, sh_a, i64(N) * 50 * COIN + 7 * COIN, N + 1, "after the reorg")
	sm3, serr3 := hugin.addr_summary(idx3, sh_a)
	testing.expect_value(t, serr3, nil)
	testing.expect_value(t, sm3.entries, N + 1)
	testing.expect_value(t, sm3.spent_count, 0)
	hugin.index_close(idx3)
	_ = fmt.tprintf
}
