package hugin

// The verified main-body history of a scripthash on a compact index.
//
// A compact history row is a candidate: eight bytes of the scripthash, a
// position, no amount. Believing it means walking to its transaction in
// the block, hashing the script it names and, for a spend, finding and
// reading the transaction it spends. That is the cost of the smaller
// index, and it used to be paid in full on every request: an address with
// 290 rows cost several hundred block walks each time it was asked about.
//
// What the walks establish never changes. The main body only holds blocks
// a reorg can no longer reach, so a candidate verified once stays verified
// and a collision stays a collision. So the verified rows are kept, with
// the key of the last candidate examined: rows promoted into the main
// body later sort after that key (they are from higher blocks), and a
// request verifies those alone and adds them.
//
// Like the address summaries (addr_summary.odin) an entry proves itself
// rather than being invalidated: it remembers the hash of the block its
// last candidate was in and is dropped if the chain no longer has that
// block there, or if that candidate is not where it was in the keyspace.
// Neither can happen to an index that is intact; both cost one comparison.
//
// Verifying a spend row means reading the input it names, which says
// exactly which output it spends. Every spend of one of the script's
// outputs has such a row (the two are written in the same step), so the
// entry also holds the set of the script's outputs spent in the main
// body, and listing what is unspent needs no lookup in the spends
// keyspace at all — on a compact index each of those is a scan.
//
// The second check is also what keeps generations apart. A request still
// running on an older generation may find an entry a newer one has
// extended into blocks the older one holds in its recent tier; used
// there, those blocks' rows would be counted twice. But the older
// generation's main body does not have the entry's last candidate, so it
// sets the entry aside and verifies for itself.
//
// Entries are immutable and reference-counted, so a request reads one
// without holding the cache's lock and an eviction cannot pull it away.

import "base:runtime"
import "core:bytes"
import "core:sync"

// Rows remembered across all scripthashes, in bytes, over two generations.
COMPACT_HISTORY_CACHE_BYTES :: 128 << 20
// A history with more candidates than this is verified as far as each
// request needs and not remembered.
COMPACT_HISTORY_MAX_ENTRIES :: 200_000

Compact_History :: struct {
	refs:        int, // atomic
	rows:        []Resolved_History_Entry,
	// The script's outputs spent in the main body, as spends keys.
	spent:       map[[SPENDS_KEY_LEN]byte]struct {},
	last_key:    [C_HISTORY_KEY_LEN]byte, // the last candidate examined
	last_height: u32,
	last_hash:   [32]u8, // the block at last_height when it was examined
	allocator:   runtime.Allocator,
}

Compact_History_Cache :: struct {
	refs:      int, // atomic: one per Index sharing it
	mu:        sync.Mutex,
	cur:       map[[32]u8]^Compact_History,
	prev:      map[[32]u8]^Compact_History,
	cur_bytes: int,
	allocator: runtime.Allocator,
}

compact_history_cache_make :: proc(allocator := context.allocator) -> ^Compact_History_Cache {
	c := new(Compact_History_Cache, allocator)
	c.refs = 1
	c.allocator = allocator
	c.cur = make(map[[32]u8]^Compact_History, allocator)
	c.prev = make(map[[32]u8]^Compact_History, allocator)
	return c
}

compact_history_cache_retain :: proc(c: ^Compact_History_Cache) -> ^Compact_History_Cache {
	sync.atomic_add(&c.refs, 1)
	return c
}

compact_history_cache_release :: proc(c: ^Compact_History_Cache) {
	if c == nil || sync.atomic_sub(&c.refs, 1) != 1 {
		return
	}
	for _, h in c.cur {compact_history_release(h)}
	for _, h in c.prev {compact_history_release(h)}
	delete(c.cur)
	delete(c.prev)
	free(c, c.allocator)
}

compact_history_release :: proc(h: ^Compact_History) {
	if h == nil || sync.atomic_sub(&h.refs, 1) != 1 {
		return
	}
	delete(h.rows, h.allocator)
	delete(h.spent)
	free(h, h.allocator)
}

@(private = "file")
compact_history_bytes :: proc(h: ^Compact_History) -> int {
	// A map slot costs about twice its key once load factor is counted.
	return size_of(Compact_History) + len(h.rows) * size_of(Resolved_History_Entry) + len(h.spent) * 2 * SPENDS_KEY_LEN
}

