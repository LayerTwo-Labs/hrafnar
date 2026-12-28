package hugin_tests

// What a daemon's writer carries from one catch-up cycle to the next — the
// recent tier, the header DAG and what chain selection worked out — must
// never change a result: every cycle has to leave exactly what a cycle
// starting from the files alone leaves.

import "core:bytes"
import "core:fmt"
import "core:math/rand"
import "core:os"
import "core:testing"

import hugin "../../hugin"

// Chain selection over a DAG that grows between calls against selection
// over a new DAG holding the same entries: forks of differing work,
// children that arrive before their parents, a genesis that arrives late.
@(test)
test_dag_incremental_selection_matches_fresh :: proc(t: ^testing.T) {
	rand.reset(0xda9)
	N :: 400
	entries := make([dynamic]hugin.Header_Entry)
	defer delete(entries)
	hashes := make([dynamic][32]u8)
	defer delete(hashes)
	sbuf: [22]byte
	script := bb_script(0x6A, sbuf[:])
	BITS := [?]u32{0x1901a6e1, 0x1901a7c4, 0x1900d3f1, 0x207fffff}
	for i in 0 ..< N {
		prev: [32]u8
		if i > 0 {
			// Mostly extend the newest block; sometimes fork off an older one.
			at := i - 1
			if rand.uint32() % 5 == 0 {
				at = int(rand.uint32()) % i
			}
			prev = hashes[at]
		}
		cb, _ := bb_tx(nil, {{1, script}}, u32(i + 1))
		blk, hash := bb_block(prev, {cb}, u32(i + 1), BITS[rand.uint32() % len(BITS)])
		e := hugin.Header_Entry{hash = hash, prev = prev}
		copy(e.raw[:], blk[:80])
		delete(cb)
		delete(blk)
		append(&entries, e)
		append(&hashes, hash)
	}
	// Arrival order: locally shuffled, so parents often come after their
	// children, and the genesis not first.
	for i in 0 ..< N {
		j := min(N - 1, i + int(rand.uint32() % 12))
		entries[i], entries[j] = entries[j], entries[i]
	}

	grown: hugin.Header_Dag
	hugin.header_dag_init(&grown)
	defer hugin.header_dag_destroy(&grown)
	added := 0
	rounds := 0
	for added < N {
		step := min(N - added, 1 + int(rand.uint32() % 25))
		for e in entries[added:added + step] {
			hugin.header_dag_add(&grown, e)
		}
		added += step
		rounds += 1

		fresh: hugin.Header_Dag
		hugin.header_dag_init(&fresh)
		defer hugin.header_dag_destroy(&fresh)
		for e in entries[:added] {
			hugin.header_dag_add(&fresh, e)
		}
		got, gerr := hugin.header_dag_select_chain(&grown)
		want, werr := hugin.header_dag_select_chain(&fresh)
		defer {delete(got); delete(want)}
		if gerr != werr || len(got) != len(want) {
			testing.expectf(t, false, "after %d entries: grown DAG selects %d headers (err %v), a fresh one %d (err %v)", added, len(got), gerr, len(want), werr)
			return
		}
		for i in 0 ..< len(want) {
			if grown.entries[got[i]].hash != fresh.entries[want[i]].hash {
				testing.expectf(t, false, "after %d entries: the chains differ at height %d", added, i)
				return
			}
		}
	}
	testing.expect(t, rounds > 10)
}

