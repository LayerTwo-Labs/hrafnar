package hugin_tests

// Radix sort and scatter tests on synthetic rows.

import "core:bytes"
import "core:fmt"
import "core:log"
import "core:math/rand"
import "core:os"
import "core:slice"
import "core:testing"
import "core:thread"

import hugin "../../hugin"

// Rows shaped like history rows: 45-byte key + 8-byte value.
ROW_SIZE :: 53
KEY_LEN :: 45

@(private = "file")
gen_rows :: proc(n: int, skew: bool) -> []byte {
	rows := make([]byte, n * ROW_SIZE)
	for i in 0 ..< n {
		r := rows[i * ROW_SIZE:]
		if skew {
			// Skewed shape: shared scripthash prefix, low heights — the
			// pattern that makes byte-skipping worthwhile.
			for j in 0 ..< 8 {r[j] = 0xAB}
			for j in 8 ..< 32 {r[j] = byte(rand.int_max(4))}
			r[32] = 0
			r[33] = 0
			r[34] = byte(rand.int_max(16))
			r[35] = byte(rand.int_max(256))
		} else {
			for j in 0 ..< KEY_LEN {r[j] = byte(rand.int_max(256))}
		}
		for j in KEY_LEN ..< ROW_SIZE {r[j] = byte(rand.int_max(256))}
	}
	return rows
}

@(private = "file")
expect_sorted_equal :: proc(t: ^testing.T, got: []byte, reference: []byte) {
	n := len(reference) / ROW_SIZE
	// Reference: stable comparison sort over row slices.
	rows_ref := make([][]byte, n)
	defer delete(rows_ref)
	for i in 0 ..< n {
		rows_ref[i] = reference[i * ROW_SIZE:(i + 1) * ROW_SIZE]
	}
	slice.stable_sort_by(rows_ref, proc(a, b: []byte) -> bool {
		return bytes.compare(a[:KEY_LEN], b[:KEY_LEN]) < 0
	})
	for i in 0 ..< n {
		have := got[i * ROW_SIZE:(i + 1) * ROW_SIZE]
		if bytes.compare(rows_ref[i], have) != 0 {
			testing.expectf(t, false, "row %d differs", i)
			return
		}
	}
}

@(test)
test_radix_sort_random :: proc(t: ^testing.T) {
	for n in ([]int{0, 1, 2, 100, 5000}) {
		rows := gen_rows(n, false)
		defer delete(rows)
		original := make([]byte, len(rows))
		defer delete(original)
		copy(original, rows)
		scratch := make([]byte, len(rows))
		defer delete(scratch)

		hugin.radix_sort_rows(rows, ROW_SIZE, KEY_LEN, scratch)
		expect_sorted_equal(t, rows, original)
	}
}

@(test)
test_radix_sort_skewed :: proc(t: ^testing.T) {
	rows := gen_rows(3000, true)
	defer delete(rows)
	original := make([]byte, len(rows))
	defer delete(original)
	copy(original, rows)
	scratch := make([]byte, len(rows))
	defer delete(scratch)

	hugin.radix_sort_rows(rows, ROW_SIZE, KEY_LEN, scratch)
	expect_sorted_equal(t, rows, original)
}

@(test)
test_radix_sort_stability_via_value :: proc(t: ^testing.T) {
	// All-equal keys: values must keep their input order (stability).
	n := 500
	rows := make([]byte, n * ROW_SIZE)
	defer delete(rows)
	for i in 0 ..< n {
		r := rows[i * ROW_SIZE:]
		for j in 0 ..< KEY_LEN {r[j] = 0x42}
		r[KEY_LEN] = byte(i)
		r[KEY_LEN + 1] = byte(i >> 8)
	}
	scratch := make([]byte, len(rows))
	defer delete(scratch)
	hugin.radix_sort_rows(rows, ROW_SIZE, KEY_LEN, scratch)
	for i in 0 ..< n {
		r := rows[i * ROW_SIZE:]
		got := int(r[KEY_LEN]) | int(r[KEY_LEN + 1]) << 8
		testing.expect_value(t, got, i)
	}
}

