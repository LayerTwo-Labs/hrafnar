package hugin

// Query layer: balance, history, tx lookup, outpoint spend lookup.
//
// Reads merge the Munin main body with the recent tier (when attached), so
// blocks inside the reorg horizon are included.

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:log"

import "core:sync"

import munin "../munin"

Index :: struct {
	cfg:        Config,
	db_history: ^munin.Db,
	db_txloc:   ^munin.Db,
	db_spends:  ^munin.Db,
	chain:      []Stored_Header,
	files:      []Blk_File, // mapped lazily, for tx retrieval
	file_index: map[u32]int,
	recent:     ^Recent_Tier, // nil until catch-up attaches one
	allocator:  runtime.Allocator,

	compact: bool, // on-disk row format (from the FORMAT file via cfg)

	// Concurrent queries: an Index generation is immutable once opened;
	// these guard the only lazily-mutated pieces.
	refs:          int, // atomic; index_release closes at zero
	files_mu:      sync.Mutex, // lazy blkfile mmap
	txid_cache_mu: sync.Mutex,
	hash_index:    map[[32]u8]u32, // block hash -> height, built lazily (esplora)
	hash_index_mu: sync.Mutex,

	// (height, txnum) -> txid, two flip-flop generations: inserts go to
	// the current one; when it fills, it becomes the previous and lookups
	// still see it. Entries are only added below the reorg horizon, so a
	// cached txid can never go stale.
	txid_cache:      map[u64][32]u8,
	txid_cache_prev: map[u64][32]u8,

	// Per-block txids, offsets and merkle levels (block_cache.odin),
	// shared with the generations before and after this one.
	block_txs: ^Block_Txs_Cache,
	// Per-scripthash confirmed totals (addr_summary.odin), shared likewise.
	summaries: ^Addr_Summary_Cache,
	prevouts:  ^Prevout_Cache, // may be nil: then nothing is remembered
	txlocs:    ^Txloc_Cache, // likewise
	// Every block's txids, on disk (txid_store.odin); nil when this index
	// has none.
	txids: ^Txid_Store,
	// Verified main-body histories of a compact index
	// (compact_history.odin); nil on an exact one.
	compact_histories: ^Compact_History_Cache,
}

TXID_CACHE_GEN_CAP :: 1_000_000

txid_cache_get :: proc(idx: ^Index, height, txnum: u32) -> (txid: [32]u8, hit: bool) {
	sync.mutex_lock(&idx.txid_cache_mu)
	defer sync.mutex_unlock(&idx.txid_cache_mu)
	return txid_cache_get_locked(idx, height, txnum)
}

txid_cache_get_locked :: proc(idx: ^Index, height, txnum: u32) -> (txid: [32]u8, hit: bool) {
	key := u64(height) << 32 | u64(txnum)
	if id, ok := idx.txid_cache[key]; ok {
		return id, true
	}
	if id, ok := idx.txid_cache_prev[key]; ok {
		txid_cache_put_locked(idx, height, txnum, id) // promote to the current generation
		return id, true
	}
	return {}, false
}

// txid_cache_put stores unconditionally; callers guard mutability.
txid_cache_put :: proc(idx: ^Index, height, txnum: u32, txid: [32]u8) {
	sync.mutex_lock(&idx.txid_cache_mu)
	defer sync.mutex_unlock(&idx.txid_cache_mu)
	txid_cache_put_locked(idx, height, txnum, txid)
}

@(private = "file")
txid_cache_put_locked :: proc(idx: ^Index, height, txnum: u32, txid: [32]u8) {
	if len(idx.txid_cache) >= TXID_CACHE_GEN_CAP {
		delete(idx.txid_cache_prev)
		idx.txid_cache_prev = idx.txid_cache
		idx.txid_cache = make(map[u64][32]u8, idx.allocator)
	}
	idx.txid_cache[u64(height) << 32 | u64(txnum)] = txid
}

// txid_cacheable: only what a reorg can never replace may be cached, and
// that is the main body — the blocks below the recent tier — not "horizon
// blocks below the tip". The two differ whenever promotion lags (it runs
// in batches): a block can be more than `horizon` deep and still sit in
// the tier, where catch-up will unwind it for a fork rather than refuse.
// A txid cached for such a block, and carried into the next generation by
// index_adopt_txid_cache, would then name a transaction that is no longer
// at that position.
txid_cacheable :: proc(idx: ^Index, height: u32) -> bool {
	if int(height) + int(idx.cfg.horizon) >= len(idx.chain) {
		return false
	}
	if idx.recent != nil && len(idx.recent.blocks) > 0 && height >= idx.recent.blocks[0].height {
		return false
	}
	return true
}