// Two indexes over the same blocks, one caught up by a writer that keeps a
// session and one by cycles that each start from the files. After every
// step — extension, reorg, a block that arrives before its parent — both
// must hold the same chain state, tier and balances.
@(test)
test_session_cycles_match_fresh_cycles :: proc(t: ^testing.T) {
	wa, wb: Catchup_World
	world_init(t, &wa, 3)
	defer world_destroy(&wa)
	world_init(t, &wb, 3)
	defer world_destroy(&wb)

	sa, sf, sg: [22]byte
	script_a := bb_script(0x61, sa[:])
	script_f := bb_script(0x62, sf[:])
	script_g := bb_script(0x63, sg[:])
	shs := [3][32]u8{hugin.scripthash(script_a), hugin.scripthash(script_f), hugin.scripthash(script_g)}

	session: hugin.Catchup_Session
	defer hugin.catchup_session_destroy(&session)

	file_bytes :: proc(t: ^testing.T, dir, name: string) -> []byte {
		path := fmt.tprintf("%s/%s", dir, name)
		data, err := os.read_entire_file(path, context.allocator)
		testing.expectf(t, err == nil, "reading %s: %v", path, err)
		return data
	}

	// One step: the blocks as they now stand reach both data directories,
	// each index runs a cycle, and the two are compared.
	step :: proc(t: ^testing.T, wa, wb: ^Catchup_World, session: ^hugin.Catchup_Session, shs: [3][32]u8, want_tip: int, what: string) {
		bb_write_blkfiles(t, wa.datadir, wa.blocks[:], 100)
		bb_write_blkfiles(t, wb.datadir, wa.blocks[:], 100)
		ea := hugin.catchup_run(wa.cfg, nil, nil, nil, context.allocator, session)
		eb := hugin.catchup_run(wb.cfg)
		testing.expectf(t, ea == nil && eb == nil, "%s: cycle errors %v (session) and %v (fresh)", what, ea, eb)
		if ea != nil || eb != nil {return}
		testing.expectf(t, session.rt != nil && session.dag_ok, "%s: the session kept nothing (tier %v, dag %v)", what, session.rt != nil, session.dag_ok)

		for name in ([]string{"headers.dat", "CHECKPOINT"}) {
			a := file_bytes(t, wa.index_dir, name)
			b := file_bytes(t, wb.index_dir, name)
			testing.expectf(t, bytes.equal(a, b), "%s: %s differs between the two indexes (%d and %d bytes)", what, name, len(a), len(b))
			delete(a)
			delete(b)
		}

		ia, oa := hugin.index_open(wa.cfg)
		ib, ob := hugin.index_open(wb.cfg)
		testing.expectf(t, oa == nil && ob == nil, "%s: open errors %v and %v", what, oa, ob)
		if oa == nil && ob == nil {
			testing.expectf(t, hugin.index_tip_height(ia) == want_tip, "%s: tip %d, want %d", what, hugin.index_tip_height(ia), want_tip)
			testing.expectf(t, hugin.index_tip_height(ib) == want_tip, "%s: fresh tip %d, want %d", what, hugin.index_tip_height(ib), want_tip)
			testing.expectf(t, len(ia.recent.blocks) == len(ib.recent.blocks), "%s: tiers hold %d and %d blocks", what, len(ia.recent.blocks), len(ib.recent.blocks))
			for blk, i in ia.recent.blocks {
				if i < len(ib.recent.blocks) {
					other := ib.recent.blocks[i]
					testing.expectf(t, blk.height == other.height && blk.hash == other.hash, "%s: tier block %d differs", what, i)
				}
			}
			testing.expectf(t, bytes.equal(ia.recent.history[:], ib.recent.history[:]), "%s: tier history rows differ", what)
			testing.expectf(t, bytes.equal(ia.recent.txloc[:], ib.recent.txloc[:]), "%s: tier txloc rows differ", what)
			testing.expectf(t, bytes.equal(ia.recent.spends[:], ib.recent.spends[:]), "%s: tier spends rows differ", what)
			for sh in shs {
				ba, bea := hugin.query_balance(ia, sh)
				bbal, beb := hugin.query_balance(ib, sh)
				testing.expectf(t, bea == nil && beb == nil && ba == bbal, "%s: balances %d (err %v) and %d (err %v)", what, ba, bea, bbal, beb)
			}
		}
		if oa == nil {hugin.index_close(ia)}
		if ob == nil {hugin.index_close(ib)}
	}

	tag := u32(0)
	prev: [32]u8
	for _ in 0 ..< 6 {
		tag += 1
		prev, _ = world_coinbase(t, &wa, prev, script_a, tag)
	}
	bb_write_blkfiles(t, wa.datadir, wa.blocks[:], 100)
	bb_write_blkfiles(t, wb.datadir, wa.blocks[:], 100)
	testing.expect_value(t, hugin.build_index(wa.cfg), nil)
	testing.expect_value(t, hugin.build_index(wb.cfg), nil)
	step(t, &wa, &wb, &session, shs, 5, "first cycle")
	step(t, &wa, &wb, &session, shs, 5, "nothing new")

	tag += 1
	prev, _ = world_coinbase(t, &wa, prev, script_f, tag)
	step(t, &wa, &wb, &session, shs, 6, "one block")

	before_fork := prev
	for _ in 0 ..< 2 {
		tag += 1
		prev, _ = world_coinbase(t, &wa, prev, script_f, tag)
	}
	step(t, &wa, &wb, &session, shs, 8, "two blocks")

	// The last two are replaced by three heavier ones.
	HEAVY :: u32(0x1f00ffff)
	prev = before_fork
	for _ in 0 ..< 3 {
		tag += 1
		prev, _ = world_coinbase(t, &wa, prev, script_g, tag, HEAVY)
	}
	step(t, &wa, &wb, &session, shs, 9, "reorg")

	tag += 1
	prev, _ = world_coinbase(t, &wa, prev, script_a, tag, HEAVY)
	step(t, &wa, &wb, &session, shs, 10, "one block after the reorg")

	// A block reaches the disk before its parent: nothing moves until the
	// parent is there, then both connect.
	tag += 1
	parent_hash, _ := world_coinbase(t, &wa, prev, script_f, tag, HEAVY)
	tag += 1
	world_coinbase(t, &wa, parent_hash, script_g, tag, HEAVY)
	parent_blk := wa.blocks[len(wa.blocks) - 2]
	ordered_remove(&wa.blocks, len(wa.blocks) - 2)
	step(t, &wa, &wb, &session, shs, 10, "child without its parent")
	step(t, &wa, &wb, &session, shs, 10, "child still without its parent")
	append(&wa.blocks, parent_blk)
	step(t, &wa, &wb, &session, shs, 12, "parent arrives")

	// The original fork is extended past the heavier one in work? No: it
	// stays lighter, and a longer lighter fork must not be followed.
	old := before_fork
	for _ in 0 ..< 2 {
		tag += 1
		old, _ = world_coinbase(t, &wa, old, script_a, tag)
	}
	step(t, &wa, &wb, &session, shs, 12, "a lighter fork grows")

	// The blk file is not the one the session remembers: a new block sits
	// at its start and every record after it has moved. Where the last
	// scan stopped there is now another block, so the file has to be read
	// from the top — or the new block is never seen.
	tag += 1
	tip_blk := len(wa.blocks)
	world_coinbase(t, &wa, hugin.sha256d(wa.blocks[tip_blk - 4][:80]), script_f, tag, HEAVY)
	newest := wa.blocks[len(wa.blocks) - 1]
	ordered_remove(&wa.blocks, len(wa.blocks) - 1)
	inject_at(&wa.blocks, 0, newest)
	step(t, &wa, &wb, &session, shs, 13, "records moved within the file")

	// A record the node is still writing: its frame is on disk, its bytes
	// are not yet. Read like that it is no block at all; read again once
	// complete it must be found, though the scan had already passed it.
	tag += 1
	world_coinbase(t, &wa, hugin.sha256d(newest[:80]), script_g, tag, HEAVY)
	whole := wa.blocks[len(wa.blocks) - 1]
	blank := make([]byte, len(whole))
	wa.blocks[len(wa.blocks) - 1] = blank
	step(t, &wa, &wb, &session, shs, 13, "a record being written")
	wa.blocks[len(wa.blocks) - 1] = whole
	delete(blank)
	step(t, &wa, &wb, &session, shs, 14, "the record complete")
}

