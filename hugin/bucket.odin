package hugin

// Partitioned row spill buffers for the scatter phase.
//
// Each keyspace gets a Scatter over n_buckets spill files
// (work/{keyspace}/{bucket:04x}.part). Workers buffer rows privately and
// append chunks to the shared per-bucket file under a per-bucket mutex.
//
// A bucket's spill file stays open between appends as long as the process
// has descriptors to spare (see scatter_fd_budget). Opening and closing it
// around every append cost far more than the write itself — a worker
// flushing its buffers does one small append per bucket, thousands at a
// time — and was most of the time spent in the scatter phase. Past the
// budget an append falls back to open/write/close, so a low open-file
// limit costs speed, never correctness.

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:os"
import "core:sync"

Scatter :: struct {
	dir:       string, // owned
	n_buckets: int,
	locks:     []sync.Mutex, // one per bucket
	rows:      []u64, // rows appended per bucket (atomic)
	bytes:     []u64, // bytes appended per bucket (atomic); what a read must return
	files:     []^os.File, // open spill file per bucket, or nil; under the bucket's lock
	allocator: runtime.Allocator,
}

// Spill files held open across all scatters, and how many may be.
@(private = "file")
scatter_open_files: int // atomic
@(private = "file")
scatter_fd_budget_value: int // atomic; 0 = hold none open

// scatter_set_fd_budget says how many spill files may stay open at once,
// process-wide. Callers derive it from the open-file limit, leaving room
// for everything else the process opens.
scatter_set_fd_budget :: proc(n: int) {
	sync.atomic_store(&scatter_fd_budget_value, max(n, 0))
}

scatter_init :: proc(
	s: ^Scatter,
	dir: string,
	n_buckets: int,
	allocator := context.allocator,
) -> (
	err: Error,
) {
	// Start from an empty directory. Spill files are opened for APPEND, so
	// leftovers from an interrupted build (the work directory can live on
	// another disk and survive the "delete the index and retry" advice)
	// were silently prepended to this build's rows: txloc duplicates were
	// absorbed by the BIP-30 rule, and rows that collided with nothing
	// went straight into the index.
	if os.exists(dir) {
		os.remove_all(dir) or_return
	}
	ensure_dir(dir) or_return
	perr: runtime.Allocator_Error
	s.dir, perr = clone_string(dir, allocator)
	if perr != nil {
		return os.Error(perr)
	}
	s.n_buckets = n_buckets
	s.locks = make([]sync.Mutex, n_buckets, allocator)
	s.rows = make([]u64, n_buckets, allocator)
	s.bytes = make([]u64, n_buckets, allocator)
	s.files = make([]^os.File, n_buckets, allocator)
	s.allocator = allocator
	return nil
}

// scatter_close_bucket closes a bucket's held-open spill file, if any.
// Caller holds the bucket's lock.
@(private = "file")
scatter_close_bucket_locked :: proc(s: ^Scatter, bucket: int) -> (err: Error) {
	f := s.files[bucket]
	if f == nil {
		return nil
	}
	s.files[bucket] = nil
	sync.atomic_sub(&scatter_open_files, 1)
	if cerr := os.close(f); cerr != nil {
		return cerr
	}
	return nil
}

// scatter_release_some closes held-open spill files of other buckets.
// try_lock only: the caller already holds one bucket's lock, and waiting
// for a second could deadlock against a thread doing the same.
@(private = "file")
scatter_release_some :: proc(s: ^Scatter, except: int) {
	released := 0
	for bucket in 0 ..< len(s.files) {
		if bucket == except || s.files[bucket] == nil {
			continue
		}
		if !sync.mutex_try_lock(&s.locks[bucket]) {
			continue
		}
		if s.files[bucket] != nil {
			_ = scatter_close_bucket_locked(s, bucket)
			released += 1
		}
		sync.mutex_unlock(&s.locks[bucket])
		if released >= 256 {
			return
		}
	}
}