// index_adopt_txid_cache moves a previous generation's txid cache into a
// freshly opened one.
//
// The daemon opens a new Index every time the tip moves, so without this the
// cache started empty roughly every ten minutes and nearly every address
// query paid full price — measured at 1.6s cold versus 0.25s warm on a
// 1,655-transaction address, because resolving a txid means reading (and, on
// a Core v28+ datadir, de-obfuscating ~2MB for) the block it lives in.
//
// Carrying the entries over is safe by an invariant the code already
// enforces: txid_cacheable only admits heights in the main body, and a
// reorg reaching into it is refused outright with Reorg_Too_Deep. Those
// (height, txnum) -> txid mappings can never change.
//
// Deliberately NOT carried: Index.hash_index. Block hashes above the horizon
// can be orphaned by an ordinary shallow reorg, so those entries can go
// stale — the horizon guard that makes the txid cache safe has no equivalent
// there.
index_adopt_txid_cache :: proc(new_idx: ^Index, old: ^Index) {
	if new_idx == nil || old == nil || new_idx == old {
		return
	}
	// Take them from the old generation rather than copying: it may still be
	// serving in-flight queries, which simply miss and recompute. Odin maps
	// carry their own allocator, so the new owner frees them correctly.
	sync.mutex_lock(&old.txid_cache_mu)
	cur := old.txid_cache
	prev := old.txid_cache_prev
	old.txid_cache = nil
	old.txid_cache_prev = nil
	sync.mutex_unlock(&old.txid_cache_mu)

	sync.mutex_lock(&new_idx.txid_cache_mu)
	delete(new_idx.txid_cache)
	delete(new_idx.txid_cache_prev)
	new_idx.txid_cache = cur
	new_idx.txid_cache_prev = prev
	sync.mutex_unlock(&new_idx.txid_cache_mu)

	// The per-block cache is keyed by block hash, so both generations can
	// go on using the same one. new_idx is not published yet: nothing
	// else reads this field.
	if old.block_txs != nil && new_idx.block_txs != old.block_txs {
		block_txs_cache_release(new_idx.block_txs)
		new_idx.block_txs = block_txs_cache_retain(old.block_txs)
	}
	// Summaries check themselves against the chain on every use, so they
	// too are good for any generation.
	if old.txlocs != nil && new_idx.txlocs != old.txlocs {
		txloc_cache_release(new_idx.txlocs)
		new_idx.txlocs = txloc_cache_retain(old.txlocs)
	}
	if old.prevouts != nil && new_idx.prevouts != old.prevouts {
		prevout_cache_release(new_idx.prevouts)
		new_idx.prevouts = prevout_cache_retain(old.prevouts)
	}
	if old.compact_histories != nil && new_idx.compact_histories != nil && new_idx.compact_histories != old.compact_histories {
		compact_history_cache_release(new_idx.compact_histories)
		new_idx.compact_histories = compact_history_cache_retain(old.compact_histories)
	}
	if old.summaries != nil && new_idx.summaries != old.summaries {
		addr_summary_cache_release(new_idx.summaries)
		new_idx.summaries = addr_summary_cache_retain(old.summaries)
	}
}

index_open :: proc(
	cfg: Config,
	allocator := context.allocator,
	tier: ^Recent_Tier = nil, // optional, taken over (also on failure): the tier already loaded
	chain: []Stored_Header = nil, // optional, taken over likewise: the chain, instead of headers.dat
) -> (
	idx: ^Index,
	err: Error,
) {
	cfg := config_fill_defaults(cfg)
	if ferr := format_check(cfg); ferr != nil {
		recent_close(tier)
		delete(chain, allocator)
		return nil, ferr
	}
	idx = new(Index, allocator)
	idx.recent = tier
	idx.chain = chain
	idx.cfg = cfg
	idx.allocator = allocator
	idx.file_index = make(map[u32]int, allocator)
	idx.txid_cache = make(map[u64][32]u8, allocator)
	idx.txid_cache_prev = make(map[u64][32]u8, allocator)
	idx.block_txs = block_txs_cache_make(allocator)
	idx.summaries = addr_summary_cache_make(allocator)
	if cfg.compact {
		idx.compact_histories = compact_history_cache_make(allocator)
	}
	// A store that is damaged beyond its header is not a reason to refuse
	// to serve: without it every lookup reads the block, as before.
	if ts, terr := txid_store_open(cfg.index_dir, false, allocator); terr == nil {
		idx.txids = ts
	} else {
		log.errorf("hugin: txid store unusable (%v); serving without it", terr)
	}
	idx.prevouts = prevout_cache_make(allocator)
	idx.txlocs = txloc_cache_make(allocator)
	idx.refs = 1
	idx.compact = cfg.compact
	defer if err != nil {
		index_close(idx)
		idx = nil
	}

	// Everything here opens read-only. An Index is a query handle, and a
	// query must never change the index: it may be running beside a
	// daemon (the CLI falls back to a direct open when the socket does
	// not answer in time), where "cleaning up" would delete run files the
	// daemon has written and not yet committed.
	idx.db_history = munin.db_open(fmt.tprintf("%s/history", cfg.index_dir), allocator, true, cfg.cache_bytes) or_return
	idx.db_txloc = munin.db_open(fmt.tprintf("%s/txloc", cfg.index_dir), allocator, true, cfg.cache_bytes) or_return
	idx.db_spends = munin.db_open(fmt.tprintf("%s/spends", cfg.index_dir), allocator, true, cfg.cache_bytes) or_return
	if idx.chain == nil {
		idx.chain = headers_store_read(cfg.index_dir, allocator) or_return
	}

	idx.files = blkfile_enumerate(cfg.datadir, allocator) or_return
	for &f, i in idx.files {
		idx.file_index[f.file_no] = i
	}

	// Attach the recent tier so queries include blocks inside the horizon.
	if idx.recent == nil {
		idx.recent = recent_open(cfg.index_dir, allocator, true) or_return
	}
	index_reconcile_tier(idx) or_return
	return idx, nil
}

