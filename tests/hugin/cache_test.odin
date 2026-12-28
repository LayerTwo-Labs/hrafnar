package hugin_tests

// The small caches on the serving path: each must hand back exactly what
// was put in, for exactly the key it was put under, and the one whose
// facts can change must notice when they have.

import "core:strings"
import "core:testing"

import hugin "../../hugin"

@(test)
test_prevout_cache :: proc(t: ^testing.T) {
	// Tiny, so that different outpoints land on the same slot.
	c := hugin.prevout_cache_make(context.allocator, 4)
	defer hugin.prevout_cache_release(c)
	testing.expect(t, c != nil)
	if c == nil {return}

	N :: 200
	scripts: [N][34]u8
	for i in 0 ..< N {
		txid: [32]u8
		for &b, j in txid {b = u8(i * 7 + j * 13)}
		for &b, j in scripts[i] {b = u8(i + j)}
		n := 22 + i % 13
		hugin.prevout_cache_put(c, txid, u32(i % 3), scripts[i][:n], u64(i) * 1000 + 1)

		// What was just put is there, whole.
		held: [hugin.PREVOUT_SCRIPT_MAX]u8
		got, value, ok := hugin.prevout_cache_get(c, txid, u32(i % 3), &held)
		testing.expect(t, ok)
		testing.expect_value(t, got, n)
		testing.expect_value(t, value, u64(i) * 1000 + 1)
		testing.expect(t, string(held[:got]) == string(scripts[i][:n]))

		// The same transaction's other outputs are not.
		_, _, other := hugin.prevout_cache_get(c, txid, u32(i % 3) + 1, &held)
		testing.expect(t, !other)
	}

	// Whatever is still held after all the evictions is held correctly.
	kept := 0
	for i in 0 ..< N {
		txid: [32]u8
		for &b, j in txid {b = u8(i * 7 + j * 13)}
		held: [hugin.PREVOUT_SCRIPT_MAX]u8
		if got, value, ok := hugin.prevout_cache_get(c, txid, u32(i % 3), &held); ok {
			kept += 1
			testing.expect_value(t, value, u64(i) * 1000 + 1)
			testing.expect(t, string(held[:got]) == string(scripts[i][:22 + i % 13]))
		}
	}
	testing.expect(t, kept >= 1 && kept <= 4)

	// A script too long to keep is not kept, and not truncated.
	long: [hugin.PREVOUT_SCRIPT_MAX + 1]u8
	lid: [32]u8
	lid[0] = 0xEE
	hugin.prevout_cache_put(c, lid, 0, long[:], 5)
	held: [hugin.PREVOUT_SCRIPT_MAX]u8
	_, _, lok := hugin.prevout_cache_get(c, lid, 0, &held)
	testing.expect(t, !lok)

	// No cache at all is a cache that never hits.
	hugin.prevout_cache_put(nil, lid, 0, long[:10], 5)
	_, _, nok := hugin.prevout_cache_get(nil, lid, 0, &held)
	testing.expect(t, !nok)
}

@(test)
test_txloc_cache_follows_the_chain :: proc(t: ^testing.T) {
	c := hugin.txloc_cache_make(context.allocator, 8)
	defer hugin.txloc_cache_release(c)
	testing.expect(t, c != nil)
	if c == nil {return}

	chain := make([]hugin.Stored_Header, 10)
	defer delete(chain)
	for &h, i in chain {
		h.hash[0] = u8(i + 1)
	}
	txid: [32]u8
	txid[20] = 0x42
	loc := hugin.Txloc_Value{file_no = 3, offset = 1234, length = 250, height = 7}

	_, miss := hugin.txloc_cache_get(c, chain, txid)
	testing.expect(t, !miss)
	hugin.txloc_cache_put(c, chain, txid, loc)
	got, ok := hugin.txloc_cache_get(c, chain, txid)
	testing.expect(t, ok)
	testing.expect_value(t, got, loc)

	// Another txid in the same slot is not this one.
	other := txid
	other[0] = 0x99
	_, ook := hugin.txloc_cache_get(c, chain, other)
	testing.expect(t, !ook)

	// The block at that height is replaced: the location is not used.
	chain[7].hash[0] = 0xAB
	_, stale := hugin.txloc_cache_get(c, chain, txid)
	testing.expect(t, !stale)
	// ...and is good again if the chain comes back to that block.
	chain[7].hash[0] = 8
	_, back := hugin.txloc_cache_get(c, chain, txid)
	testing.expect(t, back)

	// A chain that no longer reaches the height.
	_, short := hugin.txloc_cache_get(c, chain[:7], txid)
	testing.expect(t, !short)

	// A location beyond the chain is not remembered at all.
	far := txid
	far[21] = 1
	hugin.txloc_cache_put(c, chain, far, hugin.Txloc_Value{height = 10})
	_, fok := hugin.txloc_cache_get(c, chain, far)
	testing.expect(t, !fok)
}

