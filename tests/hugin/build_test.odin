package hugin_tests

// End-to-end pipeline test on a synthetic chain: blocks with real spend
// graphs written into blk files, indexed with build_index, then verified
// through the Munin databases directly.

import "core:fmt"
import "core:log"
import "core:os"
import "core:testing"

import hugin "../../hugin"

// --- little serialization helpers (legacy txs only) ------------------------

bb_u32 :: proc(buf: ^[dynamic]byte, x: u32) {
	append(buf, byte(x), byte(x >> 8), byte(x >> 16), byte(x >> 24))
}

bb_u64 :: proc(buf: ^[dynamic]byte, x: u64) {
	for i in 0 ..< 8 {append(buf, byte(x >> uint(8 * i)))}
}

Outpoint :: struct {
	txid: [32]u8,
	vout: u32,
}

BB_Input :: struct {
	prev: Outpoint,
}

BB_Output :: struct {
	value:  u64,
	script: []byte,
}

// bb_tx builds a legacy transaction and returns (bytes, txid).
bb_tx :: proc(
	inputs: []BB_Input,
	outputs: []BB_Output,
	coinbase_tag: u32 = 0,
) -> (
	raw: []byte,
	txid: [32]u8,
) {
	buf := make([dynamic]byte)
	bb_u32(&buf, 2)
	if len(inputs) == 0 {
		// coinbase: one all-zero input
		append(&buf, 1)
		for _ in 0 ..< 32 {append(&buf, 0)}
		bb_u32(&buf, 0xFFFFFFFF)
		// scriptSig carries the tag so identical-looking coinbases differ
		// unless the caller wants BIP-30 twins (same tag).
		append(&buf, 5)
		append(&buf, 4, byte(coinbase_tag), byte(coinbase_tag >> 8), byte(coinbase_tag >> 16), byte(coinbase_tag >> 24))
		bb_u32(&buf, 0xFFFFFFFF)
	} else {
		append(&buf, byte(len(inputs)))
		for inp in inputs {
			inp := inp
			append(&buf, ..inp.prev.txid[:])
			bb_u32(&buf, inp.prev.vout)
			append(&buf, 2, 0xAB, 0xCD) // dummy scriptSig
			bb_u32(&buf, 0xFFFFFFFF)
		}
	}
	append(&buf, byte(len(outputs)))
	for out in outputs {
		bb_u64(&buf, out.value)
		append(&buf, byte(len(out.script)))
		append(&buf, ..out.script)
	}
	bb_u32(&buf, 0)
	raw = buf[:]
	txid = hugin.sha256d(raw)
	return
}

// bb_block frames txs into a block with a valid header. bits controls the
// claimed work, for fork-resolution tests.
bb_block :: proc(prev_hash: [32]u8, txs: [][]byte, nonce: u32, bits: u32 = 0x207fffff) -> (blk: []byte, hash: [32]u8) {
	prev_hash := prev_hash
	buf := make([dynamic]byte)
	// header
	bb_u32(&buf, 4)
	append(&buf, ..prev_hash[:])
	// Real merkle root (duplicate-last rule), so proof tests can verify
	// branches against the header.
	ids := make([dynamic][32]u8)
	defer delete(ids)
	for t in txs {
		tx, _ := hugin.tx_parse(t, false)
		append(&ids, tx.txid)
	}
	for len(ids) > 1 {
		n := 0
		i := 0
		for i < len(ids) {
			a := ids[i]
			b := ids[min(i + 1, len(ids) - 1)]
			ids[n] = hugin.sha256d_parts({a[:], b[:]})
			n += 1
			i += 2
		}
		resize(&ids, n)
	}
	append(&buf, ..ids[0][:])
	bb_u32(&buf, 0x60000000)
	bb_u32(&buf, bits)
	bb_u32(&buf, nonce)
	// txs
	append(&buf, byte(len(txs)))
	for t in txs {append(&buf, ..t)}
	blk = buf[:]
	hash = hugin.sha256d(blk[:80])
	return
}