Scatter_Test_Worker :: struct {
	ws:     hugin.Worker_Scatter,
	base:   int,
	count:  int,
	failed: bool,
}

@(private = "file")
scatter_worker_proc :: proc(w: ^Scatter_Test_Worker) {
	row: [16]byte
	for i in 0 ..< w.count {
		v := u32(w.base + i)
		bucket := int(v) % 16
		row[0] = byte(v >> 24)
		row[1] = byte(v >> 16)
		row[2] = byte(v >> 8)
		row[3] = byte(v)
		for j in 4 ..< 16 {row[j] = byte(v * u32(j))}
		if hugin.worker_scatter_add(&w.ws, bucket, row[:]) != nil {
			w.failed = true
			return
		}
	}
	if hugin.worker_scatter_flush(&w.ws) != nil {
		w.failed = true
	}
}

@(test)
test_scatter_concurrent :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "hugin_scatter_*", context.allocator)
	testing.expect_value(t, derr, nil)
	defer {os.remove_all(dir); delete(dir)}

	work := fmt.aprintf("%s/join", dir)
	defer delete(work)

	s: hugin.Scatter
	testing.expect_value(t, hugin.scatter_init(&s, work, 16), nil)
	defer hugin.scatter_destroy(&s)

	WORKERS :: 4
	PER_WORKER :: 10_000
	workers: [WORKERS]Scatter_Test_Worker
	threads: [WORKERS]^thread.Thread
	for i in 0 ..< WORKERS {
		// Tiny chunk size to force many concurrent spills.
		hugin.worker_scatter_init(&workers[i].ws, &s, 16, 1 << 10, 1 << 20)
		workers[i].base = i * PER_WORKER
		workers[i].count = PER_WORKER
		threads[i] = thread.create_and_start_with_poly_data(&workers[i], scatter_worker_proc, context)
	}
	for th in threads {
		thread.join(th)
		thread.destroy(th)
	}
	for &w in workers {
		testing.expect(t, !w.failed, "worker failed")
		hugin.worker_scatter_destroy(&w.ws)
	}

	// Read every bucket back; each value must appear exactly once and in
	// its correct bucket.
	seen := make([]bool, WORKERS * PER_WORKER)
	defer delete(seen)
	total := 0
	for bucket in 0 ..< 16 {
		data, rerr := hugin.scatter_read_bucket(&s, bucket)
		testing.expect_value(t, rerr, nil)
		defer delete(data)
		testing.expect_value(t, len(data) % 16, 0)
		n := len(data) / 16
		testing.expect_value(t, u64(n), s.rows[bucket])
		for i in 0 ..< n {
			r := data[i * 16:]
			v := u32(r[0]) << 24 | u32(r[1]) << 16 | u32(r[2]) << 8 | u32(r[3])
			testing.expect_value(t, int(v) % 16, bucket)
			testing.expect(t, !seen[v], "duplicate row")
			seen[v] = true
			for j in 4 ..< 16 {
				testing.expect_value(t, r[j], byte(v * u32(j)))
			}
			total += 1
		}
	}
	testing.expect_value(t, total, WORKERS * PER_WORKER)
}

