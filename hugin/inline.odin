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

// An I/O thread with one request to answer and nobody else waiting gains
// nothing by handing it over: the worker's wake-up and the wake-up back
// cost a lone mid-weight request — a history of a few hundred entries, a
// page of an address's transactions — a third of its time. So a thread
// that is idle gives a request more room: enough for a page of 25
// transactions, since an attempt that runs out is work done twice.
//
// Idle means the last few turns of its event loop each brought at most
// one request, this is the first of the current turn, and no worker is
// executing anything. With several connections busy a turn brings
// several; and where they are spread thinly enough that turns still
// bring one each, the first request to overrun the small budget puts a
// worker to work and the rest follow it. Without that last condition 32
// connections sending 290-entry histories saw their 99th percentile go
// from 0.7 to 1.1 ms: I/O threads were taking them on with others waiting.
// Measured: alone, a 290-entry history takes 53 us instead of 74 and an
// address's transactions 37 instead of 58.
INLINE_BUDGET_IDLE :: 2048
INLINE_IDLE_TURNS :: 3

INLINE_COST_LOOKUP :: 4 // a point lookup in the txloc or spends keyspace
INLINE_COST_BLOCK_WALK :: 64 // walking a block to one transaction
INLINE_COST_TX_JSON :: 48 // rendering one transaction with its inputs' previous outputs

@(private = "file", thread_local)
inline_turn_requests: int
@(private = "file", thread_local)
inline_quiet_turns: int

// inline_turn marks a turn of the calling I/O thread's event loop.
inline_turn :: proc "contextless" () {
	if inline_turn_requests <= 1 {
		inline_quiet_turns = min(inline_quiet_turns + 1, INLINE_IDLE_TURNS)
	} else {
		inline_quiet_turns = 0
	}
	inline_turn_requests = 0
}

@(private = "file", thread_local)
inline_active: bool
@(private = "file", thread_local)
inline_left: int
@(private = "file", thread_local)
inline_spent: bool

inline_begin :: proc "contextless" (workers_idle := true) {
	inline_active = true
	idle := workers_idle && inline_turn_requests == 0 && inline_quiet_turns >= INLINE_IDLE_TURNS
	inline_turn_requests += 1
	inline_left = INLINE_BUDGET_IDLE if idle else INLINE_BUDGET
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
	return inline_charge(INLINE_BUDGET_IDLE + 1)
}