// Addresses come out the same whether worked out or remembered, and a
// script remembered for one network is not handed out for another.
@(test)
test_script_to_address_repeats_and_networks :: proc(t: ^testing.T) {
	scripts := make([dynamic][]byte)
	defer {
		for s in scripts {delete(s)}
		delete(scripts)
	}
	for i in 0 ..< 300 {
		s: []byte
		switch i % 4 {
		case 0: // P2WPKH
			s = make([]byte, 22)
			s[0] = hugin.OP_0
			s[1] = 20
		case 1: // P2WSH
			s = make([]byte, 34)
			s[0] = hugin.OP_0
			s[1] = 32
		case 2: // P2TR
			s = make([]byte, 34)
			s[0] = 0x51
			s[1] = 32
		case 3: // P2PKH
			s = make([]byte, 25)
			s[0] = 0x76
			s[1] = 0xa9
			s[2] = 20
			s[23] = 0x88
			s[24] = 0xac
		}
		start := 3 if i % 4 == 3 else 2
		end := 23 if i % 4 == 3 else len(s)
		for j in start ..< end {
			s[j] = u8(i * 11 + j * 5)
		}
		append(&scripts, s)
	}

	first := make([dynamic]string)
	defer {
		for a in first {delete(a)}
		delete(first)
	}
	for s in scripts {
		a, ok := hugin.script_to_address(s, .Mainnet)
		testing.expect(t, ok)
		append(&first, a)
		// Decodes back to the script it came from.
		buf: [64]byte
		back, derr := hugin.address_to_script(a, .Mainnet, buf[:])
		testing.expect_value(t, derr, nil)
		testing.expect(t, string(back) == string(s))
	}
	// Again, in another order, mixed with another network.
	for pass in 0 ..< 3 {
		for k in 0 ..< len(scripts) {
			i := (k * 37 + pass) % len(scripts)
			a, ok := hugin.script_to_address(scripts[i], .Mainnet)
			testing.expect(t, ok)
			if a != first[i] {
				testing.expectf(t, false, "script %d: %s the first time, %s later", i, first[i], a)
			}
			delete(a)
			r, rok := hugin.script_to_address(scripts[i], .Regtest)
			testing.expect(t, rok)
			if r == first[i] {
				testing.expectf(t, false, "script %d: the regtest address equals the mainnet one (%s)", i, r)
			}
			delete(r)
		}
	}

	// A bech32 address is valid in all upper case, and never in mixed.
	for i in ([]int{0, 1, 2}) {
		upper := strings.to_upper(first[i])
		defer delete(upper)
		buf: [64]byte
		back, derr := hugin.address_to_script(upper, .Mainnet, buf[:])
		testing.expect_value(t, derr, nil)
		testing.expect(t, string(back) == string(scripts[i]))
		mixed := strings.concatenate({upper[:len(upper) - 1], first[i][len(upper) - 1:]})
		defer delete(mixed)
		_, merr := hugin.address_to_script(mixed, .Mainnet, buf[:])
		testing.expect(t, merr != nil || upper[len(upper) - 1] == first[i][len(upper) - 1])
	}
}