// index_reconcile_tier makes the main body and the tier disjoint and
// complete for this reader, or refuses.
//
// A reader can open the index at any moment in a writer's cycle, or after
// one that died. Three states matter:
//  - a promotion committed blocks to the main body that the log still
//    holds: those blocks would be seen twice (an error from the merge on
//    an exact index, a silently doubled amount on a compact one), so they
//    are hidden from this reader's tier;
//  - a promotion got through only some keyspaces: no consistent view
//    exists until the writer finishes it — refuse;
//  - the tier stops short of the checkpoint (or is gone): blocks the
//    chain says are indexed have no rows — refuse.
@(private = "file")
index_reconcile_tier :: proc(idx: ^Index) -> (err: Error) {
	cp_height, _, cperr := checkpoint_read(idx.cfg.index_dir)
	if cperr != nil {
		return nil // no checkpoint: nothing to hold the tier to
	}
	if len(idx.recent.blocks) == 0 {
		if int(cp_height) >= len(idx.chain) {
			return nil
		}
		found := block_in_main_body(&idx.chain[cp_height], idx.files, idx.file_index, idx.db_txloc, idx.compact) or_return
		if !found {
			log.errorf(
				"hugin: index at %s has no rows for its newest blocks (recent.log is missing or damaged); run `hrafnar catchup` to restore them",
				idx.cfg.index_dir,
			)
			return Corruption.Truncated
		}
		return nil
	}

	st := promotion_state(idx.recent, idx.db_history, idx.db_txloc, idx.db_spends, idx.compact) or_return
	if !promotion_consistent(st) {
		log.errorf(
			"hugin: index at %s is in the middle of a promotion (or one was interrupted); retry, or run `hrafnar catchup` to finish it",
			idx.cfg.index_dir,
		)
		return Usage_Error.Not_Synced
	}
	if target := promotion_target(st); target >= 0 {
		recent_close(idx.recent)
		idx.recent = nil
		idx.recent = recent_open(idx.cfg.index_dir, idx.allocator, true, target) or_return
	}
	if n := len(idx.recent.blocks); n > 0 && idx.recent.blocks[n - 1].height < cp_height {
		log.errorf(
			"hugin: index at %s: the recent tier ends at height %d but the checkpoint is at %d; run `hrafnar catchup` to restore the missing blocks",
			idx.cfg.index_dir,
			idx.recent.blocks[n - 1].height,
			cp_height,
		)
		return Corruption.Truncated
	}
	return nil
}

index_close :: proc(idx: ^Index) {
	if idx == nil {return}
	if idx.recent != nil {recent_close(idx.recent)}
	if idx.db_history != nil {munin.db_close(idx.db_history)}
	if idx.db_txloc != nil {munin.db_close(idx.db_txloc)}
	if idx.db_spends != nil {munin.db_close(idx.db_spends)}
	delete(idx.chain, idx.allocator)
	if idx.files != nil {blkfiles_destroy(idx.files, idx.allocator)}
	delete(idx.file_index)
	delete(idx.txid_cache)
	delete(idx.txid_cache_prev)
	delete(idx.hash_index)
	block_txs_cache_release(idx.block_txs)
	addr_summary_cache_release(idx.summaries)
	compact_history_cache_release(idx.compact_histories)
	txid_store_close(idx.txids)
	prevout_cache_release(idx.prevouts)
	txloc_cache_release(idx.txlocs)
	free(idx, idx.allocator)
}

index_tip_height :: proc(idx: ^Index) -> int {
	return len(idx.chain) - 1
}

// index_acquire/index_release: worker threads hold a generation across
// daemon refreshes; the last release closes it.
index_acquire :: proc(idx: ^Index) {
	sync.atomic_add(&idx.refs, 1)
}

index_release :: proc(idx: ^Index) {
	if sync.atomic_sub(&idx.refs, 1) == 1 {
		index_close(idx)
	}
}

// Index_Slot publishes the current generation to worker threads.
Index_Slot :: struct {
	mu:  sync.Mutex,
	cur: ^Index,
}

index_slot_get :: proc(slot: ^Index_Slot) -> ^Index {
	sync.mutex_lock(&slot.mu)
	idx := slot.cur
	index_acquire(idx)
	sync.mutex_unlock(&slot.mu)
	return idx
}

index_slot_swap :: proc(slot: ^Index_Slot, new_idx: ^Index) {
	sync.mutex_lock(&slot.mu)
	old := slot.cur
	slot.cur = new_idx
	sync.mutex_unlock(&slot.mu)
	if old != nil {
		index_release(old)
	}
}

// index_map_file serializes lazy mmaps; the mapping is immutable after.
index_map_file :: proc(idx: ^Index, f: ^Blk_File) -> Error {
	sync.mutex_lock(&idx.files_mu)
	defer sync.mutex_unlock(&idx.files_mu)
	return blkfile_map(f)
}

