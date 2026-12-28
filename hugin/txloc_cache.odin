package hugin

// Where a transaction is, remembered by txid, for transactions found in
// the main body of an exact index.
//
// Every transaction fetched, every input whose previous output is shown
// and every history entry rendered starts with this lookup, and in the
// main body it is a bloom probe, an index search and a block decode.
//
// Unlike what a txid says about its own outputs, where it was mined can
// change: a remembered location carries the hash of the block it is in
// and is used only while the chain has that block at that height. The
// blocks in question are below the reorg horizon, where the index itself
// refuses to follow a reorg, so the check is a second lock on a door
// already shut.

import "base:runtime"
import "core:sync"

TXLOC_CACHE_SLOTS :: 1 << 16 // ~6 MB
TXLOC_CACHE_STRIPES :: 64

Txloc_Slot :: struct {
	txid:       [32]u8,
	block_hash: [32]u8,
	loc:        Txloc_Value,
	used:       bool,
}

Txloc_Cache :: struct {
	refs:      int, // atomic: one per Index sharing it
	locks:     [TXLOC_CACHE_STRIPES]sync.Mutex,
	slots:     []Txloc_Slot,
	allocator: runtime.Allocator,
}

txloc_cache_make :: proc(allocator := context.allocator, slots := TXLOC_CACHE_SLOTS) -> ^Txloc_Cache {
	c := new(Txloc_Cache, allocator)
	if c == nil {
		return nil
	}
	c.refs = 1
	c.allocator = allocator
	n := 1
	for n < slots {
		n <<= 1
	}
	c.slots = make([]Txloc_Slot, n, allocator)
	if c.slots == nil {
		free(c, allocator)
		return nil
	}
	return c
}

txloc_cache_retain :: proc(c: ^Txloc_Cache) -> ^Txloc_Cache {
	if c != nil {
		sync.atomic_add(&c.refs, 1)
	}
	return c
}

txloc_cache_release :: proc(c: ^Txloc_Cache) {
	if c == nil || sync.atomic_sub(&c.refs, 1) != 1 {
		return
	}
	delete(c.slots, c.allocator)
	free(c, c.allocator)
}

@(private = "file")
txloc_slot_of :: proc "contextless" (c: ^Txloc_Cache, txid: ^[32]u8) -> int {
	return int(u64((^u64le)(raw_data(txid[16:24]))^) & u64(len(c.slots) - 1))
}

// txloc_cache_get returns a remembered location if the chain still has
// the block it was found in.
txloc_cache_get :: proc "contextless" (c: ^Txloc_Cache, chain: []Stored_Header, txid: [32]u8) -> (loc: Txloc_Value, ok: bool) {
	if c == nil {
		return {}, false
	}
	txid := txid
	at := txloc_slot_of(c, &txid)
	lock := &c.locks[at & (TXLOC_CACHE_STRIPES - 1)]
	sync.mutex_lock(lock)
	s := &c.slots[at]
	hit := s.used && s.txid == txid
	block_hash := s.block_hash
	loc = s.loc
	sync.mutex_unlock(lock)
	if !hit || int(loc.height) >= len(chain) || chain[loc.height].hash != block_hash {
		return {}, false
	}
	return loc, true
}

txloc_cache_put :: proc "contextless" (c: ^Txloc_Cache, chain: []Stored_Header, txid: [32]u8, loc: Txloc_Value) {
	if c == nil || int(loc.height) >= len(chain) {
		return
	}
	txid := txid
	at := txloc_slot_of(c, &txid)
	lock := &c.locks[at & (TXLOC_CACHE_STRIPES - 1)]
	sync.mutex_lock(lock)
	s := &c.slots[at]
	s.txid = txid
	s.block_hash = chain[loc.height].hash
	s.loc = loc
	s.used = true
	sync.mutex_unlock(lock)
}