@(private = "file")
scatter_close_all :: proc(s: ^Scatter) {
	for bucket in 0 ..< len(s.files) {
		sync.mutex_lock(&s.locks[bucket])
		_ = scatter_close_bucket_locked(s, bucket)
		sync.mutex_unlock(&s.locks[bucket])
	}
}

scatter_destroy :: proc(s: ^Scatter) {
	scatter_close_all(s)
	delete(s.files, s.allocator)
	delete(s.locks, s.allocator)
	delete(s.rows, s.allocator)
	delete(s.bytes, s.allocator)
	delete(s.dir, s.allocator)
}

// scatter_path formats into the caller's buffer. It is called once per
// append — tens of millions of times in a full build, on pool threads
// whose temp arena nothing resets — so it must not allocate. A path too
// long for the buffer falls back to the temp allocator.
@(private = "file")
scatter_path :: proc(s: ^Scatter, bucket: int, buf: []byte) -> string {
	if len(s.dir) + 16 > len(buf) {
		return fmt.tprintf("%s/%04x.part", s.dir, bucket)
	}
	return fmt.bprintf(buf, "%s/%04x.part", s.dir, bucket)
}

// scatter_append appends a chunk of rows to a bucket's spill file.
scatter_append :: proc(s: ^Scatter, bucket: int, data: []byte, row_count: int) -> (err: Error) {
	if len(data) == 0 {
		return nil
	}
	sync.mutex_lock(&s.locks[bucket])
	defer sync.mutex_unlock(&s.locks[bucket])

	f := s.files[bucket]
	held := f != nil
	if !held {
		pbuf: [1024]byte
		path := scatter_path(s, bucket, pbuf[:])
		oerr: os.Error
		f, oerr = os.open(path, {.Write, .Create, .Append}, os.Permissions_Read_All + {.Write_User})
		if oerr != nil {
			// Most likely out of descriptors: the limit the kernel really
			// enforces can be lower than the one it reports. Stop holding
			// more files open, hand some back, and try once more.
			sync.atomic_store(&scatter_fd_budget_value, sync.atomic_load(&scatter_open_files) / 2)
			scatter_release_some(s, bucket)
			f, oerr = os.open(path, {.Write, .Create, .Append}, os.Permissions_Read_All + {.Write_User})
			if oerr != nil {
				return oerr
			}
		}
		// Keep it open if the budget allows.
		if sync.atomic_add(&scatter_open_files, 1) <= sync.atomic_load(&scatter_fd_budget_value) {
			s.files[bucket] = f
			held = true
		} else {
			sync.atomic_sub(&scatter_open_files, 1)
		}
	}
	werr := write_full(f, data)
	if !held {
		cerr := os.close(f)
		if werr == nil && cerr != nil {
			return cerr
		}
	}
	if werr != nil {
		return werr
	}
	sync.atomic_add(&s.rows[bucket], u64(row_count))
	sync.atomic_add(&s.bytes[bucket], u64(len(data)))
	return nil
}

// scatter_read_bucket loads a bucket's spilled rows. A bucket nothing was
// written to reads as empty.
scatter_read_bucket :: proc(
	s: ^Scatter,
	bucket: int,
	allocator := context.allocator,
) -> (
	data: []byte,
	err: Error,
) {
	// What was appended is known exactly, so "empty" is never inferred
	// from the filesystem. It used to be: any stat failure at all read as
	// an empty bucket, the caller deleted the spill file, and the build
	// finished successfully without one 4096th of its rows.
	want := sync.atomic_load(&s.bytes[bucket])
	if want == 0 {
		return nil, nil
	}
	// Writing to this bucket is over; give its descriptor back. A failed
	// close can mean a failed write-back, so it is an error here.
	sync.mutex_lock(&s.locks[bucket])
	cerr := scatter_close_bucket_locked(s, bucket)
	sync.mutex_unlock(&s.locks[bucket])
	if cerr != nil {
		return nil, cerr
	}
	pbuf: [1024]byte
	path := scatter_path(s, bucket, pbuf[:])
	rdata, rerr := os.read_entire_file(path, allocator)
	if rerr != nil {
		return nil, rerr
	}
	if u64(len(rdata)) != want {
		log.errorf("hugin: spill file %s holds %d bytes, %d were written", path, len(rdata), want)
		delete(rdata, allocator)
		return nil, Corruption.Truncated
	}
	return rdata, nil
}

