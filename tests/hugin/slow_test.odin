package hugin_tests

// Slow work and the mempool lock (hugin/slow.odin), and the bounds on what
// a compact index will verify for one request.

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

import hugin "../../hugin"

SLOW_TEST_ROWS :: 24 // main-body candidates for the busy script: above SLOW_MIN_CANDIDATES

// slow_world builds a compact index in which script A has SLOW_TEST_ROWS
// coinbase rows, all promoted into the main body.
slow_world :: proc(t: ^testing.T, w: ^Catchup_World, tag_a: byte) -> (sh_a: [32]u8, ok: bool) {
	world_init(t, w, 1)
	w.cfg.compact = true
	sbufA, sbufB: [22]byte
	script_a := bb_script(tag_a, sbufA[:])
	script_b := bb_script(tag_a + 1, sbufB[:])
	prev: [32]u8
	for i in 0 ..< SLOW_TEST_ROWS {
		prev, _ = world_coinbase(t, w, prev, script_a, u32(i + 1))
	}
	for i in 0 ..< 3 {
		prev, _ = world_coinbase(t, w, prev, script_b, u32(SLOW_TEST_ROWS + i + 1))
	}
	world_flush(t, w)
	berr := hugin.build_index(w.cfg)
	testing.expect_value(t, berr, nil)
	cerr := hugin.catchup_run(w.cfg)
	testing.expect_value(t, cerr, nil)
	return hugin.scripthash(script_a), berr == nil && cerr == nil
}

SLOW_TEST_BALANCE :: i64(SLOW_TEST_ROWS) * 50 * 100_000_000

Slow_Writer :: struct {
	mp:      ^hugin.Mempool,
	waiting: bool, // atomic
	got:     bool, // atomic
}

slow_writer_main :: proc(th: ^thread.Thread) {
	wr := (^Slow_Writer)(th.data)
	sync.atomic_store(&wr.waiting, true)
	sync.rw_mutex_lock(&wr.mp.lock)
	sync.atomic_store(&wr.got, true)
	sync.rw_mutex_unlock(&wr.mp.lock)
}

// A first query on a compact index verifies every candidate against its
// block. It used to do that holding the mempool's read lock: the mempool
// sync then waited for the write lock, every later reader waited for the
// sync, and one cold address stopped the whole server for as long as its
// verification took. The lock is now given up for the verification, a
// waiting writer gets in, and the attempt is abandoned to be run again.
@(test)
test_compact_slow_work_gives_up_the_mempool_lock :: proc(t: ^testing.T) {
	w: Catchup_World
	sh_a, built := slow_world(t, &w, 0xE1)
	defer world_destroy(&w)
	if !built {return}

	idx, oerr := hugin.index_open(w.cfg)
	testing.expect_value(t, oerr, nil)
	if oerr != nil {return}
	defer hugin.index_close(idx)

	mp: hugin.Mempool
	hugin.mempool_init(&mp)
	defer hugin.mempool_destroy(&mp)

	ctx := hugin.Electrum_Ctx {
		idx = idx,
		mp  = &mp,
	}
	// A request, as a worker starts one: the read lock, then the work.
	sync.rw_mutex_shared_lock(&mp.lock)
	ctx.mp_locked = true

	// A writer arrives and waits behind it.
	wr := Slow_Writer {
		mp = &mp,
	}
	th := thread.create(slow_writer_main)
	th.data = &wr
	th.init_context = context
	thread.start(th)
	for !sync.atomic_load(&wr.waiting) {
		time.sleep(time.Millisecond)
	}
	time.sleep(50 * time.Millisecond)
	testing.expect(t, !sync.atomic_load(&wr.got), "the writer got the lock while a reader held it")

	before := sync.atomic_load(&hugin.slow_releases)
	hugin.slow_arm((^hugin.Electrum_Ctx)(rawptr(&ctx)), true)
	_, err := hugin.query_balance(idx, sh_a)
	ue, is_usage := err.(hugin.Usage_Error)
	testing.expectf(t, is_usage && ue == .Deferred, "a first query that gave the lock up must be abandoned, got %v", err)
	testing.expect(t, sync.atomic_load(&wr.got), "the waiting writer was not let in during the verification")
	testing.expect(t, ctx.mp_locked, "the attempt must hold the lock again on its way out")
	testing.expect(t, hugin.slow_disarm(), "the attempt must be reported as abandoned")
	testing.expect_value(t, sync.atomic_load(&hugin.slow_releases) - before, u64(1))

	// Run again, as the worker does: the verification is remembered, so
	// nothing is given up and the answer is the right one.
	hugin.slow_arm((^hugin.Electrum_Ctx)(rawptr(&ctx)), true)
	balance, err2 := hugin.query_balance(idx, sh_a)
	testing.expect_value(t, err2, nil)
	testing.expect_value(t, balance, SLOW_TEST_BALANCE)
	testing.expect(t, !hugin.slow_disarm(), "the second attempt had nothing slow left to do")
	testing.expect_value(t, sync.atomic_load(&hugin.slow_releases) - before, u64(1))

	sync.rw_mutex_shared_unlock(&mp.lock)
	thread.join(th)
	thread.destroy(th)
}