// Spill files must hold exactly what this build wrote — no more, no less.
//
// More: files are opened for append, so leftovers from an interrupted
// build in the same work directory were silently read back as this build's
// rows. Less: a bucket was treated as empty whenever stat() failed for any
// reason, and its spill file was then deleted, so the build "succeeded"
// with rows missing.
@(test)
test_scatter_reads_exactly_what_was_written :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "hugin_scatter_exact_*", context.allocator)
	testing.expect_value(t, derr, nil)
	defer {os.remove_all(dir); delete(dir)}
	work := fmt.aprintf("%s/work", dir)
	defer delete(work)

	// A stale spill file from "last time".
	testing.expect_value(t, os.make_directory(work), nil)
	stale := fmt.aprintf("%s/0003.part", work)
	defer delete(stale)
	testing.expect_value(t, os.write_entire_file(stale, []byte{9, 9, 9, 9, 9, 9, 9, 9}), nil)

	s: hugin.Scatter
	testing.expect_value(t, hugin.scatter_init(&s, work, 16), nil)
	defer hugin.scatter_destroy(&s)

	row := [8]byte{1, 2, 3, 4, 5, 6, 7, 8}
	testing.expect_value(t, hugin.scatter_append(&s, 3, row[:], 1), nil)
	data, rerr := hugin.scatter_read_bucket(&s, 3)
	testing.expect_value(t, rerr, nil)
	testing.expect_value(t, len(data), 8)
	if len(data) == 8 {
		testing.expect(t, data[0] == 1, "stale rows were read back ahead of this build's")
	}
	delete(data)

	// A bucket nothing was written to is empty, whatever is on disk.
	empty, eerr := hugin.scatter_read_bucket(&s, 5)
	testing.expect_value(t, eerr, nil)
	testing.expect_value(t, len(empty), 0)

	// Rows were written but the file is gone or short: an error, never an
	// empty bucket.
	testing.expect_value(t, hugin.scatter_append(&s, 7, row[:], 1), nil)
	part7 := fmt.aprintf("%s/0007.part", work)
	defer delete(part7)
	testing.expect_value(t, os.write_entire_file(part7, row[:5]), nil)
	short_err, missing_err: hugin.Error
	{
		ctx := context
		ctx.logger = log.nil_logger() // the mismatch logs at error level
		context = ctx
		_, short_err = hugin.scatter_read_bucket(&s, 7)
		_ = os.remove(part7)
		_, missing_err = hugin.scatter_read_bucket(&s, 7)
	}
	testing.expect_value(t, short_err, hugin.Error(hugin.Corruption.Truncated))
	testing.expect(t, missing_err != nil, "a missing spill file for a bucket with rows must be an error")
}

// The sort against an independent reference (a stable comparison sort), on
// the shapes that break a prefix-then-insertion scheme: huge groups that
// share a long prefix (one address with most of the rows), keys that are
// entirely equal, constant bytes at either end, sizes around the internal
// thresholds. Stability is checked through a sequence number carried in
// the value bytes.
@(test)
test_radix_sort_matches_reference_on_skewed_data :: proc(t: ^testing.T) {
	Shape :: enum {
		Random,
		Hot_Prefix, // 90% of rows share the first 32 key bytes
		All_Equal,
		Low_Entropy, // every key byte is 0 or 1
		Constant_Head_And_Tail,
		Few_Distinct, // 5 distinct keys, many copies each
	}
	sizes := []int{0, 1, 2, 23, 24, 25, 26, 100, 257, 5000, 60_000}
	layouts := [][2]int{{53, 45}, {84, 36}, {46, 32}, {12, 4}, {9, 1}, {40, 40 - 8}}

	r := rand.create(0x5EED)
	context.random_generator = rand.default_random_generator(&r)

	for layout in layouts {
		row_size, key_len := layout[0], layout[1]
		for shape in Shape {
			for n in sizes {
				rows := make([]byte, n * row_size)
				scratch := make([]byte, n * row_size)
				ref := make([]byte, n * row_size)
				defer {delete(rows); delete(scratch); delete(ref)}

				hot: [64]byte
				for &b in hot {b = byte(rand.uint32())}
				for i in 0 ..< n {
					row := rows[i * row_size:(i + 1) * row_size]
					key := row[:key_len]
					switch shape {
					case .Random:
						for &b in key {b = byte(rand.uint32())}
					case .Hot_Prefix:
						for &b in key {b = byte(rand.uint32())}
						if rand.uint32() % 10 != 0 {
							copy(key[:min(32, key_len)], hot[:])
						}
					case .All_Equal:
						copy(key, hot[:])
					case .Low_Entropy:
						for &b in key {b = byte(rand.uint32() & 1)}
					case .Constant_Head_And_Tail:
						for &b in key {b = byte(rand.uint32())}
						key[0] = 0x12
						key[key_len - 1] = 0x34
					case .Few_Distinct:
						for &b in key {b = byte(rand.uint32() % 5 == 0 ? 7 : 3)}
						v := byte(rand.uint32() % 5)
						for &b in key {b = v}
					}
					// The value carries the input position (rows always have
					// at least 8 value bytes in these layouts).
					seq := row[key_len:]
					for k in 0 ..< 8 {seq[k] = byte(u64(i) >> uint(8 * (7 - k)))}
				}

				// Reference: indices sorted by (key, input position).
				Ctx :: struct {
					rows:     []byte,
					row_size: int,
					key_len:  int,
				}
				order := make([]int, n)
				defer delete(order)
				for i in 0 ..< n {order[i] = i}
				c := Ctx{rows, row_size, key_len}
				context.user_ptr = &c
				slice.sort_by(order, proc(a, b: int) -> bool {
					c := (^Ctx)(context.user_ptr)
					ka := c.rows[a * c.row_size:][:c.key_len]
					kb := c.rows[b * c.row_size:][:c.key_len]
					if cmp := bytes.compare(ka, kb); cmp != 0 {
						return cmp < 0
					}
					return a < b
				})
				for idx, i in order {
					copy(ref[i * row_size:(i + 1) * row_size], rows[idx * row_size:(idx + 1) * row_size])
				}

				hugin.radix_sort_rows(rows, row_size, key_len, scratch)
				if !bytes.equal(rows, ref) {
					testing.expectf(
						t,
						false,
						"sort differs from the reference: shape %v, %d rows of %d bytes, key %d",
						shape,
						n,
						row_size,
						key_len,
					)
					return
				}
			}
		}
	}
}