// ---------------------------------------------------------------------------

// history_iter_make opens a merging iterator over the scripthash's bucket
// of the history keyspace (the prefix determines the bucket, so no other
// run can hold its rows), plus the recent tier when attached. The cursor
// must outlive the iterator (stack allocation at the call site is fine).
history_iter_make :: proc(idx: ^Index, sh: [32]u8, cur: ^Recent_Cursor) -> ^munin.Iter {
	sh := sh
	bucket, _ := munin.bucket_of(sh[:], idx.db_history.cfg.bucket_bits)
	// Every caller reads this scripthash's rows and nothing else, so runs
	// whose filter rules the scripthash out are skipped.
	it := munin.iter_make_bucket(idx.db_history, bucket, idx.allocator, sh[:])
	if idx.recent != nil {
		cur.rt = idx.recent
		munin.iter_add_source(it, recent_history_source(cur))
	}
	return it
}

// query_balance computes sum(funding) - sum(spends) over the scripthash's
// prefix scan. O(history length).
query_balance :: proc(idx: ^Index, sh: [32]u8) -> (balance: i64, err: Error) {
	if idx.compact {
		resolved := c_history_resolved(idx, sh, 0, -1, context.temp_allocator) or_return
		for &r in resolved {
			if r.entry.direction == DIRECTION_FUNDING {
				balance += i64(r.entry.amount)
			} else {
				balance -= i64(r.entry.amount)
			}
		}
		return balance, nil
	}
	// The totals are remembered for histories of any size worth it, and
	// brought up to date from the rows added since (addr_summary.odin).
	s := addr_summary(idx, sh) or_return
	return i64(s.funded_sum) - i64(s.spent_sum), nil
}

History_Entry :: struct {
	height:    u32,
	txnum:     u32,
	direction: u8,
	io_index:  u32,
	amount:    u64,
}

// query_history returns the address's rows in chronological order,
// starting at from_height. limit (negative = all) is where it stops taking
// new heights: the height it is reached in is always returned whole. The
// only cursor a caller has is a height, so a page cut inside one could not
// be continued — asking again from that height repeats rows, from the next
// one drops the rest of it.
query_history :: proc(
	idx: ^Index,
	sh: [32]u8,
	from_height: u32 = 0,
	limit: int = -1,
	allocator := context.allocator,
) -> (
	entries: []History_Entry,
	err: Error,
) {
	if idx.compact {
		// Exact-row iteration does not exist on a compact index; the
		// resolved variant recovers everything from the chain.
		return nil, Usage_Error.Bad_Config
	}
	sh := sh
	cur: Recent_Cursor
	it := history_iter_make(idx, sh, &cur)
	defer {
		munin.iter_close(it)
		free(it, idx.allocator)
	}

	out := make([dynamic]History_Entry, allocator)
	defer if err != nil {delete(out)}

	seek: [36]byte
	copy(seek[0:32], sh[:])
	put_u32be(seek[32:], from_height)
	munin.iter_seek(it, seek[:]) or_return

	for munin.iter_valid(it) {
		key := munin.iter_key(it)
		if !bytes.has_prefix(key, sh[:]) {
			break
		}
		row := history_key_decode(key)
		if limit >= 0 && len(out) >= limit && (len(out) == 0 || out[len(out) - 1].height != row.height) {
			break
		}
		inline_charge(1) or_return
		append(
			&out,
			History_Entry {
				height    = row.height,
				txnum     = row.txnum,
				direction = row.direction,
				io_index  = row.io_index,
				amount    = history_value_decode(munin.iter_value(it)),
			},
		)
		munin.iter_next(it) or_return
	}
	return out[:], nil
}

Resolved_History_Entry :: struct {
	entry: History_Entry,
	txid:  [32]u8,
}

