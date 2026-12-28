package hugin

// Radix sort over fixed-width rows. Rows are raw bytes, row_size each;
// ordering key is the first key_len bytes, unsigned lexicographic. Stable,
// two-buffer scatter.
//
// A plain LSD sort makes one counting pass per key byte and one scatter
// pass per byte that varies — for a 36-byte key of mostly random bytes
// that is some thirty full-row scatters of the whole bucket. But a handful
// of varying bytes already decides the order of almost every row: with
// random hashes, four bytes separate millions of rows into groups of one.
// So this sorts in rounds from the most significant end:
//
//   1. take the next few key bytes that actually vary (constant bytes — a
//      bucket prefix, the zero high bytes of a height — cost one early-exit
//      scan and no scatter);
//   2. LSD-sort the range on just those bytes;
//   3. rows that still tie form groups; each group is sorted on the
//      remaining key bytes — by insertion when it is small, by another
//      round when it is not.
//
// Step 3 is what keeps this safe on skewed data. An address with a million
// history rows is one enormous group after the scripthash bytes; it goes
// through another round on its height bytes, never through a quadratic
// insertion sort. The result is byte-for-byte what a full LSD sort gives,
// ties in input order.

import "base:runtime"

@(private = "file")
RADIX_DIGITS :: 4 // key bytes consumed per round

@(private = "file")
RADIX_SMALL :: 24 // groups up to this size are insertion-sorted

@(private = "file")
RADIX_INSERT_MAX_ROW :: 256 // insertion sort moves rows through a stack buffer

// radix_sort_rows sorts rows in place. scratch must be the same length as
// rows. Both lengths must be a multiple of row_size.
radix_sort_rows :: proc(rows: []byte, row_size: int, key_len: int, scratch: []byte) {
	assert(len(rows) == len(scratch))
	assert(row_size > 0 && key_len > 0 && key_len <= row_size)
	assert(len(rows) % row_size == 0)
	// Per-round histograms are 32-bit to keep the recursion's stack small.
	assert(len(rows) / row_size <= int(max(u32)))
	radix_sort_range(rows, scratch, row_size, key_len, 0)
}

// Sorts rows on key bytes [key_off, key_len); every row in the range is
// already equal on [0, key_off).
@(private = "file")
radix_sort_range :: proc(rows: []byte, scratch: []byte, row_size: int, key_len: int, key_off: int) {
	n := len(rows) / row_size
	if n <= 1 || key_off >= key_len {
		return
	}
	if n <= RADIX_SMALL && row_size <= RADIX_INSERT_MAX_ROW {
		radix_insertion_sort(rows, row_size, key_off, key_len)
		return
	}

	// The next RADIX_DIGITS varying bytes. A byte that varies is found at
	// once; one that does not costs a single scan of the range.
	digits: [RADIX_DIGITS]int
	nd := 0
	b := key_off
	for b < key_len && nd < RADIX_DIGITS {
		first := rows[b]
		varying := false
		#no_bounds_check for i in 1 ..< n {
			if rows[i * row_size + b] != first {
				varying = true
				break
			}
		}
		if varying {
			digits[nd] = b
			nd += 1
		}
		b += 1
	}
	next_off := b // every byte in [key_off, next_off) is constant or a digit
	if nd == 0 {
		return // equal keys throughout: nothing to order, input order stands
	}

	// One pass for all the histograms: they do not depend on row order.
	counts: [RADIX_DIGITS][256]u32
	#no_bounds_check for i in 0 ..< n {
		base := i * row_size
		for d in 0 ..< nd {
			counts[d][rows[base + digits[d]]] += 1
		}
	}

	src := rows
	dst := scratch
	for d := nd - 1; d >= 0; d -= 1 {
		c := &counts[d]
		total: u32
		for &x in c {
			x, total = total, total + x
		}
		pos := digits[d]
		#no_bounds_check for i in 0 ..< n {
			v := src[i * row_size + pos]
			j := int(c[v])
			c[v] += 1
			runtime.mem_copy_non_overlapping(&dst[j * row_size], &src[i * row_size], row_size)
		}
		src, dst = dst, src
	}
	if raw_data(src) != raw_data(rows) {
		copy(rows, src)
	}
	if next_off >= key_len {
		return
	}

	// Groups of rows equal on the digits (hence on all of [0, next_off)).
	start := 0
	#no_bounds_check for i in 1 ..= n {
		if i < n {
			same := true
			a := (i - 1) * row_size
			z := i * row_size
			for d in 0 ..< nd {
				if rows[a + digits[d]] != rows[z + digits[d]] {
					same = false
					break
				}
			}
			if same {
				continue
			}
		}
		if i - start > 1 {
			radix_sort_range(
				rows[start * row_size:i * row_size],
				scratch[start * row_size:i * row_size],
				row_size,
				key_len,
				next_off,
			)
		}
		start = i
	}
}

// Stable insertion sort on key bytes [key_off, key_len).
@(private = "file")
radix_insertion_sort :: proc(rows: []byte, row_size: int, key_off: int, key_len: int) {
	n := len(rows) / row_size
	cmp_len := key_len - key_off
	tmp: [RADIX_INSERT_MAX_ROW]byte
	#no_bounds_check for i in 1 ..< n {
		cur := &rows[i * row_size]
		if runtime.memory_compare(&rows[(i - 1) * row_size + key_off], &rows[i * row_size + key_off], cmp_len) <= 0 {
			continue
		}
		runtime.mem_copy_non_overlapping(&tmp[0], cur, row_size)
		j := i
		for j > 0 && runtime.memory_compare(&rows[(j - 1) * row_size + key_off], &tmp[key_off], cmp_len) > 0 {
			runtime.mem_copy_non_overlapping(&rows[j * row_size], &rows[(j - 1) * row_size], row_size)
			j -= 1
		}
		runtime.mem_copy_non_overlapping(&rows[j * row_size], &tmp[0], row_size)
	}
}