// scatter_delete_bucket removes one bucket's spill file once its rows have
// been consumed, so peak disk usage falls as the build progresses instead
// of persisting to the end.
scatter_delete_bucket :: proc(s: ^Scatter, bucket: int) {
	sync.mutex_lock(&s.locks[bucket])
	_ = scatter_close_bucket_locked(s, bucket)
	sync.mutex_unlock(&s.locks[bucket])
	pbuf: [1024]byte
	os.remove(scatter_path(s, bucket, pbuf[:]))
}

// scatter_remove_all deletes the keyspace's work directory.
scatter_remove_all :: proc(s: ^Scatter) {
	scatter_close_all(s)
	os.remove_all(s.dir)
}

// ---------------------------------------------------------------------------
// Per-worker buffered writer.

Worker_Scatter :: struct {
	s:        ^Scatter,
	row_size: int,
	bufs:     [][dynamic]byte,
	pending:  []int, // row count per buffer
	buffered: int, // total bytes buffered across buckets
	chunk:    int, // per-bucket spill threshold
	budget:   int, // total-buffered threshold: spill everything
	allocator: runtime.Allocator,
}

worker_scatter_init :: proc(
	w: ^Worker_Scatter,
	s: ^Scatter,
	row_size: int,
	chunk := 256 << 10,
	budget := 64 << 20,
	allocator := context.allocator,
) {
	w.s = s
	w.row_size = row_size
	w.bufs = make([][dynamic]byte, s.n_buckets, allocator)
	w.pending = make([]int, s.n_buckets, allocator)
	w.buffered = 0
	w.chunk = chunk
	w.budget = budget
	w.allocator = allocator
}

worker_scatter_destroy :: proc(w: ^Worker_Scatter) {
	for &b in w.bufs {
		delete(b)
	}
	delete(w.bufs, w.allocator)
	delete(w.pending, w.allocator)
}

// worker_scatter_add buffers one row, spilling the bucket when its buffer
// crosses the chunk size and everything when the worker's total crosses
// the budget.
worker_scatter_add :: proc(w: ^Worker_Scatter, bucket: int, row: []byte) -> (err: Error) {
	assert(len(row) == w.row_size)
	if w.bufs[bucket] == nil {
		w.bufs[bucket] = make([dynamic]byte, w.allocator)
	}
	append(&w.bufs[bucket], ..row)
	w.pending[bucket] += 1
	w.buffered += len(row)

	if len(w.bufs[bucket]) >= w.chunk {
		worker_scatter_spill(w, bucket) or_return
	}
	if w.buffered >= w.budget {
		worker_scatter_flush(w) or_return
	}
	return nil
}

@(private = "file")
worker_scatter_spill :: proc(w: ^Worker_Scatter, bucket: int) -> (err: Error) {
	if w.pending[bucket] == 0 {
		return nil
	}
	scatter_append(w.s, bucket, w.bufs[bucket][:], w.pending[bucket]) or_return
	w.buffered -= len(w.bufs[bucket])
	clear(&w.bufs[bucket])
	w.pending[bucket] = 0
	return nil
}

// worker_scatter_flush spills every buffered row. Must be called before
// the worker exits.
worker_scatter_flush :: proc(w: ^Worker_Scatter) -> (err: Error) {
	for bucket in 0 ..< w.s.n_buckets {
		worker_scatter_spill(w, bucket) or_return
	}
	return nil
}

@(private)
clone_string :: proc(
	s: string,
	allocator: runtime.Allocator,
) -> (
	out: string,
	err: runtime.Allocator_Error,
) {
	b := make([]byte, len(s), allocator) or_return
	copy(b, s)
	return string(b), nil
}