bb_write_blkfiles :: proc(t: ^testing.T, dir: string, blocks: [][]byte, per_file: int) {
	i := 0
	file_no := 0
	for i < len(blocks) {
		buf := make([dynamic]byte)
		defer delete(buf)
		for j := 0; j < per_file && i < len(blocks); j += 1 {
			blk := blocks[i]
			append(&buf, 0xF9, 0xBE, 0xB4, 0xD9)
			n := u32(len(blk))
			append(&buf, byte(n), byte(n >> 8), byte(n >> 16), byte(n >> 24))
			append(&buf, ..blk)
			i += 1
		}
		path := fmt.tprintf("%s/blk%05d.dat", dir, file_no)
		testing.expect_value(t, os.write_entire_file(path, buf[:]), nil)
		file_no += 1
	}
}

// Simple P2WPKH-shaped script with a distinguishing payload byte.
bb_script :: proc(tag: byte, buf: []byte) -> []byte {
	buf[0] = hugin.OP_0
	buf[1] = 20
	for i in 2 ..< 22 {buf[i] = tag}
	return buf[:22]
}

Expected_Funding :: struct {
	sh:     [32]u8,
	height: u32,
	txnum:  u32,
	vout:   u32,
	amount: u64,
}

Expected_Spend :: struct {
	sh:     [32]u8,
	height: u32,
	txnum:  u32,
	vin:    u32,
	amount: u64,
}

