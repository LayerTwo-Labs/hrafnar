package hugin_tests

// Compact-index tests: the same worlds as the exact suites, built with
// cfg.compact — prefix keys on disk, verification at query time. Balances
// and every lookup must come out identical to exact mode.

import "core:fmt"
import "core:log"
import "core:strings"
import "core:testing"

import hugin "../../hugin"

@(test)
test_compact_queries :: proc(t: ^testing.T) {
	w: Catchup_World
	world_init(t, &w, 2)
	defer world_destroy(&w)
	w.cfg.compact = true

	COIN :: u64(100_000_000)
	sbufA, sbufB: [22]byte
	script_a := bb_script(0xC1, sbufA[:])
	script_b := bb_script(0xC2, sbufB[:])
	sh_a := hugin.scripthash(script_a)
	sh_b := hugin.scripthash(script_b)

	// Block 0: coinbase -> A. Blocks 1-3: more coinbases, and a spend of
	// A's first output to B in block 3 (resolved during catch-up, through
	// the compact txloc path).
	h0, cb0_id := world_coinbase(t, &w, {}, script_a, 1)
	h1, _ := world_coinbase(t, &w, h0, script_a, 2)
	h2, _ := world_coinbase(t, &w, h1, script_a, 3)

	cb3, _ := bb_tx(nil, {{50 * COIN, script_a}}, 4)
	append(&w.tx_raws, cb3)
	spend, spend_id := bb_tx({{prev = {cb0_id, 0}}}, {{49 * COIN, script_b}})
	append(&w.tx_raws, spend)
	blk3, _ := bb_block(h2, {cb3, spend}, 4)
	append(&w.blocks, blk3)

	world_flush(t, &w)
	testing.expect_value(t, hugin.build_index(w.cfg), nil)
	testing.expect_value(t, hugin.catchup_run(w.cfg), nil)

	// Wrong-mode open must refuse. (The refusal logs an error by design;
	// silence it so the runner doesn't count it as a test failure.)
	// The runner reports failures through the logger, so nothing may be
	// asserted while it is muted: collect inside, assert outside.
	wrong_err: hugin.Error
	{
		context.logger = log.nil_logger()
		wrong := w.cfg
		wrong.compact = false
		wrong_idx, werr := hugin.index_open(wrong)
		wrong_err = werr
		if werr == nil {hugin.index_close(wrong_idx)}
	}
	testing.expect_value(t, wrong_err, hugin.Error(hugin.Usage_Error.Bad_Config))

	idx, oerr := hugin.index_open(w.cfg)
	testing.expect_value(t, oerr, nil)
	if oerr != nil {return}
	defer hugin.index_close(idx)

	// Balances: A funded 4x50, spent 50. B received 49.
	bal_a, berr := hugin.query_balance(idx, sh_a)
	testing.expect_value(t, berr, nil)
	testing.expect_value(t, bal_a, i64(3 * 50 * COIN))
	bal_b, berr2 := hugin.query_balance(idx, sh_b)
	testing.expect_value(t, berr2, nil)
	testing.expect_value(t, bal_b, i64(49 * COIN))

	// History: A has 4 fundings + 1 spend, txids and amounts exact.
	hist, herr := hugin.query_history_resolved(idx, sh_a, 0, -1, context.allocator)
	testing.expect_value(t, herr, nil)
	defer delete(hist)
	testing.expect_value(t, len(hist), 5)
	if len(hist) == 5 {
		testing.expect_value(t, hist[0].entry.height, u32(0))
		testing.expect_value(t, hist[0].entry.amount, 50 * COIN)
		testing.expect(t, hist[0].txid == cb0_id, "history[0] txid mismatch")
		last := hist[4]
		testing.expect_value(t, last.entry.direction, hugin.DIRECTION_SPEND)
		testing.expect_value(t, last.entry.amount, 50 * COIN)
		testing.expect(t, last.txid == spend_id, "spend txid mismatch")
	}

	// UTXOs: A's spent output is gone, three remain.
	utxos, uerr := hugin.query_utxos(idx, sh_a, context.allocator)
	testing.expect_value(t, uerr, nil)
	defer delete(utxos)
	testing.expect_value(t, len(utxos), 3)

	// Transaction fetch through the compact txloc scan.
	raw, height, found, terr := hugin.query_tx(idx, cb0_id)
	testing.expect_value(t, terr, nil)
	testing.expect(t, found, "cb0 must be found")
	testing.expect_value(t, height, u32(0))
	testing.expect(t, len(raw) > 0, "raw tx empty")

	// Outpoint: cb0:0 spent by the spend tx.
	sp, sfound, serr := hugin.query_outpoint(idx, cb0_id, 0)
	testing.expect_value(t, serr, nil)
	testing.expect(t, sfound, "cb0:0 must be spent")
	if sfound {
		testing.expect(t, sp.spender_txid == spend_id, "wrong spender")
	}

	// Merkle proof (self-verifying against the header root).
	_, pos, branch, mfound, merr := hugin.query_merkle(idx, spend_id)
	testing.expect_value(t, merr, nil)
	testing.expect(t, mfound, "merkle must resolve")
	testing.expect_value(t, pos, u32(1))
	delete(branch)

	// Esplora's paged transaction list — the endpoint wallets sync through
	// — returned 500 on every compact index: it asked for exact history
	// rows, which a compact index does not have.
	ctx := hugin.Electrum_Ctx {
		idx     = idx,
		version = "hrafnar compacttest",
	}
	shx: [64]byte
	path := fmt.tprintf("/scripthash/%s/txs", hex64(sh_a, shx[:]))
	status, _, resp := hugin.esplora_handle(&ctx, "GET", path, "", context.temp_allocator)
	testing.expectf(t, status == 200, "compact /txs: status %d (%q)", status, resp)
	hb: [64]byte
	testing.expect(t, strings.contains(resp, hugin.txid_to_hex(spend_id, hb[:])), "compact /txs is missing the spend")
	// And the coinbase must say so.
	testing.expect(t, strings.contains(resp, `"is_coinbase":true`), "coinbase inputs must be reported as coinbase")
}

