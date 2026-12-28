package hugin

// What a block's transactions are, worked out once: every txid, where each
// transaction's bytes start, and the upper part of the merkle tree.
//
// Three kinds of request need this and used to recompute it from the block
// file every time — hashing every transaction in the block for one merkle
// proof, for one page of a block's transactions, or for the txid of one
// history entry in a block still inside the reorg horizon.
//
// Entries are keyed by BLOCK HASH, not height. A hash names one block for
// good, so an entry can never describe the wrong transactions after a
// reorg, and the cache is shared by every index generation without the
// horizon reasoning the (height, txnum) txid cache needs.

import "base:runtime"
import "core:sync"

// About 38 bytes per transaction: this is roughly two weeks of full blocks.
BLOCK_TXS_CACHE_BYTES :: 256 << 20

// Merkle levels below this one are not kept; a proof recomputes the few
// nodes it needs from the txids (11 hashes at most). Keeping every level
// would double an entry for nothing measurable.
@(private = "file")
MERKLE_STORED_FROM :: 4

Block_Txs :: struct {
	refs:      int, // atomic: the cache holds one, every user one
	txids:     [][32]u8,
	// len(txids)+1: transaction i is payload[offsets[i]:offsets[i+1]].
	// Filled in when the entry is built by walking the block; an entry
	// built from stored txids (txid_store.odin) has not read the block at
	// all, and gets them the first time something asks where a
	// transaction is (block_txs_offsets). Read only through that.
	offsets:     []u32,
	has_offsets: bool, // atomic
	offsets_mu:  sync.Mutex,
	upper:     [][32]u8, // merkle levels MERKLE_STORED_FROM.., concatenated, root last
	bytes:     int,
	allocator: runtime.Allocator,
}

Block_Txs_Cache :: struct {
	refs:       int, // atomic: one per Index sharing it
	mu:         sync.Mutex,
	// Two generations: inserts go to the current one; when it holds half
	// the budget the previous one is dropped and the current becomes it.
	// A hit in the previous generation moves the entry forward.
	cur:        map[[32]u8]^Block_Txs,
	prev:       map[[32]u8]^Block_Txs,
	cur_bytes:  int,
	budget:     int,
	// Blocks lately asked for and not held, by the first bytes of their
	// hash: see block_txs_peek_or_warm.
	missed:     [BLOCK_TXS_MISS_SLOTS]u64,
	allocator:  runtime.Allocator,
}

block_txs_cache_make :: proc(allocator := context.allocator, budget := BLOCK_TXS_CACHE_BYTES) -> ^Block_Txs_Cache {
	c := new(Block_Txs_Cache, allocator)
	c.refs = 1
	c.budget = budget
	c.allocator = allocator
	c.cur = make(map[[32]u8]^Block_Txs, allocator)
	c.prev = make(map[[32]u8]^Block_Txs, allocator)
	return c
}

block_txs_cache_retain :: proc(c: ^Block_Txs_Cache) -> ^Block_Txs_Cache {
	sync.atomic_add(&c.refs, 1)
	return c
}

block_txs_cache_release :: proc(c: ^Block_Txs_Cache) {
	if c == nil || sync.atomic_sub(&c.refs, 1) != 1 {
		return
	}
	for _, e in c.cur {block_txs_release(e)}
	for _, e in c.prev {block_txs_release(e)}
	delete(c.cur)
	delete(c.prev)
	free(c, c.allocator)
}

block_txs_release :: proc(e: ^Block_Txs) {
	if e == nil || sync.atomic_sub(&e.refs, 1) != 1 {
		return
	}
	delete(e.txids, e.allocator)
	delete(e.offsets, e.allocator)
	delete(e.upper, e.allocator)
	free(e, e.allocator)
}