@(test)
test_build_pipeline_end_to_end :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "hugin_build_*", context.allocator)
	testing.expect_value(t, derr, nil)
	defer {os.remove_all(dir); delete(dir)}
	datadir := fmt.aprintf("%s/blocks", dir)
	index_dir := fmt.aprintf("%s/index", dir)
	defer {delete(datadir); delete(index_dir)}
	testing.expect_value(t, os.make_directory_all(datadir), nil)

	// --- construct the chain ---------------------------------------------
	// Scripts A..E; track every expected row while building.
	sbufA, sbufB, sbufC, sbufD, sbufE: [22]byte
	script_a := bb_script(0xA1, sbufA[:])
	script_b := bb_script(0xB2, sbufB[:])
	script_c := bb_script(0xC3, sbufC[:])
	script_d := bb_script(0xD4, sbufD[:])
	script_e := bb_script(0xE5, sbufE[:])
	sh_a := hugin.scripthash(script_a)
	sh_b := hugin.scripthash(script_b)
	sh_c := hugin.scripthash(script_c)
	sh_d := hugin.scripthash(script_d)
	sh_e := hugin.scripthash(script_e)

	COIN :: u64(100_000_000)

	fundings := make([dynamic]Expected_Funding)
	spends := make([dynamic]Expected_Spend)
	spend_index := make(map[Outpoint][3]u32) // outpoint -> (height, txnum(spender), vin)
	txids := make([dynamic][32]u8)
	tx_heights := make([dynamic]u32)
	defer {delete(fundings); delete(spends); delete(spend_index); delete(txids); delete(tx_heights)}

	blocks := make([dynamic][]byte)
	tx_raws := make([dynamic][]byte)
	defer {
		for b in blocks {delete(b)}
		delete(blocks)
		for r in tx_raws {delete(r)}
		delete(tx_raws)
	}

	// Block 0: coinbase -> A (50).
	cb0, cb0_id := bb_tx(nil, {{50 * COIN, script_a}}, 100)
	append(&tx_raws, cb0)
	blk0, h0 := bb_block({}, {cb0}, 1)
	append(&blocks, blk0)
	append(&txids, cb0_id)
	append(&tx_heights, 0)
	append(&fundings, Expected_Funding{sh_a, 0, 0, 0, 50 * COIN})

	// Block 1: coinbase -> B (50); tx spends A's 50 -> C 30, D 20.
	cb1, cb1_id := bb_tx(nil, {{50 * COIN, script_b}}, 101)
	append(&tx_raws, cb1)
	tx1, tx1_id := bb_tx(
		{{prev = {cb0_id, 0}}},
		{{30 * COIN, script_c}, {20 * COIN, script_d}},
	)
	append(&tx_raws, tx1)
	blk1, h1 := bb_block(h0, {cb1, tx1}, 2)
	append(&blocks, blk1)
	append(&txids, cb1_id)
	append(&tx_heights, 1)
	append(&txids, tx1_id)
	append(&tx_heights, 1)
	append(&fundings, Expected_Funding{sh_b, 1, 0, 0, 50 * COIN})
	append(&fundings, Expected_Funding{sh_c, 1, 1, 0, 30 * COIN})
	append(&fundings, Expected_Funding{sh_d, 1, 1, 1, 20 * COIN})
	append(&spends, Expected_Spend{sh_a, 1, 1, 0, 50 * COIN})
	spend_index[{cb0_id, 0}] = {1, 1, 0}

	// Block 2: coinbase -> E; tx2 spends C's 30 and D's 20 -> E 45.
	cb2, cb2_id := bb_tx(nil, {{50 * COIN, script_e}}, 102)
	append(&tx_raws, cb2)
	tx2, tx2_id := bb_tx(
		{{prev = {tx1_id, 0}}, {prev = {tx1_id, 1}}},
		{{45 * COIN, script_e}},
	)
	append(&tx_raws, tx2)
	blk2, h2 := bb_block(h1, {cb2, tx2}, 3)
	append(&blocks, blk2)
	append(&txids, cb2_id)
	append(&tx_heights, 2)
	append(&txids, tx2_id)
	append(&tx_heights, 2)
	append(&fundings, Expected_Funding{sh_e, 2, 0, 0, 50 * COIN})
	append(&fundings, Expected_Funding{sh_e, 2, 1, 0, 45 * COIN})
	append(&spends, Expected_Spend{sh_c, 2, 1, 0, 30 * COIN})
	append(&spends, Expected_Spend{sh_d, 2, 1, 1, 20 * COIN})
	spend_index[{tx1_id, 0}] = {2, 1, 0}
	spend_index[{tx1_id, 1}] = {2, 1, 1}

	// Block 3: an orphan that must NOT be indexed (forks off block 1,
	// lighter than the main chain).
	cb_orph, _ := bb_tx(nil, {{50 * COIN, script_a}}, 999)
	append(&tx_raws, cb_orph)
	blk_orph, _ := bb_block(h1, {cb_orph}, 99)
	append(&blocks, blk_orph)

	// Block 4 (main, height 3): empty besides coinbase -> A.
	cb3, cb3_id := bb_tx(nil, {{50 * COIN, script_a}}, 103)
	append(&tx_raws, cb3)
	blk3, _ := bb_block(h2, {cb3}, 4)
	append(&blocks, blk3)
	append(&txids, cb3_id)
	append(&tx_heights, 3)
	append(&fundings, Expected_Funding{sh_a, 3, 0, 0, 50 * COIN})

	// Two blocks per file: exercises multi-file parallel scatter.
	bb_write_blkfiles(t, datadir, blocks[:], 2)

	// --- build + catch-up -------------------------------------------------
	// The bulk build stops the immutable main body at tip - horizon;
	// catch-up indexes the top blocks into the recent tier. With
	// horizon = 2 and tip = 3, heights 0-1 are in Munin and 2-3 in the
	// tier — the verification below reads through the query layer, which
	// merges both.
	cfg := hugin.Config {
		datadir     = datadir,
		index_dir   = index_dir,
		network     = .Mainnet,
		bucket_bits = 4,
		workers     = 3,
		horizon     = 2,
	}
	testing.expect_value(t, hugin.build_index(cfg), nil)
	testing.expect_value(t, hugin.catchup_run(cfg), nil)

	// --- verify headers store --------------------------------------------
	chain, cerr := hugin.headers_store_read(index_dir)
	testing.expect_value(t, cerr, nil)
	defer delete(chain)
	testing.expect_value(t, len(chain), 4) // orphan excluded

	idx, oerr := hugin.index_open(cfg)
	testing.expect_value(t, oerr, nil)
	if oerr != nil {return}
	defer hugin.index_close(idx)

	// --- verify history ---------------------------------------------------
	// Every expected row, exact amounts, chronological order per script.
	for sh in ([][32]u8{sh_a, sh_b, sh_c, sh_d, sh_e}) {
		want := make([dynamic]hugin.History_Entry)
		defer delete(want)
		// Expected rows in key order: (height, txnum, direction, io).
		for f in fundings {
			if f.sh == sh {
				append(&want, hugin.History_Entry{f.height, f.txnum, hugin.DIRECTION_FUNDING, f.vout, f.amount})
			}
		}
		for s in spends {
			if s.sh == sh {
				append(&want, hugin.History_Entry{s.height, s.txnum, hugin.DIRECTION_SPEND, s.vin, s.amount})
			}
		}
		// Sort expected by (height, txnum, direction, io_index).
		for i in 1 ..< len(want) {
			for j := i; j > 0; j -= 1 {
				a, b := want[j - 1], want[j]
				before := a.height < b.height ||
					(a.height == b.height &&
							(a.txnum < b.txnum ||
									(a.txnum == b.txnum &&
											(a.direction < b.direction ||
													(a.direction == b.direction && a.io_index < b.io_index)))))
				if before {break}
				want[j - 1], want[j] = want[j], want[j - 1]
			}
		}

		got, herr := hugin.query_history(idx, sh)
		testing.expect_value(t, herr, nil)
		defer delete(got)
		testing.expect_value(t, len(got), len(want))
		if len(got) == len(want) {
			for w, i in want {
				testing.expect_value(t, got[i], w)
			}
		}
	}

	// Balance checks: A: 50+50-50=50, E: 95.
	check_balance := proc(t: ^testing.T, idx: ^hugin.Index, sh: [32]u8, want: i64) {
		bal, err := hugin.query_balance(idx, sh)
		testing.expect_value(t, err, nil)
		testing.expect_value(t, bal, want)
	}
	check_balance(t, idx, sh_a, i64(50 * COIN))
	check_balance(t, idx, sh_b, i64(50 * COIN))
	check_balance(t, idx, sh_c, 0)
	check_balance(t, idx, sh_d, 0)
	check_balance(t, idx, sh_e, i64(95 * COIN))

	// --- verify tx retrieval ----------------------------------------------
	for txid, i in txids {
		raw, height, found, terr := hugin.query_tx(idx, txid)
		testing.expect_value(t, terr, nil)
		testing.expectf(t, found, "tx %d missing", i)
		if !found {continue}
		testing.expect_value(t, height, tx_heights[i])
		testing.expect_value(t, hugin.sha256d(raw), txid)
	}

	// --- verify spends ----------------------------------------------------
	for op, want in spend_index {
		spend, found, serr := hugin.query_outpoint(idx, op.txid, op.vout)
		testing.expect_value(t, serr, nil)
		testing.expect(t, found, "spends row missing")
		if !found {continue}
		testing.expect_value(t, spend.height, want[0])
		testing.expect_value(t, spend.vin, want[2])
	}

	// An unspent outpoint must not be present.
	_, found, _ := hugin.query_outpoint(idx, cb3_id, 0)
	testing.expect(t, !found, "unspent outpoint must have no spends row")
}