@(test)
test_compact_promotion :: proc(t: ^testing.T) {
	w: Catchup_World
	world_init(t, &w, 1) // horizon 1, promote_batch 1: promotion fires fast
	defer world_destroy(&w)
	w.cfg.compact = true

	COIN :: u64(100_000_000)
	sbufA: [22]byte
	script_a := bb_script(0xC3, sbufA[:])
	sh_a := hugin.scripthash(script_a)

	h0, _ := world_coinbase(t, &w, {}, script_a, 1)
	h1, _ := world_coinbase(t, &w, h0, script_a, 2)
	world_flush(t, &w)
	testing.expect_value(t, hugin.build_index(w.cfg), nil)
	testing.expect_value(t, hugin.catchup_run(w.cfg), nil)
	expect_balance(t, w.cfg, sh_a, i64(2 * 50 * COIN))

	// Extend the chain twice; catch-up promotes aged blocks through
	// compact_ingest into the main body.
	h2, _ := world_coinbase(t, &w, h1, script_a, 3)
	_, _ = world_coinbase(t, &w, h2, script_a, 4)
	world_flush(t, &w)
	testing.expect_value(t, hugin.catchup_run(w.cfg), nil)
	expect_balance(t, w.cfg, sh_a, i64(4 * 50 * COIN))

	// And again, so previously promoted compact rows are read back while
	// promoting more on top.
	testing.expect_value(t, hugin.catchup_run(w.cfg), nil)
	expect_balance(t, w.cfg, sh_a, i64(4 * 50 * COIN))
}