// query_history_resolved is query_history plus txid resolution. Entries
// arrive sorted by (height, txnum), so each distinct height costs exactly
// one block read, walked forward once.
query_history_resolved :: proc(
	idx: ^Index,
	sh: [32]u8,
	from_height: u32 = 0,
	limit: int = -1,
	allocator := context.allocator,
	// Only the rows that fund the address. The unspent-output listing
	// throws the spending rows away, and resolving a txid costs a block
	// read wherever the cache misses.
	funding_only := false,
	// With funding_only on an exact index: how many of the rows thrown
	// away spent an output of each amount (see query_utxos).
	spends_by_amount: ^map[u64]int = nil,
) -> (
	out: []Resolved_History_Entry,
	err: Error,
) {
	if idx.compact {
		// Nothing to save here: a compact row has to be checked against
		// its block whichever direction it claims.
		all := c_history_resolved(idx, sh, from_height, limit, allocator) or_return
		if funding_only {
			n := 0
			for &r in all {
				if r.entry.direction == DIRECTION_FUNDING {
					all[n] = r
					n += 1
				}
			}
			all = all[:n]
		}
		return all, nil
	}
	entries := query_history(idx, sh, from_height, limit, context.temp_allocator) or_return
	if funding_only {
		n := 0
		for &e in entries {
			if e.direction == DIRECTION_FUNDING {
				entries[n] = e
				n += 1
			} else if spends_by_amount != nil {
				spends_by_amount[e.amount] += 1
			}
		}
		entries = entries[:n]
	}
	out = make([]Resolved_History_Entry, len(entries), allocator)
	// Never hand back a slice that has just been freed: callers that log
	// len(out) or iterate before checking err would read freed memory.
	defer if err != nil {
		delete(out, allocator)
		out = nil
	}

	// One scratch buffer for the whole scan. On XOR-obfuscated datadirs
	// (Core v28+) every block read COPIES the block here — allocating per
	// height instead would burn ~2MB per distinct height and OOM-kill the
	// process on a deep address. (Plain datadirs read zero-copy, which is
	// why synthetic tests never saw this.)
	scratch := make([dynamic]byte, context.temp_allocator)
	// Cache pass: resolve what we can without touching a block, under one
	// hold of the cache's lock. Taking it once per entry made a history of
	// a few hundred entries mostly lock traffic between the workers.
	hits := make([]bool, len(entries), context.temp_allocator)
	sync.mutex_lock(&idx.txid_cache_mu)
	for &en, k in entries {
		if id, hit := txid_cache_get_locked(idx, en.height, en.txnum); hit {
			out[k] = Resolved_History_Entry{entry = en, txid = id}
			hits[k] = true
		}
	}
	sync.mutex_unlock(&idx.txid_cache_mu)

	i := 0
	for i < len(entries) {
		height := entries[i].height
		if int(height) >= len(idx.chain) {
			return out, Corruption.Bad_Record
		}

		j := i
		all_cached := true
		for j < len(entries) && entries[j].height == height {
			all_cached &&= hits[j]
			j += 1
		}
		if all_cached {
			i = j
			continue
		}

		// A block inside the reorg horizon cannot use the (height, txnum)
		// cache, and an address active in the last hundred blocks used to
		// pay a walk of each of them on every request. Such a block's
		// txids come from the per-block cache instead, which is keyed by
		// block hash. Older blocks use it when it holds them, and it
		// comes to hold the ones asked for repeatedly: building an
		// entry hashes the whole block, far more than the one
		// transaction wanted here (see block_txs_peek_or_warm).
		// The store answers for a block of the main body without touching
		// the block at all.
		if idx.txids != nil && txid_cacheable(idx, height) {
			if cerr := inline_charge(INLINE_COST_LOOKUP); cerr != nil {
				return out, cerr
			}
			hash := idx.chain[height].hash
			all := true
			for k in i ..< j {
				if hits[k] {continue}
				id, ok := txid_store_get(idx.txids, height, hash, entries[k].txnum)
				if !ok {
					all = false
					break
				}
				out[k] = Resolved_History_Entry{entry = entries[k], txid = id}
				hits[k] = true
			}
			if all {
				sync.mutex_lock(&idx.txid_cache_mu)
				for k in i ..< j {
					txid_cache_put_locked(idx, height, entries[k].txnum, out[k].txid)
				}
				sync.mutex_unlock(&idx.txid_cache_mu)
				i = j
				continue
			}
		}
		{
			e: ^Block_Txs
			cacheable := txid_cacheable(idx, height)
			if !cacheable {
				e = block_txs_get(idx, height) or_return
			} else {
				e = block_txs_peek_or_warm(idx, height) or_return
			}
			if e != nil {
				defer block_txs_release(e)
				for k in i ..< j {
					if hits[k] {continue}
					if int(entries[k].txnum) >= len(e.txids) {
						return out, Corruption.Bad_Record
					}
					out[k] = Resolved_History_Entry{entry = entries[k], txid = e.txids[entries[k].txnum]}
				}
				// What the walk below would remember, this remembers too:
				// otherwise the same request comes back here every time,
				// and the block cache's one lock is taken once per block
				// of the history by every worker at once.
				if cacheable {
					sync.mutex_lock(&idx.txid_cache_mu)
					for k in i ..< j {
						if !hits[k] {
							txid_cache_put_locked(idx, height, entries[k].txnum, out[k].txid)
						}
					}
					sync.mutex_unlock(&idx.txid_cache_mu)
				}
				i = j
				continue
			}
		}

		if cerr := inline_charge(INLINE_COST_BLOCK_WALK); cerr != nil {
			return out, cerr
		}
		hdr := &idx.chain[height]
		fi, fok := idx.file_index[hdr.file_no]
		if !fok {
			return out, Corruption.Truncated
		}
		f := &idx.files[fi]
		index_map_file(idx, f) or_return
		block := blk_payload_bytes(f, hdr.offset, hdr.length, &scratch) or_return

		// Walk hash-free; only target transactions get their txid computed
		// (and cached, when below the reorg horizon).
		it: Tx_Iter
		tx_iter_init(&it, block) or_return
		it.skip_txid = true
		cacheable := txid_cacheable(idx, height)
		cur_txnum := -1
		cur_raw: []byte
		cur_txid: [32]u8
		cur_hashed := false
		for i < j {
			target := int(entries[i].txnum)
			for cur_txnum < target {
				tx, ok := tx_iter_next(&it)
				if !ok {
					if it.err != nil {
						return out, it.err
					}
					// The index names a txnum past the block's end.
					return out, Corruption.Bad_Record
				}
				cur_txnum = it.index - 1
				cur_raw = tx.raw
				cur_hashed = false
			}
			if !cur_hashed {
				if hits[i] {
					cur_txid = out[i].txid
				} else {
					ptx, _ := tx_parse(cur_raw, cur_txnum == 0)
					cur_txid = ptx.txid
					if cacheable {
						txid_cache_put(idx, height, u32(cur_txnum), cur_txid)
					}
				}
				cur_hashed = true
			}
			out[i] = Resolved_History_Entry {
				entry = entries[i],
				txid  = cur_txid,
			}
			i += 1
		}
	}
	return out, nil
}

