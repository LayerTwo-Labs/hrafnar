package hugin

// What an output pays and to which script, remembered by outpoint.
//
// Rendering a transaction needs this for every input, and getting it is a
// txid lookup in the index, a read of the funding transaction from its blk
// file and a walk over its outputs — a third of the cost of a page of
// transactions. A txid commits to its transaction's outputs, so what is
// remembered here cannot go stale: no reorg and no new block changes it,
// and one cache serves every index generation.
//
// A fixed table, each outpoint with one slot it can be in; a newcomer
// replaces whatever was there. Scripts longer than a witness program's
// are not kept.

import "base:runtime"
import "core:sync"

PREVOUT_CACHE_SLOTS :: 1 << 16 // ~6 MB
PREVOUT_SCRIPT_MAX :: 42
PREVOUT_STRIPES :: 64

Prevout_Slot :: struct {
	txid:   [32]u8,
	vout:   u32,
	used:   bool,
	n:      u8,
	value:  u64,
	script: [PREVOUT_SCRIPT_MAX]u8,
}

Prevout_Cache :: struct {
	refs:      int, // atomic: one per Index sharing it
	locks:     [PREVOUT_STRIPES]sync.Mutex,
	slots:     []Prevout_Slot,
	allocator: runtime.Allocator,
}

prevout_cache_make :: proc(allocator := context.allocator, slots := PREVOUT_CACHE_SLOTS) -> ^Prevout_Cache {
	c := new(Prevout_Cache, allocator)
	if c == nil {
		return nil
	}
	c.refs = 1
	c.allocator = allocator
	// A power of two, so that a slot is a mask away.
	n := 1
	for n < slots {
		n <<= 1
	}
	c.slots = make([]Prevout_Slot, n, allocator)
	if c.slots == nil {
		free(c, allocator)
		return nil
	}
	return c
}

prevout_cache_retain :: proc(c: ^Prevout_Cache) -> ^Prevout_Cache {
	if c != nil {
		sync.atomic_add(&c.refs, 1)
	}
	return c
}

prevout_cache_release :: proc(c: ^Prevout_Cache) {
	if c == nil || sync.atomic_sub(&c.refs, 1) != 1 {
		return
	}
	delete(c.slots, c.allocator)
	free(c, c.allocator)
}

@(private = "file")
prevout_slot_of :: proc "contextless" (c: ^Prevout_Cache, txid: ^[32]u8, vout: u32) -> int {
	// A txid is a hash: any eight bytes of it are already well mixed.
	h := (^u64le)(raw_data(txid[8:16]))^
	return int((u64(h) ~ (u64(vout) * 0x9E3779B97F4A7C15)) & u64(len(c.slots) - 1))
}

// prevout_cache_get copies a remembered output's script into `script` and
// returns its length and value.
prevout_cache_get :: proc "contextless" (
	c: ^Prevout_Cache,
	txid: [32]u8,
	vout: u32,
	script: ^[PREVOUT_SCRIPT_MAX]u8,
) -> (
	n: int,
	value: u64,
	ok: bool,
) {
	if c == nil {
		return 0, 0, false
	}
	txid := txid
	at := prevout_slot_of(c, &txid, vout)
	lock := &c.locks[at & (PREVOUT_STRIPES - 1)]
	sync.mutex_lock(lock)
	defer sync.mutex_unlock(lock)
	s := &c.slots[at]
	if !s.used || s.vout != vout || s.txid != txid {
		return 0, 0, false
	}
	script^ = s.script
	return int(s.n), s.value, true
}

prevout_cache_put :: proc "contextless" (c: ^Prevout_Cache, txid: [32]u8, vout: u32, script: []byte, value: u64) {
	if c == nil || len(script) > PREVOUT_SCRIPT_MAX {
		return
	}
	txid := txid
	at := prevout_slot_of(c, &txid, vout)
	lock := &c.locks[at & (PREVOUT_STRIPES - 1)]
	sync.mutex_lock(lock)
	defer sync.mutex_unlock(lock)
	s := &c.slots[at]
	s.txid = txid
	s.vout = vout
	s.value = value
	s.n = u8(len(script))
	copy(s.script[:], script)
	s.used = true
}