// Build failure: a block spending an outpoint that never existed must fail
// the build with Unknown_Outpoint, never index silently.
@(test)
test_build_unknown_outpoint_fails :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "hugin_badbuild_*", context.allocator)
	testing.expect_value(t, derr, nil)
	defer {os.remove_all(dir); delete(dir)}
	datadir := fmt.aprintf("%s/blocks", dir)
	index_dir := fmt.aprintf("%s/index", dir)
	defer {delete(datadir); delete(index_dir)}
	testing.expect_value(t, os.make_directory_all(datadir), nil)

	sbuf: [22]byte
	script := bb_script(0x77, sbuf[:])

	COIN :: u64(100_000_000)
	blocks := make([dynamic][]byte)
	tx_raws := make([dynamic][]byte)
	defer {
		for b in blocks {delete(b)}
		delete(blocks)
		for r in tx_raws {delete(r)}
		delete(tx_raws)
	}

	cb0, _ := bb_tx(nil, {{50 * COIN, script}}, 1)
	append(&tx_raws, cb0)
	blk0, h0 := bb_block({}, {cb0}, 1)
	append(&blocks, blk0)

	bogus: [32]u8
	bogus[0] = 0xEE
	cb1, _ := bb_tx(nil, {{50 * COIN, script}}, 2)
	append(&tx_raws, cb1)
	bad, _ := bb_tx({{prev = {bogus, 0}}}, {{1 * COIN, script}})
	append(&tx_raws, bad)
	blk1, h1 := bb_block(h0, {cb1, bad}, 2)
	append(&blocks, blk1)

	// Two more blocks so the bad one falls inside the main body with
	// horizon = 1, exercising the bulk join's failure path.
	cb2, _ := bb_tx(nil, {{50 * COIN, script}}, 3)
	append(&tx_raws, cb2)
	blk2, h2 := bb_block(h1, {cb2}, 3)
	append(&blocks, blk2)
	cb3, _ := bb_tx(nil, {{50 * COIN, script}}, 4)
	append(&tx_raws, cb3)
	blk3, _ := bb_block(h2, {cb3}, 4)
	append(&blocks, blk3)

	bb_write_blkfiles(t, datadir, blocks[:], 10)

	cfg := hugin.Config {
		datadir     = datadir,
		index_dir   = index_dir,
		network     = .Mainnet,
		bucket_bits = 4,
		workers     = 2,
		horizon     = 1,
	}
	// The library logs the unknown outpoint at error level by design; the
	// test runner treats error logs as failures, so run the build under a
	// nil logger. The returned error carries the verdict.
	err: hugin.Error
	{
		context.logger = log.nil_logger()
		err = hugin.build_index(cfg)
	}
	testing.expect_value(t, err, hugin.Error(hugin.Corruption.Unknown_Outpoint))
}