// A main-body block asked for once is walked; asked for again it gets its
// entry, and the ids read off the entry are the ones the walk gives.
@(test)
test_block_entry_is_built_on_the_second_miss :: proc(t: ^testing.T) {
	w: Catchup_World
	world_init(t, &w, 2)
	defer world_destroy(&w)
	sbuf: [22]byte
	script := bb_script(0x7A, sbuf[:])

	outs: [6]BB_Output
	for &o in outs {o = {1000, script}}
	cb0, cb0_id := bb_tx(nil, outs[:], 1)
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
	for i in 0 ..< 6 {
		raw, id := bb_tx({{prev = {cb0_id, u32(i)}}}, {{900, script}})
		append(&w.tx_raws, raw)
		append(&txs, raw)
		append(&ids, id)
	}
	blk1, prev := bb_block(h0, txs[:], 2)
	append(&w.blocks, blk1)
	for i in 0 ..< 4 {
		prev, _ = world_coinbase(t, &w, prev, script, u32(10 + i))
	}
	world_flush(t, &w)
	// Without the txid store, which answers these lookups before the
	// block cache is asked: this is the path of an index that has none.
	w.cfg.txids_off = true
	testing.expect_value(t, hugin.build_index(w.cfg), nil)
	testing.expect_value(t, hugin.catchup_run(w.cfg), nil)

	idx, oerr := hugin.index_open(w.cfg)
	testing.expect_value(t, oerr, nil)
	if oerr != nil {return}
	defer hugin.index_close(idx)

	// By walking, before anything is cached.
	walked: [7][32]u8
	for i in 0 ..< 7 {
		id, err := hugin.resolve_txid_at(idx, 1, u32(i))
		testing.expect_value(t, err, nil)
		walked[i] = id
		testing.expect(t, id == ids[i])
	}
	// Those lookups were themselves a first and later misses of block 1,
	// so its entry now exists.
	e := hugin.block_txs_peek(idx, 1)
	testing.expect(t, e != nil, "a block missed repeatedly must have its entry built")
	if e != nil {
		testing.expect_value(t, len(e.txids), 7)
		for i in 0 ..< min(7, len(e.txids)) {
			testing.expect(t, e.txids[i] == walked[i])
		}
		hugin.block_txs_release(e)
	}

	// A block asked for once has none; asked again, it has.
	testing.expect(t, hugin.block_txs_peek(idx, 0) == nil)
	first, ferr := hugin.block_txs_peek_or_warm(idx, 0)
	testing.expect_value(t, ferr, nil)
	testing.expect(t, first == nil, "the first miss must not build the entry")
	second, serr := hugin.block_txs_peek_or_warm(idx, 0)
	testing.expect_value(t, serr, nil)
	testing.expect(t, second != nil, "the second miss must build it")
	if second != nil {
		testing.expect_value(t, len(second.txids), 1)
		testing.expect(t, second.txids[0] == cb0_id)
		hugin.block_txs_release(second)
	}
}

