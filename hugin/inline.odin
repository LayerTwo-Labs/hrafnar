package hugin

// A request can be answered on the I/O thread that read it, skipping the
// hand-off to a worker and back — two thread wake-ups and several system
// calls, more than a small query costs to run. But an I/O thread that is
// busy with one request is not reading or writing for any of its other
// connections, so a request only stays there while it is cheap.
//
// "Cheap" is not known in advance: the same call is a few rows for one
// address and a million for another. So the request is started with a
// budget, the query code charges it as it goes, and the moment the budget
// is spent the attempt is abandoned and the request goes to a worker as it
// always did. Requests never change anything, so an abandoned attempt
// leaves nothing behind.

// Roughly: one unit is one history row read, and a full budget a few tens
// of microseconds. Measured with 32 busy connections: at 1024 the I/O
// threads took on rendering whole pages of transactions and those
// requests ran at half the speed the workers give them; at 128 only
// requests that are small in every respect stay.
INLINE_BUDGET :: 128

INLINE_COST_LOOKUP :: 4 // a point lookup in the txloc or spends keyspace
INLINE_COST_BLOCK_WALK :: 64 // walking a block to one transaction
INLINE_COST_TX_JSON :: 48 // rendering one transaction with its inputs' previous outputs

@(private = "file", thread_local)
inline_active: bool
@(private = "file", thread_local)
inline_left: int
@(private = "file", thread_local)
inline_spent: bool

inline_begin :: proc "contextless" () {
	inline_active = true
	inline_left = INLINE_BUDGET
	inline_spent = false
}

// inline_end reports whether the attempt ran out of budget (its output
// must be discarded).
inline_end :: proc "contextless" () -> (spent: bool) {
	spent = inline_spent
	inline_active = false
	inline_spent = false
	return
}

// inline_charge is called by query code before work of the given cost. It
// returns an error once an inline attempt's budget is gone; on a worker
// thread it never does.
inline_charge :: proc "contextless" (units: int) -> Error {
	if !inline_active {
		return nil
	}
	inline_left -= units
	if inline_left < 0 {
		inline_spent = true
		return Usage_Error.Deferred
	}
	return nil
}

// inline_refuse is for work that must never run on an I/O thread at all:
// calls to the node, building a block's entry.
inline_refuse :: proc "contextless" () -> Error {
	return inline_charge(INLINE_BUDGET + 1)
}