@(test)
test_build_status_roundtrip :: proc(t: ^testing.T) {
	hugin.build_status_set("phase 9: testing")
	buf: [160]byte
	testing.expect_value(t, hugin.build_status_get(buf[:]), "phase 9: testing")
	hugin.build_status_set("")
	buf2: [160]byte
	testing.expect_value(t, len(hugin.build_status_get(buf2[:])), 0)
}

// The build must size its thread pools from memory, not the core count.
//
// A phase-3 worker holds a whole bucket plus an equal-sized sort buffer, so
// peak memory is workers x 2 x largest_bucket — known before the phase
// starts, because the scatter counted the rows. Sizing from cores instead
// is how a 24-core box with 32 GB and a busy bitcoind gets OOM-killed 40
// minutes into a build, with nothing in hrafnar's own log to explain it.
@(test)
test_build_worker_count_respects_memory :: proc(t: ^testing.T) {
	MB :: 1024 * 1024

	// The model: one worker draws the largest bucket, the rest draw the
	// mean, each doubled for its sort buffer, with a 1.25x margin.
	//   peak = 2*largest + (workers-1) * 2*mean
	//
	// The numbers below are the real ones measured on a full chain: a
	// 3765 MB history bucket (74.5M rows from a single scripthash) against
	// a ~95 MB mean. Charging every worker the maximum — which is what the
	// first version did — made this look like it needed 15 GB per worker
	// and refused the build.
	LARGEST :: 3765 * MB
	MEAN :: 95 * MB

	// 32 GB budget: 2*3765*1.25 = 9412 MB for the big one, leaving
	// ~23 GB at 237 MB each.
	big := hugin.Config {
		memory_budget = 32768,
	}
	got := hugin.workers_for_memory_for_test(big, 64, LARGEST, MEAN, "phase 3")
	testing.expectf(t, got > 60 && got <= 64, "32 GB with a 3765 MB outlier gave %d workers, want most of 64", got)

	// The old model charged every worker 2*LARGEST*safety ~ 9.4 GB, so it
	// would have allowed 3 here. Anything that low means the skew is being
	// applied to every worker again.
	testing.expectf(t, got > 10, "%d workers suggests the largest bucket is being charged to every worker", got)

	// Tight budget: the outlier alone dominates, so few workers fit.
	tight := hugin.Config {
		memory_budget = 12000,
	}
	few := hugin.workers_for_memory_for_test(tight, 64, LARGEST, MEAN, "phase 3")
	testing.expectf(t, few >= 1 && few < 20, "12 GB with a 3765 MB outlier gave %d workers", few)

	// Not even the largest bucket fits: clamp to one and warn. Never 0 —
	// a thread pool of zero workers is not a safe outcome, and v0.23.2
	// shipped exactly that.
	{
		ctx := context
		ctx.logger = log.nil_logger()
		context = ctx
		impossible := hugin.Config {
			memory_budget = 256,
		}
		testing.expect_value(t, hugin.workers_for_memory_for_test(impossible, 32, LARGEST, MEAN, "phase 3"), 1)
	}

	// Plenty of room: the caller's request is honoured, not inflated.
	roomy := hugin.Config {
		memory_budget = 64 * 1024,
	}
	testing.expect_value(t, hugin.workers_for_memory_for_test(roomy, 8, 16 * MB, 16 * MB, "phase 3"), 8)

	// Unknown sizes must not collapse the pool.
	testing.expect_value(t, hugin.workers_for_memory_for_test(big, 12, 0, 0, "phase 3"), 12)
}

