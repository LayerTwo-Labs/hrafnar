package hugin

// Filling in the txid store (txid_store.odin) for blocks indexed before it
// existed, or while `txids = off`.
//
// Every main-body height without a record is read from its block file,
// its transactions hashed, and the record written — which checks the
// txids against the header's merkle root, so nothing is stored that the
// chain does not vouch for. Heights still in the recent tier are left
// alone: promotion writes those once a reorg can no longer replace them.
//
// It needs no writer lock and can run beside a serving daemon. It reads
// the index as any query does, and the only files it writes are the
// store's, whose appends are safe between processes. It can be stopped at
// any point and run again: it only ever does what is missing, and a
// record cut short by a crash fails its checksum and is done again.

import "core:log"
import "core:os"
import "core:sync"
import "core:thread"
import "core:time"

Txid_Backfill_Stats :: struct {
	stored:  int, // records written by this run
	present: int, // heights that already had one
	failed:  int, // blocks that could not be read or did not match their header
	pending: int, // heights not reached because the run was stopped
}

@(private = "file")
Backfill :: struct {
	idx:      ^Index,
	store:    ^Txid_Store,
	end:      u32, // heights below this are considered
	next:     u32, // atomic: next height to claim
	stored:   int, // atomic
	present:  int, // atomic
	failed:   int, // atomic
	txs:      int, // atomic
	finished: int, // atomic: workers done
	first:    Error,
	first_mu: sync.Mutex,
	stop:     ^bool,
}

@(private = "file")
backfill_stopped :: proc(b: ^Backfill) -> bool {
	return (b.stop != nil && sync.atomic_load(b.stop)) || stop_was_requested()
}

// txid_backfill_run writes the missing txid-store records of the index at
// cfg.index_dir. err is the first block failure, if any; the rest of the
// chain is still done.
txid_backfill_run :: proc(cfg: Config, stop: ^bool = nil, allocator := context.allocator) -> (stats: Txid_Backfill_Stats, err: Error) {
	idx := index_open(cfg, allocator) or_return
	defer index_close(idx)
	store := txid_store_open(idx.cfg.index_dir, true, allocator) or_return
	defer txid_store_close(store)

	b := Backfill {
		idx   = idx,
		store = store,
		stop  = stop,
	}
	// The main body: everything txid_cacheable admits, which is a prefix
	// of the chain.
	for int(b.end) < len(idx.chain) && txid_cacheable(idx, b.end) {
		b.end += 1
	}
	workers := idx.cfg.workers
	if workers <= 0 {
		workers = os.get_processor_core_count()
	}
	workers = max(workers, 1)
	log.infof("hugin: txid backfill: main body is heights 0..%d, %d workers", int(b.end) - 1, workers)

	threads := make([]^thread.Thread, workers, allocator)
	defer delete(threads, allocator)
	for &t, i in threads {
		t = thread.create(backfill_worker)
		t.init_context = context
		t.data = &b
		t.user_index = i
		thread.start(t)
	}
	started := time.tick_now()
	last_log := started
	for sync.atomic_load(&b.finished) < workers {
		time.sleep(50 * time.Millisecond)
		if time.tick_since(last_log) >= 10 * time.Second {
			last_log = time.tick_now()
			secs := time.duration_seconds(time.tick_since(started))
			log.infof(
				"hugin: txid backfill: height %d of %d, %d blocks stored (%.0f txs/s), %.0fs elapsed",
				min(sync.atomic_load(&b.next), b.end),
				b.end,
				sync.atomic_load(&b.stored),
				f64(sync.atomic_load(&b.txs)) / max(secs, 0.001),
				secs,
			)
		}
	}
	for t in threads {
		thread.join(t)
		thread.destroy(t)
	}

	stats.stored = b.stored
	stats.present = b.present
	stats.failed = b.failed
	stats.pending = int(b.end) - min(int(b.next), int(b.end))
	// Whatever was written is made durable, stopped or not.
	txid_store_sync(store) or_return
	dir_sync(idx.cfg.index_dir) or_return
	log.infof(
		"hugin: txid backfill: %d blocks stored (%d transactions), %d already there, %d failed, %d not reached, in %.1fs",
		stats.stored,
		b.txs,
		stats.present,
		stats.failed,
		stats.pending,
		time.duration_seconds(time.tick_since(started)),
	)
	return stats, b.first
}

@(private = "file")
backfill_worker :: proc(t: ^thread.Thread) {
	b := (^Backfill)(t.data)
	defer sync.atomic_add(&b.finished, 1)
	scratch := make([dynamic]byte)
	defer delete(scratch)
	ids := make([dynamic][32]u8)
	defer delete(ids)
	for !backfill_stopped(b) {
		height := sync.atomic_add(&b.next, 1) // the value before the add
		if height >= b.end {
			break
		}
		hdr := &b.idx.chain[height]
		if _, has := txid_store_count(b.store, height, hdr.hash); has {
			sync.atomic_add(&b.present, 1)
			continue
		}
		if berr := backfill_block(b, height, &scratch, &ids); berr != nil {
			if sync.atomic_add(&b.failed, 1) <= 8 {
				log.errorf("hugin: txid backfill: height %d not stored: %v", height, berr)
			}
			sync.mutex_lock(&b.first_mu)
			if b.first == nil {
				b.first = berr
			}
			sync.mutex_unlock(&b.first_mu)
			continue
		}
		sync.atomic_add(&b.stored, 1)
		sync.atomic_add(&b.txs, len(ids))
	}
}

@(private = "file")
backfill_block :: proc(b: ^Backfill, height: u32, scratch: ^[dynamic]byte, ids: ^[dynamic][32]u8) -> (err: Error) {
	idx := b.idx
	hdr := &idx.chain[height]
	fi, fok := idx.file_index[hdr.file_no]
	if !fok {
		return Corruption.Truncated
	}
	f := &idx.files[fi]
	index_map_file(idx, f) or_return
	block := blk_payload_bytes(f, hdr.offset, hdr.length, scratch) or_return
	it: Tx_Iter
	tx_iter_init(&it, block) or_return
	clear(ids)
	for {
		tx, ok := tx_iter_next(&it)
		if !ok {break}
		append(ids, tx.txid)
	}
	if it.err != nil {
		return it.err
	}
	if len(ids) != it.count {
		return Corruption.Bad_Transaction
	}
	// The put works the merkle tree out and refuses txids that do not
	// lead to the header's root.
	root: [32]u8
	copy(root[:], hdr.raw[36:68])
	return txid_store_put(b.store, height, hdr.hash, ids[:], &root)
}