Utxo :: struct {
	txid:   [32]u8,
	vout:   u32,
	height: u32,
	amount: u64,
}

// query_utxos lists the address's unspent outputs: every funding entry
// whose outpoint has no row in the spends keyspace (main body or recent
// tier). sum(utxos) always equals query_balance.
query_utxos :: proc(
	idx: ^Index,
	sh: [32]u8,
	allocator := context.allocator,
) -> (
	utxos: []Utxo,
	err: Error,
) {
	return query_utxos_impl(idx, sh, allocator, true)
}

// query_utxos_by_lookup is query_utxos with every output looked up in the
// spends keyspace, whatever the history says. The tests hold the two
// against each other.
query_utxos_by_lookup :: proc(
	idx: ^Index,
	sh: [32]u8,
	allocator := context.allocator,
) -> (
	utxos: []Utxo,
	err: Error,
) {
	return query_utxos_impl(idx, sh, allocator, false)
}

// Spends-keyspace lookups query_utxos has made on this thread. For tests.
@(thread_local)
utxo_spend_lookups: u64

@(private = "file")
query_utxos_impl :: proc(
	idx: ^Index,
	sh: [32]u8,
	allocator: runtime.Allocator,
	infer: bool,
) -> (
	utxos: []Utxo,
	err: Error,
) {
	// An input that spends one of this script's outputs writes two rows in
	// the same step: the spend row in the spends keyspace, and a spend row
	// in this script's own history carrying the amount of the output it
	// spent. An outpoint is spent at most once, so the history's spend
	// rows of one amount pair off with distinct funding rows of that
	// amount, and two cases are decided without looking anything up:
	//
	//   no spend row of an amount          every output of it is unspent
	//   as many spend rows as funding rows every output of it is spent
	//
	// Anything between is looked up as before — one seek into the spends
	// keyspace per output, each landing somewhere else in it, which is
	// what a first listing of a busy address used to spend seconds on for
	// every output it had ever received. More spend rows than funding
	// rows cannot happen; it is looked up too rather than trusted.
	//
	// A compact index's rows carry no amount, and it has its own answer
	// below.
	spends: map[u64]int
	spends.allocator = context.temp_allocator
	counting := infer && !idx.compact
	resolved := query_history_resolved(
		idx,
		sh,
		0,
		-1,
		context.temp_allocator,
		funding_only = true,
		spends_by_amount = counting ? &spends : nil,
	) or_return

	out := make([dynamic]Utxo, allocator)
	defer if err != nil {delete(out)}

	// Funding rows of each amount some spend row names.
	funded: map[u64]int
	funded.allocator = context.temp_allocator
	if counting && len(spends) > 0 {
		for &r in resolved {
			if r.entry.amount in spends {
				funded[r.entry.amount] += 1
			}
		}
	}

	// A compact index knows which of the script's outputs the main body
	// spends from verifying its history (compact_history.odin); only the
	// recent tier is left to ask, and that is in memory.
	snap: ^Compact_History
	have_spent := false
	if idx.compact {
		snap, have_spent = c_history_snapshot(idx, sh) or_return
	}
	defer compact_history_release(snap)

	key: [SPENDS_KEY_LEN]byte
	for &r in resolved {
		if r.entry.direction != DIRECTION_FUNDING {
			continue
		}
		if have_spent {
			copy(key[0:32], r.txid[:])
			put_u32be(key[32:], r.entry.io_index)
			if snap != nil && key in snap.spent {
				continue
			}
			if idx.recent != nil {
				if _, tier_spent := recent_lookup_spend(idx.recent, key); tier_spent {
					continue
				}
			}
		} else {
			if counting {
				n_spent := spends[r.entry.amount]
				if n_spent == 0 {
					append(
						&out,
						Utxo{txid = r.txid, vout = r.entry.io_index, height = r.entry.height, amount = r.entry.amount},
					)
					continue
				}
				if n_spent == funded[r.entry.amount] {
					continue
				}
			}
			utxo_spend_lookups += 1
			copy(key[0:32], r.txid[:])
			put_u32be(key[32:], r.entry.io_index)
			_, spent := spends_lookup(idx, key) or_return
			if spent {
				continue
			}
		}
		append(
			&out,
			Utxo {
				txid   = r.txid,
				vout   = r.entry.io_index,
				height = r.entry.height,
				amount = r.entry.amount,
			},
		)
	}
	return out[:], nil
}