// The vector hex encoder against the obvious one, at every length around
// its sixteen-byte step and for every byte value.
@(test)
test_hex_encode_matches_scalar :: proc(t: ^testing.T) {
	DIGITS := "0123456789abcdef"
	src: [300]u8
	for &b, i in src {b = u8(i * 197 + 11)}
	for i in 0 ..< 256 {src[i] = u8(i)} // every byte value, at every lane
	want: [600]u8
	got: [600 + 8]u8
	for n in 0 ..= len(src) {
		for off in 0 ..< 3 { // unaligned starts
			if off + n > len(src) {continue}
			in_bytes := src[off:off + n]
			for b, i in in_bytes {
				want[2 * i] = DIGITS[b >> 4]
				want[2 * i + 1] = DIGITS[b & 0xF]
			}
			for &g in got {g = 0xAA}
			wrote := hugin.hex_encode(got[:2 * n], in_bytes)
			if wrote != 2 * n || string(got[:2 * n]) != string(want[:2 * n]) {
				testing.expectf(t, false, "length %d at offset %d: wrote %d, %q, want %q", n, off, wrote, string(got[:2 * n]), string(want[:2 * n]))
				return
			}
			// Nothing past the end is touched.
			for g in got[2 * n:] {
				if g != 0xAA {
					testing.expectf(t, false, "length %d: wrote past the end of the output", n)
					return
				}
			}
		}
	}
	// Too short an output gets nothing.
	short: [10]u8
	testing.expect_value(t, hugin.hex_encode(short[:], src[:6]), 0)
	for g in short {testing.expect_value(t, g, u8(0))}

	// A hash in display order, against the known genesis block hash.
	genesis := [32]u8{
		0x6f, 0xe2, 0x8c, 0x0a, 0xb6, 0xf1, 0xb3, 0x72, 0xc1, 0xa6, 0xa2, 0x46, 0xae, 0x63, 0xf7, 0x4f,
		0x93, 0x1e, 0x83, 0x65, 0xe1, 0x5a, 0x08, 0x9c, 0x68, 0xd6, 0x19, 0x00, 0x00, 0x00, 0x00, 0x00,
	}
	buf: [64]byte
	testing.expect_value(t, hugin.txid_to_hex(genesis, buf[:]), "000000000019d6689c085ae165831e934ff763ae46a2a6c172b3f1b60a8ce26f")
	for k in 0 ..< 50 {
		h: [32]u8
		for &b, i in h {b = u8(k * 31 + i * 17)}
		s := hugin.txid_to_hex(h, buf[:])
		for i in 0 ..< 32 {
			b := h[31 - i]
			if s[2 * i] != DIGITS[b >> 4] || s[2 * i + 1] != DIGITS[b & 0xF] {
				testing.expectf(t, false, "reversed hash %d differs at byte %d: %s", k, i, s)
				return
			}
		}
	}
}

// An I/O thread that has been quiet gives one request a large budget; a
// busy one, or a second request in the same turn, gets the small one.
@(test)
test_inline_budget_is_larger_only_when_idle :: proc(t: ^testing.T) {
	// Fits the idle budget but not the ordinary one.
	MID :: hugin.INLINE_BUDGET + 1
	#assert(MID <= hugin.INLINE_BUDGET_IDLE)
	attempt :: proc(units: int) -> (spent: bool) {
		hugin.inline_begin()
		_ = hugin.inline_charge(units)
		return hugin.inline_end()
	}

	// Outside an attempt nothing is charged at all (a worker thread).
	testing.expect(t, hugin.inline_charge(1 << 30) == nil, "a charge outside an inline attempt must pass")

	// Quiet turns: at most one request each.
	for _ in 0 ..< hugin.INLINE_IDLE_TURNS {
		hugin.inline_turn()
	}
	testing.expect(t, !attempt(MID), "an idle thread's first request gets the large budget")
	testing.expect(t, attempt(MID), "a second request in the same turn gets the small budget")
	testing.expect(t, !attempt(hugin.INLINE_BUDGET), "the small budget itself still fits")

	// That turn brought three requests, so the thread is busy: the small
	// budget holds until it has been quiet for INLINE_IDLE_TURNS turns.
	for k in 0 ..< hugin.INLINE_IDLE_TURNS {
		hugin.inline_turn()
		testing.expectf(t, attempt(MID), "turn %d after a busy one must still use the small budget", k)
	}
	hugin.inline_turn()
	testing.expect(t, !attempt(MID), "quiet again: the large budget is back")

	// Quiet, but a worker is executing something: the daemon is loaded.
	hugin.inline_turn()
	hugin.inline_begin(workers_idle = false)
	_ = hugin.inline_charge(MID)
	testing.expect(t, hugin.inline_end(), "with a worker busy the small budget holds")

	// Work that must never run on an I/O thread is refused even when idle.
	for _ in 0 ..< hugin.INLINE_IDLE_TURNS + 1 {
		hugin.inline_turn()
	}
	hugin.inline_begin()
	testing.expect(t, hugin.inline_refuse() != nil, "inline_refuse must refuse under the idle budget too")
	testing.expect(t, hugin.inline_end(), "a refused attempt reports its budget spent")
}