// Spill files are held open between appends within a descriptor budget.
// Whatever the budget — none, a few, plenty — every byte appended must
// come back, in order, and nothing may stay open after the bucket is read.
@(test)
test_scatter_fd_budget_does_not_change_results :: proc(t: ^testing.T) {
	for budget in ([]int{0, 3, 1000}) {
		dir, derr := os.make_directory_temp("", "hugin_scatter_*", context.allocator)
		testing.expect_value(t, derr, nil)
		defer {os.remove_all(dir); delete(dir)}
		sdir := fmt.aprintf("%s/s", dir)
		defer delete(sdir)

		hugin.scatter_set_fd_budget(budget)
		defer hugin.scatter_set_fd_budget(0)

		N_BUCKETS :: 16
		s: hugin.Scatter
		testing.expect_value(t, hugin.scatter_init(&s, sdir, N_BUCKETS), nil)
		defer hugin.scatter_destroy(&s)

		want: [N_BUCKETS][dynamic]byte
		defer for &w in want {delete(w)}
		chunk: [24]byte
		for round in 0 ..< 50 {
			for bucket in 0 ..< N_BUCKETS {
				for &b, i in chunk {b = byte(round * 31 + bucket * 7 + i)}
				testing.expect_value(t, hugin.scatter_append(&s, bucket, chunk[:], 3), nil)
				append(&want[bucket], ..chunk[:])
			}
		}
		for bucket in 0 ..< N_BUCKETS {
			data, rerr := hugin.scatter_read_bucket(&s, bucket)
			testing.expect_value(t, rerr, nil)
			testing.expectf(t, bytes.equal(data, want[bucket][:]), "budget %d: bucket %d differs", budget, bucket)
			delete(data)
			// Appending after a read reopens the file and still lands at the end.
			testing.expect_value(t, hugin.scatter_append(&s, bucket, chunk[:], 3), nil)
			append(&want[bucket], ..chunk[:])
			data2, rerr2 := hugin.scatter_read_bucket(&s, bucket)
			testing.expect_value(t, rerr2, nil)
			testing.expectf(t, bytes.equal(data2, want[bucket][:]), "budget %d: bucket %d differs after reopen", budget, bucket)
			delete(data2)
			hugin.scatter_delete_bucket(&s, bucket)
		}
		hugin.scatter_remove_all(&s)
	}
}