// Phase 1 obeys the memory budget too: buffers shrink first, workers are
// cut only when the smallest buffers do not fit, and there is always one.
@(test)
test_phase1_memory_plan :: proc(t: ^testing.T) {
	MB :: 1 << 20
	PER_FULL :: 48 * MB + 3 * 2 * 64 * MB // one worker at full-size buffers
	w_roomy, b_roomy, w_mid, b_mid, w_tight, b_tight, w_none, b_none: int
	{
		// Muted: the plan logs what it decided. Assertions stay outside —
		// the test runner reports failures through the logger.
		ctx := context
		ctx.logger = log.nil_logger()
		context = ctx
		w_roomy, b_roomy = hugin.p1_plan_for_test(hugin.Config{memory_budget = 64 * 1024}, 16)
		w_mid, b_mid = hugin.p1_plan_for_test(hugin.Config{memory_budget = 4096}, 16)
		w_tight, b_tight = hugin.p1_plan_for_test(hugin.Config{memory_budget = 512}, 64)
		w_none, b_none = hugin.p1_plan_for_test(hugin.Config{memory_budget = 16}, 64)
	}

	// Room for everything: nothing changes.
	testing.expect_value(t, w_roomy, 16)
	testing.expect_value(t, b_roomy, 64 * MB)

	// 4 GB for 16 workers (full size would be ~6.9 GB): every worker
	// stays, with smaller buffers, and the plan fits the budget.
	testing.expect(t, 16 * PER_FULL > 4096 * MB, "the case must not fit at full size")
	testing.expect_value(t, w_mid, 16)
	testing.expectf(t, b_mid >= 8 * MB && b_mid < 64 * MB, "buffer %d MB", b_mid / MB)
	testing.expect(t, w_mid * (48 * MB + 6 * b_mid) <= 4096 * MB, "the plan must fit the budget")

	// 512 MB for 64 workers: smallest buffers, fewer workers, still fits.
	testing.expect_value(t, b_tight, 8 * MB)
	testing.expectf(t, w_tight >= 1 && w_tight < 64, "%d workers", w_tight)
	testing.expect(t, w_tight * (48 * MB + 6 * b_tight) <= 512 * MB, "the plan must fit the budget")

	// Nothing fits: one worker, never zero.
	testing.expect_value(t, w_none, 1)
	testing.expect_value(t, b_none, 8 * MB)
}

// A coinbase that repeats an earlier coinbase's txid (possible before
// BIP-30; two such pairs are in Bitcoin's chain and in every chain forked
// from it) overwrites the earlier outputs. Only the later one is money:
// the address holds one reward, not two, and spending it leaves nothing.
@(private = "file")
duplicate_coinbase_case :: proc(t: ^testing.T, compact: bool) {
	w: Catchup_World
	world_init(t, &w, 2)
	defer world_destroy(&w)
	w.cfg.compact = compact

	COIN :: u64(100_000_000)
	sbufA, sbufB, sbufC: [22]byte
	script_twin := bb_script(0x9A, sbufA[:])
	script_other := bb_script(0x9B, sbufB[:])
	script_dest := bb_script(0x9C, sbufC[:])
	sh_twin := hugin.scripthash(script_twin)
	sh_dest := hugin.scripthash(script_dest)

	h0, _ := world_coinbase(t, &w, {}, script_other, 1)
	h1, twin_a := world_coinbase(t, &w, h0, script_twin, 77)
	h2, _ := world_coinbase(t, &w, h1, script_other, 3)
	h3, twin_b := world_coinbase(t, &w, h2, script_twin, 77) // same bytes, same txid
	testing.expect(t, twin_a == twin_b, "fixture: the two coinbases must share a txid")
	h4, _ := world_coinbase(t, &w, h3, script_other, 5)
	h5, _ := world_coinbase(t, &w, h4, script_other, 6)
	h6, _ := world_coinbase(t, &w, h5, script_other, 7)
	world_flush(t, &w)
	// Horizon 2: the bulk build's main body covers heights 0..4, both twins.
	testing.expect_value(t, hugin.build_index(w.cfg), nil)
	testing.expect_value(t, hugin.catchup_run(w.cfg), nil)

	expect_balance(t, w.cfg, sh_twin, i64(50 * COIN)) // one reward, not two
	{
		idx, oerr := hugin.index_open(w.cfg)
		testing.expect_value(t, oerr, nil)
		if oerr == nil {
			_, height, found, terr := hugin.query_tx(idx, twin_a)
			testing.expect_value(t, terr, nil)
			testing.expect(t, found, "the duplicated coinbase must be locatable")
			testing.expect_value(t, height, u32(3)) // the later one
			hugin.index_close(idx)
		}
	}

	// Spend it: nothing may be left behind on the address.
	cb7, _ := bb_tx(nil, {{50 * COIN, script_other}}, 8)
	append(&w.tx_raws, cb7)
	spend, _ := bb_tx({{prev = {twin_a, 0}}}, {{50 * COIN, script_dest}})
	append(&w.tx_raws, spend)
	blk7, _ := bb_block(h6, {cb7, spend}, 8)
	append(&w.blocks, blk7)
	world_flush(t, &w)
	testing.expect_value(t, hugin.catchup_run(w.cfg), nil)
	expect_balance(t, w.cfg, sh_twin, 0)
	expect_balance(t, w.cfg, sh_dest, i64(50 * COIN))
}