@(private = "file")
block_txs_cache_find :: proc(c: ^Block_Txs_Cache, hash: [32]u8) -> ^Block_Txs {
	sync.mutex_lock(&c.mu)
	defer sync.mutex_unlock(&c.mu)
	if e, ok := c.cur[hash]; ok {
		sync.atomic_add(&e.refs, 1)
		return e
	}
	if e, ok := c.prev[hash]; ok {
		delete_key(&c.prev, hash)
		block_txs_cache_insert_locked(c, hash, e) // the cache's reference moves with it
		sync.atomic_add(&e.refs, 1)
		return e
	}
	return nil
}

// Takes over one reference to e.
@(private = "file")
block_txs_cache_insert_locked :: proc(c: ^Block_Txs_Cache, hash: [32]u8, e: ^Block_Txs) {
	if c.cur_bytes > 0 && c.cur_bytes + e.bytes > c.budget / 2 {
		for _, old in c.prev {block_txs_release(old)}
		delete(c.prev)
		c.prev = c.cur
		c.cur = make(map[[32]u8]^Block_Txs, c.allocator)
		c.cur_bytes = 0
	}
	c.cur[hash] = e
	c.cur_bytes += e.bytes
}

// block_txs_peek returns the block's entry only if it is already cached.
// The caller releases it.
block_txs_peek :: proc(idx: ^Index, height: u32) -> ^Block_Txs {
	if idx.block_txs == nil || int(height) >= len(idx.chain) {
		return nil
	}
	return block_txs_cache_find(idx.block_txs, idx.chain[height].hash)
}

BLOCK_TXS_MISS_SLOTS :: 1024

// block_txs_peek_or_warm is for a caller that wants one transaction id of
// a block in the main body. Walking the block to that transaction is the
// cheaper way to get one; building the block's entry hashes every
// transaction in it. But the walk is paid again for every id wanted from
// that block, and blocks are asked for in runs — a wallet's addresses, a
// batch of subscriptions: 1,800 clients subscribing to 20 scripts each
// spent nearly all of a second walking the same blocks again and again.
// So: the first time a block is missed it is only noted and nil is
// returned (walk it); a block missed again while still among the last
// noted gets its entry built.
block_txs_peek_or_warm :: proc(idx: ^Index, height: u32) -> (e: ^Block_Txs, err: Error) {
	c := idx.block_txs
	if c == nil || int(height) >= len(idx.chain) {
		return nil, nil
	}
	hash := idx.chain[height].hash
	if hit := block_txs_cache_find(c, hash); hit != nil {
		return hit, nil
	}
	tag := u64((^u64le)(raw_data(hash[:8]))^) | 1 // never the empty slot's zero
	sync.mutex_lock(&c.mu)
	slot := &c.missed[(tag >> 1) & (BLOCK_TXS_MISS_SLOTS - 1)]
	again := slot^ == tag
	slot^ = tag
	sync.mutex_unlock(&c.mu)
	if !again {
		return nil, nil
	}
	return block_txs_get(idx, height)
}

