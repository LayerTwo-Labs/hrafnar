package hugin

// The confirmed totals of one scripthash — how much it received and spent,
// in how many outputs and transactions — kept so that asking again does not
// mean reading its whole history again.
//
// A summary is not invalidated by anyone; it proves itself on every use:
//
//  - history rows are ordered by height, so a new block can only ADD rows
//    after the last one counted. Those are read and added to the totals;
//  - a reorg can only remove rows at or above the fork. The summary
//    remembers the hash of the block its last row was in: while the chain
//    still has that block at that height, every block below is the same
//    too, and so is every row counted. If it does not, the summary is
//    thrown away and the history is read from the start.
//
// So a request costs one seek and the rows added since the last request,
// whatever the size of the history, and a stale summary cannot be served:
// there is no bookkeeping to get wrong. Exact indexes only — a compact
// index's rows are candidates that need the chain to confirm.

import "base:runtime"
import "core:bytes"
import "core:sync"

import munin "../munin"

// Histories shorter than this are cheaper to read than to remember.
ADDR_SUMMARY_MIN_ENTRIES :: 64
ADDR_SUMMARY_CACHE_ENTRIES :: 200_000
// A first page of an address's transactions is its newest 25.
ADDR_SUMMARY_TAIL_TXS :: 25

Addr_Summary :: struct {
	entries:      int,
	funded_count: int,
	spent_count:  int,
	tx_count:     int,
	funded_sum:   u64,
	spent_sum:    u64,
	last_key:     [HISTORY_KEY_LEN]byte,
	last_height:  u32,
	last_txnum:   u32,
	last_hash:    [32]u8, // the block at last_height when its rows were counted
	// Heights of the newest ADDR_SUMMARY_TAIL_TXS distinct transactions, a
	// ring: tail[tx_count % N] is the oldest once tx_count >= N.
	tail:         [ADDR_SUMMARY_TAIL_TXS]u32,
}

Addr_Summary_Cache :: struct {
	refs:      int, // atomic: one per Index sharing it
	mu:        sync.Mutex,
	cur:       map[[32]u8]Addr_Summary,
	prev:      map[[32]u8]Addr_Summary,
	allocator: runtime.Allocator,
}

addr_summary_cache_make :: proc(allocator := context.allocator) -> ^Addr_Summary_Cache {
	c := new(Addr_Summary_Cache, allocator)
	c.refs = 1
	c.allocator = allocator
	c.cur = make(map[[32]u8]Addr_Summary, allocator)
	c.prev = make(map[[32]u8]Addr_Summary, allocator)
	return c
}

addr_summary_cache_retain :: proc(c: ^Addr_Summary_Cache) -> ^Addr_Summary_Cache {
	sync.atomic_add(&c.refs, 1)
	return c
}

addr_summary_cache_release :: proc(c: ^Addr_Summary_Cache) {
	if c == nil || sync.atomic_sub(&c.refs, 1) != 1 {
		return
	}
	delete(c.cur)
	delete(c.prev)
	free(c, c.allocator)
}

// addr_summary_tail_from: the height from which the history holds the
// newest ADDR_SUMMARY_TAIL_TXS transactions (0 when it has fewer).
addr_summary_tail_from :: proc(s: ^Addr_Summary) -> u32 {
	if s.tx_count < ADDR_SUMMARY_TAIL_TXS {
		return 0
	}
	return s.tail[s.tx_count % ADDR_SUMMARY_TAIL_TXS]
}

// addr_summary returns the confirmed totals of sh on an exact index.
addr_summary :: proc(idx: ^Index, sh: [32]u8) -> (s: Addr_Summary, err: Error) {
	if idx.compact {
		return {}, Usage_Error.Bad_Config
	}
	sh := sh
	c := idx.summaries
	have := false
	if c != nil {
		sync.mutex_lock(&c.mu)
		if got, ok := c.cur[sh]; ok {
			s, have = got, true
		} else if got, ok2 := c.prev[sh]; ok2 {
			s, have = got, true
		}
		sync.mutex_unlock(&c.mu)
	}
	// Still the chain these rows were counted on?
	if have && (int(s.last_height) >= len(idx.chain) || idx.chain[s.last_height].hash != s.last_hash) {
		have = false
	}

	cur: Recent_Cursor
	it := history_iter_make(idx, sh, &cur)
	defer {
		munin.iter_close(it)
		free(it, idx.allocator)
	}

	if have {
		munin.iter_seek(it, s.last_key[:]) or_return
		if munin.iter_valid(it) && bytes.equal(munin.iter_key(it), s.last_key[:]) {
			munin.iter_next(it) or_return
		} else {
			// The last row counted is not where it was. That cannot
			// happen while the block is still on the chain; count again
			// rather than trust the totals.
			have = false
		}
	}
	if !have {
		s = {}
		munin.iter_seek(it, sh[:]) or_return
	}

	before := s.entries
	for munin.iter_valid(it) {
		key := munin.iter_key(it)
		if !bytes.has_prefix(key, sh[:]) {
			break
		}
		inline_charge(1) or_return
		row := history_key_decode(key)
		amount := history_value_decode(munin.iter_value(it))
		if row.direction == DIRECTION_FUNDING {
			s.funded_count += 1
			s.funded_sum += amount
		} else {
			s.spent_count += 1
			s.spent_sum += amount
		}
		if s.entries == 0 || row.height != s.last_height || row.txnum != s.last_txnum {
			s.tail[s.tx_count % ADDR_SUMMARY_TAIL_TXS] = row.height
			s.tx_count += 1
		}
		s.entries += 1
		s.last_height = row.height
		s.last_txnum = row.txnum
		copy(s.last_key[:], key)
		munin.iter_next(it) or_return
	}
	if s.entries == before {
		return s, nil
	}
	if int(s.last_height) >= len(idx.chain) {
		return s, Corruption.Bad_Record
	}
	s.last_hash = idx.chain[s.last_height].hash

	if c != nil && s.entries >= ADDR_SUMMARY_MIN_ENTRIES {
		sync.mutex_lock(&c.mu)
		if len(c.cur) >= ADDR_SUMMARY_CACHE_ENTRIES / 2 && sh not_in c.cur {
			delete(c.prev)
			c.prev = c.cur
			c.cur = make(map[[32]u8]Addr_Summary, c.allocator)
		}
		c.cur[sh] = s
		sync.mutex_unlock(&c.mu)
	}
	return s, nil
}
