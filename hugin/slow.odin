package hugin

// Work too long to do while holding the mempool's read lock.
//
// A request holds that lock from before it picks up the index generation
// until it is answered: index_publish swaps the generation and prunes the
// mempool under the write lock, and that is what keeps the two a request
// sees consistent. Requests are short, so the writers (the mempool sync
// every couple of seconds, a new block) wait a moment at most.
//
// Verifying a compact index's candidates is not short. A first query for
// an address with a few thousand history rows walks a block per row and
// takes tens of seconds on a full chain. A writer that arrives meanwhile
// waits for it, and every reader that arrives after the writer waits for
// the writer — so one such request stopped every other one, a ping
// included, for as long as it ran.
//
// What that verification produces does not depend on the mempool at all:
// it is a function of the main body, kept in a cache that checks itself
// against the chain (compact_history.odin). So the lock is given up for
// the duration, the result goes into the cache, and the request is then
// abandoned and run again from the top — with the lock, a generation
// picked up under it, and the verification already done. An abandoned
// attempt leaves nothing else behind: requests change nothing.
//
// Only a worker arms this, around one request. Code running on an I/O
// thread never gives the lock up.

import "core:sync"

// Fewer candidates than this are verified under the lock: giving it up
// means running the request twice.
SLOW_MIN_CANDIDATES :: 16

// A request is rerun once for each stretch of verification it gave the
// lock up for; a batch naming many cold addresses is rerun once per
// address. Past this many the request keeps the lock, so that a cache
// that cannot hold what is verified (out of memory, or evicting as fast
// as it fills) cannot keep a request going round for ever.
SLOW_MAX_RERUNS :: 64

// How many times the lock has been given up, by any thread. Atomic.
slow_releases: u64

@(private = "file", thread_local)
slow_ctx: ^Electrum_Ctx
@(private = "file", thread_local)
slow_released: bool

// slow_arm is called before each attempt at a request, with the ctx it
// runs under. allowed: the attempt may give up the mempool lock for slow
// work.
slow_arm :: proc "contextless" (ctx: ^Electrum_Ctx, allowed: bool) {
	slow_ctx = ctx if allowed else nil
	slow_released = false
}

// slow_disarm reports whether the request gave the lock up: its output
// must then be discarded and the request run again.
slow_disarm :: proc "contextless" () -> (released: bool) {
	released = slow_released
	slow_ctx = nil
	slow_released = false
	return
}

// slow_work_begin gives up the mempool read lock if this thread's request
// holds it and may. True: the caller must call slow_work_end when the
// work is done and then fail with Usage_Error.Deferred, touching nothing
// that the lock protects in between.
slow_work_begin :: proc "contextless" () -> bool {
	ctx := slow_ctx
	if ctx == nil || ctx.mp == nil || !ctx.mp_locked {
		return false
	}
	sync.rw_mutex_shared_unlock(&ctx.mp.lock)
	ctx.mp_locked = false
	slow_released = true
	sync.atomic_add(&slow_releases, 1)
	return true
}

// slow_work_end takes the lock again, so that whatever the abandoned
// attempt still does on its way out is done as it always was: locked.
slow_work_end :: proc "contextless" () {
	ctx := slow_ctx
	if ctx == nil || ctx.mp == nil || ctx.mp_locked {
		return
	}
	sync.rw_mutex_shared_lock(&ctx.mp.lock)
	ctx.mp_locked = true
}