@(test)
test_duplicate_coinbase_counts_once :: proc(t: ^testing.T) {
	duplicate_coinbase_case(t, false)
}

@(test)
test_duplicate_coinbase_counts_once_compact :: proc(t: ^testing.T) {
	duplicate_coinbase_case(t, true)
}

// One bad block among many files: the build reports THAT failure — not
// the "cancelled" of the tasks that stopped because of it — and whichever
// worker reached it, the answer is the same.
@(test)
test_build_reports_the_failure_not_the_cancellations :: proc(t: ^testing.T) {
	w: Catchup_World
	world_init(t, &w, 2)
	defer world_destroy(&w)
	w.cfg.workers = 4

	sbufA: [22]byte
	script_a := bb_script(0x5E, sbufA[:])
	prev: [32]u8
	N :: 60
	for i in 0 ..< N {
		prev, _ = world_coinbase(t, &w, prev, script_a, u32(i + 1))
	}
	// Damage one transaction in the middle of the chain: the block still
	// parses, its header is untouched (so it stays on the chain), and its
	// merkle root no longer matches.
	bad := w.blocks[N / 2]
	bad[len(bad) - 10] ~= 0xFF
	bb_write_blkfiles(t, w.datadir, w.blocks[:], 1) // one block per file: N tasks

	err: hugin.Error
	{
		ctx := context
		ctx.logger = log.nil_logger() // the failure logs at error level
		context = ctx
		err = hugin.build_index(w.cfg)
	}
	testing.expect_value(t, err, hugin.Error(hugin.Corruption.Bad_Merkle_Root))
}

// FORMAT and CHAIN are replaced whole or not at all: what is read back is
// what was written, nothing is left beside it, a leftover from an
// interrupted write is neither read nor in the way, and a write that
// cannot happen leaves the existing file as it was.
@(test)
test_format_and_chain_markers_are_replaced_atomically :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "hugin_marker_*", context.allocator)
	testing.expect_value(t, derr, nil)
	defer {os.remove_all(dir); delete(dir)}

	testing.expect_value(t, hugin.format_write(dir, true), nil)
	testing.expect_value(t, hugin.format_read(dir), true)
	testing.expect_value(t, hugin.format_write(dir, false), nil)
	testing.expect_value(t, hugin.format_read(dir), false)

	// An interrupted earlier write left its temporary file behind.
	stale := fmt.tprintf("%s/%s.tmp", dir, hugin.FORMAT_FILE_NAME)
	testing.expect_value(t, os.write_entire_file(stale, "compact\n"), nil)
	testing.expect_value(t, hugin.format_read(dir), false) // not read
	testing.expect_value(t, hugin.format_write(dir, true), nil) // not in the way
	testing.expect_value(t, hugin.format_read(dir), true)
	testing.expect(t, !os.exists(stale), "the temporary file must not outlive the write")

	testing.expect_value(t, hugin.chain_id_write(dir, {0xE3, 0xE1, 0xF3, 0xE8}), nil)
	data, rerr := os.read_entire_file(fmt.tprintf("%s/%s", dir, hugin.CHAIN_FILE_NAME), context.temp_allocator)
	testing.expect_value(t, rerr, nil)
	testing.expect_value(t, string(data), "e3e1f3e8\n")

	// A write that cannot happen reports it and changes nothing.
	missing := fmt.tprintf("%s/not-there", dir)
	testing.expect(t, hugin.format_write(missing, false) != nil, "writing into a missing directory must fail")
	testing.expect_value(t, hugin.format_read(dir), true)
}