// query_header returns the stored header record at a height.
query_header :: proc(idx: ^Index, height: u32) -> (hdr: ^Stored_Header, ok: bool) {
	if int(height) >= len(idx.chain) {
		return nil, false
	}
	return &idx.chain[height], true
}

// spends_lookup probes the spends keyspace (main body, then recent tier).
spends_lookup :: proc(
	idx: ^Index,
	key: [SPENDS_KEY_LEN]byte,
) -> (
	sv: Spend_Value,
	found: bool,
	err: Error,
) {
	if cerr := inline_charge(INLINE_COST_LOOKUP); cerr != nil {
		err = cerr
		return
	}
	key := key
	if idx.compact {
		txid: [32]u8
		copy(txid[:], key[0:32])
		sv_c, cfound := c_spends_lookup(idx, txid, get_u32be(key[32:])) or_return
		if cfound {
			return sv_c, true, nil
		}
	} else {
		value, vfound, gerr := munin.db_get(idx.db_spends, key[:], context.temp_allocator)
		if gerr != nil {
			return {}, false, gerr
		}
		if vfound {
			return spends_value_decode(value), true, nil
		}
	}
	if idx.recent != nil {
		rspend, rfound := recent_lookup_spend(idx.recent, key)
		return rspend, rfound, nil
	}
	return {}, false, nil
}

// query_tx returns the raw transaction bytes — straight out of the
// mmapped blk file on plain datadirs, de-obfuscated into an internal
// scratch buffer on XORed ones. Borrowed either way: valid until the next
// query_tx call or index_close.
query_tx :: proc(
	idx: ^Index,
	txid: [32]u8,
	scratch: ^[dynamic]byte = nil, // caller-owned buffer; loops MUST pass one
) -> (
	raw: []byte,
	height: u32,
	found: bool,
	err: Error,
) {
	txid := txid
	loc, lfound := txloc_lookup(idx, txid) or_return
	if !lfound {
		return nil, 0, false, nil
	}

	fi, fok := idx.file_index[u32(loc.file_no)]
	if !fok {
		return nil, 0, false, Corruption.Truncated
	}
	f := &idx.files[fi]
	index_map_file(idx, f) or_return
	buf := scratch
	if buf == nil {
		buf = new([dynamic]byte, context.temp_allocator)
		buf^ = make([dynamic]byte, context.temp_allocator)
	}
	raw = blk_payload_bytes(f, loc.offset, loc.length, buf) or_return
	return raw, loc.height, true, nil
}

Outpoint_Spend :: struct {
	spender_txid: [32]u8,
	height:       u32,
	txnum:        u32,
	vin:          u32,
}

// index_output resolves a confirmed output to its scripthash and amount
// (used by the mempool tier to value the outputs unconfirmed transactions
// spend).
index_output :: proc(
	idx: ^Index,
	txid: [32]u8,
	vout: u32,
) -> (
	sh: [32]u8,
	amount: u64,
	found: bool,
	err: Error,
) {
	raw, _, tfound := query_tx(idx, txid) or_return
	if !tfound {
		return {}, 0, false, nil
	}
	tx, consumed := tx_parse(raw, false)
	if consumed == 0 {
		return {}, 0, false, Corruption.Bad_Transaction
	}
	oit: Tx_Output_Iter
	tx_output_iter_init(&oit, &tx)
	for {
		out, v, ok := tx_output_iter_next(&oit)
		if !ok {break}
		if u32(v) == vout {
			return scripthash(out.script), out.value, true, nil
		}
	}
	return {}, 0, false, nil
}

// query_outpoint answers "is this output spent, and by what." The spends
// keyspace stores only (height, txnum, vin); the spender's txid is
// recovered here with one block read.
query_outpoint :: proc(
	idx: ^Index,
	txid: [32]u8,
	vout: u32,
) -> (
	spend: Outpoint_Spend,
	found: bool,
	err: Error,
) {
	txid := txid
	key: [SPENDS_KEY_LEN]byte
	copy(key[0:32], txid[:])
	put_u32be(key[32:], vout)

	sv, sfound := spends_lookup(idx, key) or_return
	if !sfound {
		return {}, false, nil
	}

	spender := resolve_txid_at(idx, sv.height, sv.txnum) or_return
	return Outpoint_Spend {
			spender_txid = spender,
			height       = sv.height,
			txnum        = sv.txnum,
			vin          = sv.vin,
		},
		true,
		nil
}

// txloc_lookup resolves a full txid to its location: recent tier first
// (exact rows), then the main body — direct get on exact indexes, a
// verified prefix scan on compact ones.
txloc_lookup :: proc(idx: ^Index, txid: [32]u8) -> (loc: Txloc_Value, found: bool, err: Error) {
	txid := txid
	inline_charge(INLINE_COST_LOOKUP) or_return
	if idx.recent != nil {
		if rloc, rfound := recent_lookup_txloc(idx.recent, txid); rfound {
			return rloc, true, nil
		}
	}
	if idx.compact {
		return c_txloc_scan(idx.db_txloc, idx.files, idx.file_index, &idx.files_mu, txid)
	}
	if cloc, hit := txloc_cache_get(idx.txlocs, idx.chain, txid); hit {
		return cloc, true, nil
	}
	value, vfound, gerr := munin.db_get(idx.db_txloc, txid[:], context.temp_allocator)
	if gerr != nil {
		return {}, false, gerr
	}
	if !vfound {
		return {}, false, nil
	}
	loc = txloc_value_decode(value)
	txloc_cache_put(idx.txlocs, idx.chain, txid, loc)
	return loc, true, nil
}