// compact_history_get returns the entry for sh with a reference the
// caller releases, or nil. An entry counted on a chain this one has
// departed from is not returned. The caller must still find the entry's
// last candidate in its own main body before using it.
compact_history_get :: proc(c: ^Compact_History_Cache, chain: []Stored_Header, sh: [32]u8) -> ^Compact_History {
	if c == nil {
		return nil
	}
	h: ^Compact_History
	sync.mutex_lock(&c.mu)
	if got, ok := c.cur[sh]; ok {
		h = got
	} else if got, ok2 := c.prev[sh]; ok2 {
		h = got
	}
	if h != nil {
		sync.atomic_add(&h.refs, 1)
	}
	sync.mutex_unlock(&c.mu)
	if h != nil && (int(h.last_height) >= len(chain) || chain[h.last_height].hash != h.last_hash) {
		compact_history_release(h)
		return nil
	}
	return h
}

// compact_history_extend builds the entry that follows `old` (nil for a
// first one): its rows and spent outputs plus the newly verified ones,
// reaching to the candidate at last_key. The caller owns the result's one
// reference. nil when memory ran out.
compact_history_extend :: proc(
	old: ^Compact_History,
	fresh: []Resolved_History_Entry,
	fresh_spent: [][SPENDS_KEY_LEN]byte,
	last_key: [C_HISTORY_KEY_LEN]byte,
	last_height: u32,
	last_hash: [32]u8,
	allocator: runtime.Allocator,
) -> ^Compact_History {
	h, herr := new(Compact_History, allocator)
	if herr != nil {
		return nil
	}
	known: []Resolved_History_Entry
	known_spent := 0
	if old != nil {
		known = old.rows
		known_spent = len(old.spent)
	}
	rows, rerr := make([]Resolved_History_Entry, len(known) + len(fresh), allocator)
	if rerr != nil {
		free(h, allocator)
		return nil
	}
	copy(rows, known)
	copy(rows[len(known):], fresh)
	h.refs = 1
	h.rows = rows
	h.allocator = allocator
	h.last_key = last_key
	h.last_height = last_height
	h.last_hash = last_hash
	if known_spent + len(fresh_spent) > 0 {
		h.spent = make(map[[SPENDS_KEY_LEN]byte]struct {}, allocator)
		if reserve(&h.spent, known_spent + len(fresh_spent)) != nil {
			compact_history_release(h)
			return nil
		}
		if old != nil {
			for k in old.spent {h.spent[k] = {}}
		}
		for k in fresh_spent {h.spent[k] = {}}
	}
	return h
}

// compact_history_put offers h to the cache as sh's entry; the cache
// takes its own reference. An entry already there that reaches as far or
// further is kept instead: it was put by a newer generation.
compact_history_put :: proc(c: ^Compact_History_Cache, sh: [32]u8, h: ^Compact_History) {
	if c == nil || h == nil || len(h.rows) > COMPACT_HISTORY_MAX_ENTRIES {
		return
	}
	sync.mutex_lock(&c.mu)
	defer sync.mutex_unlock(&c.mu)
	if old, ok := c.cur[sh]; ok {
		if bytes.compare(old.last_key[:], h.last_key[:]) >= 0 {
			return
		}
		c.cur_bytes -= compact_history_bytes(old)
		delete_key(&c.cur, sh)
		compact_history_release(old)
	}
	if old, ok := c.prev[sh]; ok {
		if bytes.compare(old.last_key[:], h.last_key[:]) >= 0 {
			return
		}
		delete_key(&c.prev, sh)
		compact_history_release(old)
	}
	if c.cur_bytes + compact_history_bytes(h) > COMPACT_HISTORY_CACHE_BYTES / 2 && len(c.cur) > 0 {
		for _, p in c.prev {compact_history_release(p)}
		delete(c.prev)
		c.prev = c.cur
		c.cur = make(map[[32]u8]^Compact_History, c.allocator)
		c.cur_bytes = 0
	}
	sync.atomic_add(&h.refs, 1)
	c.cur[sh] = h
	c.cur_bytes += compact_history_bytes(h)
}