// Not armed — code on an I/O thread, or a request past its reruns — the
// lock is kept and the answer comes from the one attempt.
@(test)
test_compact_slow_work_keeps_the_lock_when_not_armed :: proc(t: ^testing.T) {
	w: Catchup_World
	sh_a, built := slow_world(t, &w, 0xE3)
	defer world_destroy(&w)
	if !built {return}

	idx, oerr := hugin.index_open(w.cfg)
	testing.expect_value(t, oerr, nil)
	if oerr != nil {return}
	defer hugin.index_close(idx)

	mp: hugin.Mempool
	hugin.mempool_init(&mp)
	defer hugin.mempool_destroy(&mp)
	ctx := hugin.Electrum_Ctx {
		idx = idx,
		mp  = &mp,
	}
	sync.rw_mutex_shared_lock(&mp.lock)
	ctx.mp_locked = true
	defer sync.rw_mutex_shared_unlock(&mp.lock)

	hugin.slow_arm((^hugin.Electrum_Ctx)(rawptr(&ctx)), false)
	balance, err := hugin.query_balance(idx, sh_a)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, balance, SLOW_TEST_BALANCE)
	testing.expect(t, ctx.mp_locked, "the lock must not have been given up")
	testing.expect(t, !hugin.slow_disarm(), "nothing was abandoned")
}

// The whole path: a worker with a mempool, a cold address, one request.
// The client sees the answer, not the abandoned attempt.
@(test)
test_compact_worker_reruns_an_abandoned_request :: proc(t: ^testing.T) {
	w: Catchup_World
	sh_a, built := slow_world(t, &w, 0xE5)
	defer world_destroy(&w)
	if !built {return}

	idx, oerr := hugin.index_open(w.cfg)
	testing.expect_value(t, oerr, nil)
	if oerr != nil {return}
	slot: hugin.Index_Slot
	hugin.index_slot_swap(&slot, idx)
	defer hugin.index_slot_swap(&slot, nil)

	mp: hugin.Mempool
	hugin.mempool_init(&mp)
	defer hugin.mempool_destroy(&mp)

	pool: hugin.E_Pool
	hugin.electrum_pool_start(&pool, &slot, &mp, nil, "b", "hrafnar slowtest", 5000, nil, 1)
	defer hugin.electrum_pool_stop(&pool)

	ask :: proc(t: ^testing.T, pool: ^hugin.E_Pool, line: string) -> string {
		fds: [2]posix.FD
		if posix.socketpair(.UNIX, .STREAM, .IP, &fds) != .OK {
			testing.expect(t, false, "socketpair failed")
			return ""
		}
		defer posix.close(fds[0])
		posix.send(fds[0], raw_data(line), len(line), {})
		hugin.electrum_pool_submit_unix(pool, fds[1]) // the worker closes its end
		buf := make([]byte, 4096, context.temp_allocator)
		total := 0
		for total < len(buf) {
			n := posix.recv(fds[0], &buf[total], uint(len(buf)) - uint(total), {})
			if n <= 0 {break}
			total += int(n)
		}
		return string(buf[:total])
	}

	hexbuf: [64]byte
	line := fmt.tprintf("balance %s\n", hex64(sh_a, hexbuf[:]))
	want := fmt.tprintf("%d sat", SLOW_TEST_BALANCE)

	before := sync.atomic_load(&hugin.slow_releases)
	resp := ask(t, &pool, line)
	testing.expectf(t, strings.contains(resp, want), "first answer for a cold address: %q", resp)
	testing.expectf(t, !strings.contains(resp, "Deferred"), "the abandoned attempt reached the client: %q", resp)
	testing.expect_value(t, sync.atomic_load(&hugin.slow_releases) - before, u64(1))

	// Asked again: answered from what was verified, nothing given up.
	resp = ask(t, &pool, line)
	testing.expectf(t, strings.contains(resp, want), "second answer: %q", resp)
	testing.expect_value(t, sync.atomic_load(&hugin.slow_releases) - before, u64(1))
}