// resolve_txid_at reads the block at a height and walks to the txnum-th
// transaction. An index that names a (height, txnum) that does not exist
// is corrupt — that must surface, never be guessed around.
resolve_txid_at :: proc(idx: ^Index, height: u32, txnum: u32) -> (txid: [32]u8, err: Error) {
	if id, hit := txid_cache_get(idx, height, txnum); hit {
		return id, nil
	}
	if int(height) >= len(idx.chain) {
		return {}, Corruption.Bad_Record
	}
	if idx.txids != nil && txid_cacheable(idx, height) {
		if id, ok := txid_store_get(idx.txids, height, idx.chain[height].hash, txnum); ok {
			txid_cache_put(idx, height, txnum, id)
			return id, nil
		}
	}
	{
		// See query_history_resolved for when the per-block cache is used.
		e: ^Block_Txs
		if !txid_cacheable(idx, height) {
			e = block_txs_get(idx, height) or_return
		} else {
			e = block_txs_peek_or_warm(idx, height) or_return
		}
		if e != nil {
			defer block_txs_release(e)
			if int(txnum) >= len(e.txids) {
				return {}, Corruption.Bad_Record
			}
			if txid_cacheable(idx, height) {
				txid_cache_put(idx, height, txnum, e.txids[txnum])
			}
			return e.txids[txnum], nil
		}
	}
	inline_charge(INLINE_COST_BLOCK_WALK) or_return
	hdr := &idx.chain[height]
	fi, fok := idx.file_index[hdr.file_no]
	if !fok {
		return {}, Corruption.Truncated
	}
	f := &idx.files[fi]
	index_map_file(idx, f) or_return
	scratch := make([dynamic]byte, context.temp_allocator)
	block := blk_payload_bytes(f, hdr.offset, hdr.length, &scratch) or_return

	it: Tx_Iter
	tx_iter_init(&it, block) or_return
	it.skip_txid = true
	for {
		tx, ok := tx_iter_next(&it)
		if !ok {break}
		if u32(it.index - 1) == txnum {
			ptx, _ := tx_parse(tx.raw, it.index - 1 == 0)
			if txid_cacheable(idx, height) {
				txid_cache_put(idx, height, txnum, ptx.txid)
			}
			return ptx.txid, nil
		}
	}
	if it.err != nil {
		return {}, it.err
	}
	return {}, Corruption.Bad_Record
}

// query_merkle builds the merkle branch proving a transaction's inclusion
// in its block (leaf-to-root, Bitcoin's duplicate-last rule for odd
// levels) and verifies the fold against the header's merkle root before
// returning — a proof this index cannot back is Corruption, not a guess.
query_merkle :: proc(
	idx: ^Index,
	txid: [32]u8,
	allocator := context.allocator,
) -> (
	height: u32,
	pos: u32,
	branch: [][32]u8,
	found: bool,
	err: Error,
) {
	txid := txid
	loc, lfound := txloc_lookup(idx, txid) or_return
	if !lfound {
		return 0, 0, nil, false, nil
	}
	height = loc.height
	if int(height) >= len(idx.chain) {
		return 0, 0, nil, false, Corruption.Bad_Record
	}
	// From the block's cached entry when there is one; else from the
	// stored txids and merkle nodes, which reads no block and costs a
	// few tens of microseconds (txid_store.odin); else by building the
	// entry. A block asked about a second time gets its entry built, so
	// proofs for a busy block come from memory.
	e: ^Block_Txs
	if idx.txids != nil {
		e = block_txs_peek_or_warm(idx, height) or_return
	}
	if e == nil && idx.txids != nil {
		inline_charge(INLINE_COST_BLOCK_WALK) or_return
		hdr := &idx.chain[height]
		mroot: [32]u8
		copy(mroot[:], hdr.raw[36:68])
		if p, br, ok := txid_store_proof(idx.txids, height, hdr.hash, mroot, txid, allocator); ok {
			return height, p, br, true, nil
		}
	}
	eerr: Error
	if e == nil {
		e, eerr = block_txs_get(idx, height)
	}
	if eerr != nil {
		return 0, 0, nil, false, eerr
	}
	defer block_txs_release(e)
	tpos := -1
	if !idx.compact && loc.offset >= idx.chain[height].offset {
		// The row says where the transaction's bytes start.
		if p, ok := block_txs_position(e, loc.offset - idx.chain[height].offset); ok && e.txids[p] == txid {
			tpos = p
		}
	}
	if tpos < 0 {
		for &id, i in e.txids {
			if id == txid {
				tpos = i
				break
			}
		}
	}
	if tpos < 0 {
		return 0, 0, nil, false, Corruption.Bad_Record
	}
	return height, u32(tpos), block_txs_branch(e, tpos, allocator), true, nil
}