Early_Seen :: struct {
	t:                 ^testing.T,
	cfg:               hugin.Config,
	sh:                [32]u8,
	calls:             int,
	tip:               int,
	balance:           i64,
	checkpoint_height: u32, // on disk at the moment of the call
}

// A daemon serves a cycle's blocks from the chain and tier catch-up holds
// in memory, before the chain state is written. What it serves then must
// be what the files give once the cycle is over.
@(test)
test_blocks_are_servable_before_chain_state_is_written :: proc(t: ^testing.T) {
	w: Catchup_World
	world_init(t, &w, 3)
	defer world_destroy(&w)
	sa: [22]byte
	script_a := bb_script(0x71, sa[:])
	sh_a := hugin.scripthash(script_a)
	COIN :: i64(100_000_000)

	prev: [32]u8
	tag := u32(0)
	for _ in 0 ..< 5 {
		tag += 1
		prev, _ = world_coinbase(t, &w, prev, script_a, tag)
	}
	world_flush(t, &w)
	testing.expect_value(t, hugin.build_index(w.cfg), nil)

	seen := Early_Seen{t = t, cfg = w.cfg, sh = sh_a}
	session: hugin.Catchup_Session
	defer hugin.catchup_session_destroy(&session)
	session.publish_user = &seen
	session.publish = proc(user: rawptr, chain: []hugin.Stored_Header, rt: ^hugin.Recent_Tier, report: ^hugin.Catchup_Report) {
		seen := (^Early_Seen)(user)
		seen.calls += 1
		seen.checkpoint_height, _, _ = hugin.checkpoint_read(seen.cfg.index_dir)
		snap, cerr := hugin.recent_clone(rt)
		testing.expect_value(seen.t, cerr, nil)
		if cerr != nil {return}
		chain_copy := make([]hugin.Stored_Header, len(chain))
		copy(chain_copy, chain)
		idx, oerr := hugin.index_open(seen.cfg, context.allocator, snap, chain_copy)
		testing.expect_value(seen.t, oerr, nil)
		if oerr != nil {return}
		defer hugin.index_close(idx)
		seen.tip = hugin.index_tip_height(idx)
		seen.balance, _ = hugin.query_balance(idx, seen.sh)
	}

	// First cycle: heights 2..4 enter the tier.
	testing.expect_value(t, hugin.catchup_run(w.cfg, nil, nil, nil, context.allocator, &session), nil)
	testing.expect_value(t, seen.calls, 1)
	testing.expect_value(t, seen.tip, 4)
	testing.expect_value(t, seen.balance, 5 * 50 * COIN)
	expect_balance(t, w.cfg, sh_a, 5 * 50 * COIN)

	// Nothing new: nothing to serve.
	testing.expect_value(t, hugin.catchup_run(w.cfg, nil, nil, nil, context.allocator, &session), nil)
	testing.expect_value(t, seen.calls, 1)

	// Two more blocks. When they become servable the checkpoint on disk
	// is still the previous cycle's.
	for _ in 0 ..< 2 {
		tag += 1
		prev, _ = world_coinbase(t, &w, prev, script_a, tag)
	}
	world_flush(t, &w)
	testing.expect_value(t, hugin.catchup_run(w.cfg, nil, nil, nil, context.allocator, &session), nil)
	testing.expect_value(t, seen.calls, 2)
	testing.expect_value(t, seen.checkpoint_height, u32(4))
	testing.expect_value(t, seen.tip, 6)
	testing.expect_value(t, seen.balance, 7 * 50 * COIN)
	cp, _, cperr := hugin.checkpoint_read(w.index_dir)
	testing.expect_value(t, cperr, nil)
	testing.expect_value(t, cp, u32(6))
	expect_balance(t, w.cfg, sh_a, 7 * 50 * COIN)
}