// block_txs_get returns the block's entry, reading and hashing the block
// if it is not cached. The transactions are checked against the header's
// merkle root before anything is kept or returned. The caller releases it.
block_txs_get :: proc(idx: ^Index, height: u32) -> (e: ^Block_Txs, err: Error) {
	if int(height) >= len(idx.chain) {
		return nil, Corruption.Bad_Record
	}
	hdr := &idx.chain[height]
	if idx.block_txs != nil {
		if hit := block_txs_cache_find(idx.block_txs, hdr.hash); hit != nil {
			return hit, nil
		}
	}

	// Reading and hashing a whole block is a worker's job.
	inline_refuse() or_return

	allocator := idx.allocator
	e = new(Block_Txs, allocator)
	e.allocator = allocator
	e.refs = 1
	defer if err != nil {
		block_txs_release(e)
		e = nil
	}

	// With the txids on disk the block is not read at all here: the
	// hashing, nearly all of the cost, is skipped, and so is the walk
	// that finds where each transaction starts, until something asks.
	// The merkle root below is checked either way, so stored txids are
	// held to the header exactly as computed ones are.
	stored := false
	if count, has := txid_store_count(idx.txids, height, hdr.hash); has {
		e.txids = make([][32]u8, count, allocator)
		stored = txid_store_block(idx.txids, height, hdr.hash, e.txids)
		if !stored {
			delete(e.txids, allocator)
			e.txids = nil
		}
	}
	if !stored {
		fi, fok := idx.file_index[hdr.file_no]
		if !fok {
			return e, Corruption.Truncated
		}
		f := &idx.files[fi]
		index_map_file(idx, f) or_return
		scratch := make([dynamic]byte, context.temp_allocator)
		block := blk_payload_bytes(f, hdr.offset, hdr.length, &scratch) or_return

		it: Tx_Iter
		tx_iter_init(&it, block) or_return
		e.txids = make([][32]u8, it.count, allocator)
		e.offsets = make([]u32, it.count + 1, allocator)
		n := 0
		for {
			tx, ok := tx_iter_next(&it)
			if !ok {break}
			e.txids[n] = tx.txid
			e.offsets[n] = tx.offset
			n += 1
		}
		if it.err != nil {
			return e, it.err
		}
		if n != it.count {
			return e, Corruption.Bad_Transaction
		}
		e.offsets[n] = u32(it.pos)
		e.has_offsets = true
	}
	if len(e.txids) == 0 {
		return e, Corruption.Bad_Transaction
	}

	// The merkle tree, level by level; levels from MERKLE_STORED_FROM up
	// are kept. Bitcoin pairs an odd level's last node with itself.
	upper := make([dynamic][32]u8, context.temp_allocator)
	level := e.txids
	for depth := 1; len(level) > 1; depth += 1 {
		next := make([][32]u8, (len(level) + 1) / 2, context.temp_allocator)
		for i in 0 ..< len(next) {
			a := &level[2 * i]
			b := &level[min(2 * i + 1, len(level) - 1)]
			next[i] = sha256d_parts({a[:], b[:]})
		}
		if depth >= MERKLE_STORED_FROM {
			append(&upper, ..next)
		}
		level = next
	}
	mroot: [32]u8
	copy(mroot[:], hdr.raw[36:68])
	if level[0] != mroot {
		return e, Corruption.Bad_Merkle_Root
	}
	e.upper = make([][32]u8, len(upper), allocator)
	copy(e.upper, upper[:])
	// The offsets are counted whether or not they are there yet.
	e.bytes = size_of(Block_Txs) + 32 * len(e.txids) + 4 * (len(e.txids) + 1) + 32 * len(e.upper)

	if idx.block_txs != nil {
		c := idx.block_txs
		sync.mutex_lock(&c.mu)
		if other, raced := c.cur[hdr.hash]; raced {
			// Another request built the same block meanwhile: use that one.
			sync.atomic_add(&other.refs, 1)
			sync.mutex_unlock(&c.mu)
			block_txs_release(e)
			return other, nil
		}
		if stale, had := c.prev[hdr.hash]; had {
			delete_key(&c.prev, hdr.hash)
			block_txs_release(stale)
		}
		sync.atomic_add(&e.refs, 1) // the cache's reference
		block_txs_cache_insert_locked(c, hdr.hash, e)
		sync.mutex_unlock(&c.mu)
	}
	return e, nil
}