// What a compact index will verify for one request is bounded by the
// history limit everywhere, the balance and the paged listing included:
// both cost the whole history there. Refused, never answered from part
// of the rows. An exact index answers both for any address.
@(test)
test_compact_guard_covers_balance_and_paged_listing :: proc(t: ^testing.T) {
	for compact in ([]bool{true, false}) {
		w: Catchup_World
		world_init(t, &w, 1)
		defer world_destroy(&w)
		w.cfg.compact = compact
		sbufA, sbufB: [22]byte
		script_a := bb_script(0xE7, sbufA[:])
		script_b := bb_script(0xE8, sbufB[:])
		sh_a := hugin.scripthash(script_a)
		prev: [32]u8
		for i in 0 ..< 4 {
			prev, _ = world_coinbase(t, &w, prev, script_a, u32(i + 1))
		}
		for i in 0 ..< 3 {
			prev, _ = world_coinbase(t, &w, prev, script_b, u32(i + 5))
		}
		world_flush(t, &w)
		testing.expect_value(t, hugin.build_index(w.cfg), nil)
		testing.expect_value(t, hugin.catchup_run(w.cfg), nil)

		idx, oerr := hugin.index_open(w.cfg)
		testing.expect_value(t, oerr, nil)
		if oerr != nil {return}
		defer hugin.index_close(idx)

		// The count stops one past the limit.
		n, nerr := hugin.query_history_count(idx, sh_a, 2)
		testing.expect_value(t, nerr, nil)
		testing.expect_value(t, n, 3)
		n, nerr = hugin.query_history_count(idx, sh_a)
		testing.expect_value(t, nerr, nil)
		testing.expect_value(t, n, 4)
		n, nerr = hugin.query_history_count(idx, sh_a, 4)
		testing.expect_value(t, nerr, nil)
		testing.expect_value(t, n, 4)

		ctx := hugin.Electrum_Ctx {
			idx         = idx,
			banner      = "b",
			version     = "hrafnar guardtest",
			max_history = 2, // the address has 4 rows
		}
		hexbuf: [64]byte
		sh_hex := strings.clone(hex64(sh_a, hexbuf[:]), context.temp_allocator)
		// Electrum scripthashes travel reversed.
		rev := sh_a
		for i in 0 ..< 16 {
			rev[i], rev[31 - i] = rev[31 - i], rev[i]
		}
		rev_hex := strings.clone(hex64(rev, hexbuf[:]), context.temp_allocator)

		resp := hugin.electrum_handle(&ctx, fmt.tprintf(`{{"id":1,"method":"blockchain.scripthash.get_balance","params":["%s"]}}`, rev_hex), context.temp_allocator)
		status, _, body := hugin.esplora_handle(&ctx, "GET", fmt.tprintf("/scripthash/%s/txs", sh_hex), "", context.temp_allocator)
		if compact {
			testing.expectf(t, strings.contains(resp, "history too large"), "compact balance over the limit must be refused: %q", resp)
			testing.expectf(t, status == 400 && strings.contains(body, "too large"), "compact paged listing over the limit must be refused: %d %q", status, body)
		} else {
			testing.expectf(t, strings.contains(resp, `"confirmed":20000000000`), "exact balance is never refused: %q", resp)
			testing.expectf(t, status == 200, "exact paged listing is never refused: %d %q", status, body)
		}

		// Within the limit both answer, on either kind of index.
		ctx.max_history = 4
		resp = hugin.electrum_handle(&ctx, fmt.tprintf(`{{"id":2,"method":"blockchain.scripthash.get_balance","params":["%s"]}}`, rev_hex), context.temp_allocator)
		testing.expectf(t, strings.contains(resp, `"confirmed":20000000000`), "balance within the limit (compact=%v): %q", compact, resp)
		status, _, body = hugin.esplora_handle(&ctx, "GET", fmt.tprintf("/scripthash/%s/txs", sh_hex), "", context.temp_allocator)
		testing.expectf(t, status == 200, "paged listing within the limit (compact=%v): %d %q", compact, status, body)
	}
}