// The verified-history cache of a compact index (compact_history.odin):
// asking twice gives the same answer as asking once, rows promoted later
// are added to a remembered history, and a generation that is still
// running when a newer one extends an entry does not count a block twice.
@(test)
test_compact_history_is_remembered_and_extended :: proc(t: ^testing.T) {
	w: Catchup_World
	world_init(t, &w, 1) // horizon 1, promote_batch 1: promotion fires fast
	defer world_destroy(&w)
	w.cfg.compact = true

	COIN :: u64(100_000_000)
	sbufA, sbufB: [22]byte
	script_a := bb_script(0xD1, sbufA[:])
	script_b := bb_script(0xD2, sbufB[:])
	sh_a := hugin.scripthash(script_a)

	// Blocks 0-2: coinbases to A; block 2 also spends A's first output.
	h0, cb0_id := world_coinbase(t, &w, {}, script_a, 1)
	h1, _ := world_coinbase(t, &w, h0, script_a, 2)
	cb2, _ := bb_tx(nil, {{50 * COIN, script_a}}, 3)
	append(&w.tx_raws, cb2)
	spend, _ := bb_tx({{prev = {cb0_id, 0}}}, {{49 * COIN, script_b}})
	append(&w.tx_raws, spend)
	blk2, h2 := bb_block(h1, {cb2, spend}, 3)
	append(&w.blocks, blk2)
	world_flush(t, &w)
	testing.expect_value(t, hugin.build_index(w.cfg), nil)
	testing.expect_value(t, hugin.catchup_run(w.cfg), nil)

	Answer :: struct {
		rows:    []hugin.Resolved_History_Entry,
		utxos:   []hugin.Utxo,
		balance: i64,
	}
	ask :: proc(t: ^testing.T, idx: ^hugin.Index, sh: [32]u8) -> (a: Answer) {
		err: hugin.Error
		a.rows, err = hugin.query_history_resolved(idx, sh, 0, -1, context.temp_allocator)
		testing.expect_value(t, err, nil)
		a.utxos, err = hugin.query_utxos(idx, sh, context.temp_allocator)
		testing.expect_value(t, err, nil)
		a.balance, err = hugin.query_balance(idx, sh)
		testing.expect_value(t, err, nil)
		return
	}
	same :: proc(t: ^testing.T, what: string, a, b: Answer) {
		testing.expectf(t, len(a.rows) == len(b.rows), "%s: %d history rows, then %d", what, len(a.rows), len(b.rows))
		testing.expectf(t, len(a.utxos) == len(b.utxos), "%s: %d unspent, then %d", what, len(a.utxos), len(b.utxos))
		testing.expectf(t, a.balance == b.balance, "%s: balance %d, then %d", what, a.balance, b.balance)
		if len(a.rows) == len(b.rows) {
			for r, i in a.rows {
				testing.expectf(t, r == b.rows[i], "%s: history row %d differs", what, i)
			}
		}
		if len(a.utxos) == len(b.utxos) {
			for u, i in a.utxos {
				testing.expectf(t, u == b.utxos[i], "%s: unspent %d differs", what, i)
			}
		}
	}
	consistent :: proc(t: ^testing.T, what: string, a: Answer) {
		sum: i64
		for u in a.utxos {sum += i64(u.amount)}
		testing.expectf(t, sum == a.balance, "%s: unspent outputs sum to %d, balance is %d", what, sum, a.balance)
		for i in 1 ..< len(a.rows) {
			p, q := a.rows[i - 1].entry, a.rows[i].entry
			in_order :=
				p.height < q.height ||
				(p.height == q.height && (p.txnum < q.txnum || (p.txnum == q.txnum && (p.direction != q.direction || p.io_index < q.io_index))))
			testing.expectf(t, in_order, "%s: history rows %d and %d repeat or are out of order", what, i - 1, i)
		}
	}

	old_idx, oerr := hugin.index_open(w.cfg)
	testing.expect_value(t, oerr, nil)
	if oerr != nil {return}
	defer hugin.index_close(old_idx)

	// Three coinbases in, one spent: 100 left in two outputs, four rows.
	first := ask(t, old_idx, sh_a)
	testing.expect_value(t, len(first.rows), 4)
	testing.expect_value(t, len(first.utxos), 2)
	testing.expect_value(t, first.balance, i64(2 * 50 * COIN))
	consistent(t, "first answer", first)
	same(t, "asked again", first, ask(t, old_idx, sh_a))

	// Two more blocks, neither touching A: catch-up promotes block 2,
	// which the old generation still has in its tier. A's remembered
	// history then ends in that block, at a height the old generation
	// has too, on the same chain.
	h3, _ := world_coinbase(t, &w, h2, script_b, 4)
	_, _ = world_coinbase(t, &w, h3, script_b, 5)
	world_flush(t, &w)
	testing.expect_value(t, hugin.catchup_run(w.cfg), nil)

	new_idx, nerr := hugin.index_open(w.cfg)
	testing.expect_value(t, nerr, nil)
	if nerr != nil {return}
	defer hugin.index_close(new_idx)
	hugin.index_adopt_txid_cache(new_idx, old_idx)

	// Same history, but block 2's rows and its spend now come from the
	// main body: verified, remembered, and the spent output known from
	// the remembered entry rather than from the tier.
	second := ask(t, new_idx, sh_a)
	same(t, "after two more blocks", first, second)
	consistent(t, "after two more blocks", second)
	same(t, "asked again after two more blocks", second, ask(t, new_idx, sh_a))

	// The old generation shares the cache, whose entry now includes a
	// block that generation holds in its tier. Used there, the block's
	// rows would be counted twice. Its answer must be what it was.
	same(t, "the older generation, after a newer one extended the entry", first, ask(t, old_idx, sh_a))
	// And the newer one is not set back by the older one's request.
	same(t, "the newer generation again", second, ask(t, new_idx, sh_a))

	// A fresh open with nothing remembered agrees.
	cold_idx, cerr := hugin.index_open(w.cfg)
	testing.expect_value(t, cerr, nil)
	if cerr != nil {return}
	defer hugin.index_close(cold_idx)
	same(t, "a cold index", second, ask(t, cold_idx, sh_a))
}