// block_txs_offsets returns where each transaction of the block starts,
// walking the block for them (without hashing anything) if this entry
// was built from stored txids and nothing has asked before.
block_txs_offsets :: proc(idx: ^Index, height: u32, e: ^Block_Txs) -> (offsets: []u32, err: Error) {
	if sync.atomic_load(&e.has_offsets) {
		return e.offsets, nil
	}
	inline_refuse() or_return
	if int(height) >= len(idx.chain) {
		return nil, Corruption.Bad_Record
	}
	sync.mutex_lock(&e.offsets_mu)
	defer sync.mutex_unlock(&e.offsets_mu)
	if sync.atomic_load(&e.has_offsets) {
		return e.offsets, nil
	}
	hdr := &idx.chain[height]
	fi, fok := idx.file_index[hdr.file_no]
	if !fok {
		return nil, Corruption.Truncated
	}
	f := &idx.files[fi]
	index_map_file(idx, f) or_return
	scratch := make([dynamic]byte, context.temp_allocator)
	block := blk_payload_bytes(f, hdr.offset, hdr.length, &scratch) or_return
	it: Tx_Iter
	tx_iter_init(&it, block) or_return
	it.skip_txid = true
	if it.count != len(e.txids) {
		return nil, Corruption.Bad_Transaction
	}
	offs := make([]u32, it.count + 1, e.allocator)
	n := 0
	for {
		tx, ok := tx_iter_next(&it)
		if !ok {break}
		offs[n] = tx.offset
		n += 1
	}
	if it.err != nil || n != it.count {
		delete(offs, e.allocator)
		if it.err != nil {
			return nil, it.err
		}
		return nil, Corruption.Bad_Transaction
	}
	offs[n] = u32(it.pos)
	e.offsets = offs
	sync.atomic_store(&e.has_offsets, true)
	return offs, nil
}

// block_txs_position finds which transaction of the block starts at the
// given offset within the block payload.
block_txs_position :: proc(e: ^Block_Txs, offset: u32) -> (pos: int, found: bool) {
	if !sync.atomic_load(&e.has_offsets) {
		return 0, false // not walked yet: the caller looks the txid up instead
	}
	lo, hi := 0, len(e.txids)
	for lo < hi {
		mid := (lo + hi) / 2
		if e.offsets[mid] < offset {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo, lo < len(e.txids) && e.offsets[lo] == offset
}

// block_txs_raw returns the bytes of transaction txnum, reading (and on an
// obfuscated datadir decoding) only that transaction, not the block.
block_txs_raw :: proc(idx: ^Index, height: u32, e: ^Block_Txs, txnum: int, buf: ^[dynamic]byte) -> (raw: []byte, err: Error) {
	if txnum < 0 || txnum >= len(e.txids) || int(height) >= len(idx.chain) {
		return nil, Corruption.Bad_Record
	}
	hdr := &idx.chain[height]
	fi, fok := idx.file_index[hdr.file_no]
	if !fok {
		return nil, Corruption.Truncated
	}
	f := &idx.files[fi]
	index_map_file(idx, f) or_return
	offsets := block_txs_offsets(idx, height, e) or_return
	start, end := offsets[txnum], offsets[txnum + 1]
	if end < start || end > hdr.length {
		return nil, Corruption.Bad_Record
	}
	return blk_payload_bytes(f, hdr.offset + start, end - start, buf)
}

// block_txs_branch builds the merkle branch for the transaction at pos,
// leaf to root.
block_txs_branch :: proc(e: ^Block_Txs, pos: int, allocator := context.allocator) -> [][32]u8 {
	out := make([dynamic][32]u8, 0, 16, allocator)
	width := len(e.txids)
	p := pos
	for level := 0; width > 1; level += 1 {
		sib := p ~ 1
		if sib >= width {
			sib = p
		}
		append(&out, block_txs_node(e, level, sib))
		p >>= 1
		width = (width + 1) / 2
	}
	return out[:]
}

// The node at (level, i): a txid, a stored upper node, or — for the few
// levels in between — the hash of its two children.
@(private = "file")
block_txs_node :: proc(e: ^Block_Txs, level, i: int) -> [32]u8 {
	if level == 0 {
		return e.txids[i]
	}
	if level >= MERKLE_STORED_FROM {
		off := 0
		width := len(e.txids)
		for l in 1 ..= level {
			width = (width + 1) / 2
			if l >= MERKLE_STORED_FROM && l < level {
				off += width
			}
		}
		return e.upper[off + i]
	}
	below := len(e.txids)
	for _ in 1 ..< level {
		below = (below + 1) / 2
	}
	a := block_txs_node(e, level - 1, 2 * i)
	b := block_txs_node(e, level - 1, min(2 * i + 1, below - 1))
	return sha256d_parts({a[:], b[:]})
}
