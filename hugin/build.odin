package hugin

// The three-phase bulk build pipeline.
//
//   phase 0: header scan -> chain selection -> headers.dat + CHECKPOINT
//   phase 1: parallel parse and scatter (worker per blk file)
//   phase 2: parallel sort-merge join per join bucket
//   phase 3: parallel sort + munin ingest per bucket, one commit per db
//
// Performance rules honored here: mmap and never copy block bytes, no
// transaction structs, rows partitioned at emission, radix sort, zero
// allocation in the hot loop.

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:os"
import "core:sync"
import "core:thread"
import "core:time"

import munin "../munin"

Build :: struct {
	cfg:             Config,
	files:           []Blk_File,
	file_index:      map[u32]int, // file_no -> index into files
	chain:           []Stored_Header,
	heights_by_file: map[u32][dynamic]u32, // file_no -> heights it holds
	n_buckets:       int,
	sc_history:      Scatter, // phase-2 output, phase-3 input
	sc_txloc:        Scatter,
	sc_joinf:        Scatter,
	sc_joins:        Scatter,
	db_history:      ^munin.Db,
	db_txloc:        ^munin.Db,
	db_spends:       ^munin.Db,
	first_err:       Error, // first task error, under err_mu
	err_mu:          sync.Mutex,
	p1_scatter_budget: int, // per worker, per keyspace (see p1_plan)
	failed:          bool, // atomic: some task has failed; the rest should not start
	txids:           ^Txid_Store, // nil when cfg.txids_off
	files_done:      int, // atomic progress counters
	txs_done:        u64,
	p2_done:         int,
	p3_done:         int,
	last_report_ns:  i64, // shared heartbeat clock for worker-side progress
	allocator:       runtime.Allocator,
}

// Global build status: a short line the daemon's during-build responder
// serves to queries ("index building: phase 2: joining 1042/4096").
@(private = "file")
build_status_mu: sync.Mutex
@(private = "file")
build_status_buf: [160]byte
@(private = "file")
build_status_len: int

build_status_set :: proc(s: string) {
	sync.mutex_lock(&build_status_mu)
	n := min(len(s), len(build_status_buf))
	copy(build_status_buf[:n], s)
	build_status_len = n
	sync.mutex_unlock(&build_status_mu)
}

build_status_get :: proc(buf: []byte) -> string {
	sync.mutex_lock(&build_status_mu)
	n := min(build_status_len, len(buf))
	copy(buf[:n], build_status_buf[:n])
	sync.mutex_unlock(&build_status_mu)
	return string(buf[:n])
}

// build_progress_tick logs a progress line when at least 5 seconds have
// passed since the last one (or on the final item), from whichever worker
// crosses the threshold. Lock-free: one CAS decides who reports.
@(private)
build_progress_tick :: proc(b: ^Build, counter: ^int, total: int, label: string) {
	done := sync.atomic_add(counter, 1) + 1
	now := time.tick_now()._nsec
	last := sync.atomic_load(&b.last_report_ns)
	if done == total {
		log.infof("hugin: %s: %d/%d buckets", label, done, total)
		return
	}
	if now - last >= 5_000_000_000 {
		_, swapped := sync.atomic_compare_exchange_strong(&b.last_report_ns, last, now)
		if swapped {
			log.infof("hugin: %s: %d/%d buckets", label, done, total)
			sbuf: [160]byte
			status := fmt.bprintf(sbuf[:], "%s: %d/%d buckets", label, done, total)
			build_status_set(status)
		}
	}
}

@(private)
build_set_err :: proc(b: ^Build, err: Error) {
	if err == nil {return}
	sync.mutex_lock(&b.err_mu)
	if b.first_err == nil {
		b.first_err = err
	}
	sync.mutex_unlock(&b.err_mu)
	sync.atomic_store(&b.failed, true)
}

// build_should_stop: the operator asked to stop, or another task already
// failed. Queued tasks check it before starting — after a failure the
// build is lost anyway, and it used to grind through every remaining
// bucket (tens of minutes on a real chain) before saying so.
build_should_stop :: proc(b: ^Build) -> bool {
	return stop_was_requested() || sync.atomic_load(&b.failed)
}

// build_index runs the full bulk build. max_height truncates the chain for
// partial builds (negative = full chain).
// workers_for_memory caps a phase's concurrency at what the machine can
// actually hold.
//
// Peak is NOT `workers * 2 * largest_bucket`. Exactly one worker ever holds
// the largest bucket; the rest hold typical ones. Measured on a real chain:
// the biggest history bucket was 3765 MB (74.5M rows) against a ~95 MB
// mean — one scripthash with tens of millions of entries, which always
// lands in a single bucket because a hash prefix cannot be split, and which
// no bucket_bits setting will divide. Charging every worker the maximum
// overestimated by exactly that 41x skew and refused a build that had
// already run.
//
//     peak = 2*largest + (workers-1) * 2*mean
//
// The margin is small because the raw formula is accurate: phase 2 measured
// 13449 MB against 238 MB per worker across ~56 workers, within 1%. It
// covers run-writer buffers, not a modelling gap.
//
// Never returns 0 — a thread pool of zero workers is not a safe outcome,
// and an estimate must not be able to stop a build. Single-threaded is the
// minimum-memory configuration and is strictly better than failing.
@(private = "file")
workers_for_memory :: proc(
	cfg: Config,
	want: int,
	largest_bytes: int,
	mean_bytes: int,
	phase: string,
) -> int {
	if largest_bytes <= 0 || mean_bytes <= 0 || want <= 1 {
		return max(want, 1)
	}

	budget_mb, source := memory_usable_mb(cfg)
	if budget_mb <= 0 {
		return want // unknown (not Linux): keep the core count
	}
	budget := budget_mb * 1024 * 1024

	big := (2 * largest_bytes) * 5 / 4 // the one worker that draws it
	per := (2 * mean_bytes) * 5 / 4 // each of the others

	if budget <= big {
		log.warnf(
			"hugin: %s: the largest bucket alone needs ~%d MB and only %d MB is usable (%s) — running single-threaded. If it is OOM-killed, lower bitcoind's dbcache, free memory, or raise `memory_budget`",
			phase,
			big / (1024 * 1024),
			budget_mb,
			source,
		)
		return 1
	}

	fits := 1 + (budget - big) / per
	if fits >= want {
		return want
	}
	if fits < 1 {
		fits = 1
	}
	log.infof(
		"hugin: %s: %d workers, not %d — %d MB usable (%s), largest bucket ~%d MB, typical ~%d MB",
		phase,
		fits,
		want,
		budget_mb,
		source,
		big / (1024 * 1024),
		per / (1024 * 1024),
	)
	return fits
}

// memory_usable_mb is what a build phase may plan to use: the configured
// memory_budget, else two thirds of what is available now. 0 = unknown.
@(private = "file")
memory_usable_mb :: proc(cfg: Config) -> (mb: int, source: string) {
	if cfg.memory_budget > 0 {
		return int(cfg.memory_budget), "memory_budget"
	}
	avail := mem_available_mb()
	if avail <= 0 {
		return 0, ""
	}
	// Leave a third for the page cache, the node, and everything else.
	// MemAvailable is what is free *now*; consuming all of it is how
	// the OOM killer gets involved.
	return avail * 2 / 3, "available memory"
}

P1_SCATTER_BUDGET_MAX :: 64 << 20 // rows a worker buffers per keyspace before spilling everything
P1_SCATTER_BUDGET_MIN :: 8 << 20
P1_WORKER_FIXED :: 48 << 20 // block scratch, bucket tables, allocator slack
P1_SCATTERS :: 3 // txloc, funding, spends

// p1_plan sizes phase 1 to the memory there is.
//
// Phases 2 and 3 were budgeted; phase 1 was not, and it is not small: each
// worker buffers rows for three keyspaces, and a growing buffer holds up
// to twice what is in it. At the default that is ~430 MB a worker — 27 GB
// on 64 cores, whatever memory_budget said.
//
// Workers are what make the phase fast and buffers only save write calls,
// so the buffers give way first; workers are cut only when even the
// smallest buffers do not fit. Never fewer than one, and an unknown budget
// changes nothing — an estimate must not be able to stop or cripple a build.
@(private = "file")
p1_plan :: proc(cfg: Config, want: int) -> (workers: int, scatter_budget: int) {
	workers = max(want, 1)
	scatter_budget = P1_SCATTER_BUDGET_MAX
	usable_mb, source := memory_usable_mb(cfg)
	if usable_mb <= 0 {
		return
	}
	usable := usable_mb << 20
	per_worker :: proc(budget: int) -> int {
		return P1_WORKER_FIXED + P1_SCATTERS * 2 * budget
	}
	if usable >= workers * per_worker(P1_SCATTER_BUDGET_MAX) {
		return
	}
	scatter_budget = (usable / workers - P1_WORKER_FIXED) / (P1_SCATTERS * 2)
	if scatter_budget < P1_SCATTER_BUDGET_MIN {
		scatter_budget = P1_SCATTER_BUDGET_MIN
		workers = clamp(usable / per_worker(scatter_budget), 1, workers)
	}
	log.infof(
		"hugin: phase 1: %d workers (of %d) with %d MB row buffers each — %d MB usable (%s)",
		workers,
		max(want, 1),
		P1_SCATTERS * scatter_budget >> 20,
		usable_mb,
		source,
	)
	return
}

p1_plan_for_test :: proc(cfg: Config, want: int) -> (workers: int, scatter_budget: int) {
	return p1_plan(cfg, want)
}

// Exposed for tests: this arithmetic is the whole point, and it is not
// otherwise reachable without running a multi-hour build.
workers_for_memory_for_test :: proc(
	cfg: Config,
	want, largest_bytes, mean_bytes: int,
	phase: string,
) -> int {
	return workers_for_memory(cfg, want, largest_bytes, mean_bytes, phase)
}

@(private = "file")
scatter_largest_bucket_rows :: proc(sc: ^Scatter) -> u64 {
	most: u64
	for i in 0 ..< sc.n_buckets {
		n := sync.atomic_load(&sc.rows[i])
		if n > most {
			most = n
		}
	}
	return most
}

// The biggest bucket a phase will load, from the row counts the scatter
// already kept.
@(private = "file")
scatter_largest_bucket_bytes :: proc(sc: ^Scatter, row_size: int) -> int {
	return int(scatter_largest_bucket_rows(sc)) * row_size
}

// What a typical worker holds. The pathological bucket barely moves this:
// one 74.5M-row bucket adds ~18k rows to a 1.8M-row mean.
@(private = "file")
scatter_mean_bucket_bytes :: proc(sc: ^Scatter, row_size: int) -> int {
	if sc.n_buckets == 0 {
		return 0
	}
	total: u64
	for i in 0 ..< sc.n_buckets {
		total += sync.atomic_load(&sc.rows[i])
	}
	return int(total / u64(sc.n_buckets)) * row_size
}

// bucket_bits_for_chain picks the partition count for a chain of this many
// bytes when the configuration does not: about 16 MiB of block data per
// bucket, between 16 buckets and the full-chain default of 4096.
//
// The default alone is wrong for a small chain. Each phase-2 task spreads
// its history rows over every bucket; with 4096 buckets and a chain of
// under a gigabyte that is about one row per bucket per task, appended one
// write call at a time — five million of them on a 650 MB regtest chain,
// 83 s of kernel time for an index that takes 3 s to build otherwise.
bucket_bits_for_chain :: proc(total_bytes: u64) -> u32 {
	BYTES_PER_BUCKET :: 16 << 20
	bits: u32 = 4
	for bits < BUCKET_BITS_DEFAULT && (u64(1) << bits) * BYTES_PER_BUCKET < total_bytes {
		bits += 1
	}
	return bits
}

build_index :: proc(cfg: Config, max_height: int = -1, allocator := context.allocator) -> (err: Error) {
	bucket_bits_given := cfg.bucket_bits != 0
	cfg := config_fill_defaults(cfg)
	start_time := time.now()

	log.infof("hugin: sha256 path: %s; crc32c path: %s", sha_accel_name(), munin.crc32c_accel_name())

	b: Build
	b.cfg = cfg
	b.n_buckets = 1 << cfg.bucket_bits
	b.allocator = allocator
	defer build_teardown(&b)

	ensure_dir(cfg.index_dir) or_return
	// Refuse an existing index BEFORE writing anything. The build used to
	// rewrite FORMAT, CHAIN and headers.dat first and only then fail with
	// Exist at db_create — by which point the guard files described the
	// NEW config while the data was still the old index. A compact config
	// then opened an exact index without complaint and misread every row.
	for name in ([]string{CHECKPOINT_NAME, "history/MANIFEST", "txloc/MANIFEST", "spends/MANIFEST"}) {
		if _, serr := os.stat(fmt.tprintf("%s/%s", cfg.index_dir, name), context.temp_allocator); serr == nil {
			log.errorf(
				"hugin: an index already exists at %s (found %s). Refusing to build over it; delete the directory to rebuild, or use `catchup` to bring it up to date.",
				cfg.index_dir,
				name,
			)
			return Usage_Error.Bad_Config
		}
	}
	format_write(cfg.index_dir, cfg.compact) or_return
	chain_id_write(cfg.index_dir, config_magic(cfg)) or_return

	// --- enumerate and map ------------------------------------------------
	b.files = blkfile_enumerate(cfg.datadir, allocator) or_return
	if len(b.files) == 0 {
		log.errorf("hugin: no blk*.dat files in %s", cfg.datadir)
		return Usage_Error.Bad_Config
	}
	b.file_index = make(map[u32]int, allocator)
	total_bytes: u64
	for &f, i in b.files {
		blkfile_map(&f) or_return
		b.file_index[f.file_no] = i
		total_bytes += u64(len(f.data))
	}
	if !bucket_bits_given {
		// Recorded in each database's manifest; everything after the build
		// reads it from there.
		cfg.bucket_bits = bucket_bits_for_chain(total_bytes)
		b.cfg.bucket_bits = cfg.bucket_bits
		b.n_buckets = 1 << cfg.bucket_bits
		if cfg.bucket_bits != BUCKET_BITS_DEFAULT {
			log.infof(
				"hugin: %d MB of blocks: using %d buckets (bucket_bits = %d) rather than the full-chain default",
				total_bytes >> 20,
				b.n_buckets,
				cfg.bucket_bits,
			)
		}
	}
	// Phase 1 spills three keyspaces (txloc + the two join sides) before
	// anything is deleted: peak work-dir usage lands near 0.75x the
	// datadir regardless of mode (work rows are always full-size), and
	// the final index adds roughly 0.7x exact / 0.3x compact. Say so up
	// front — running out of disk at hour one is the worst way to learn.
	gb := total_bytes / (1 << 30)
	final_gb := gb * 7 / 10
	if cfg.compact {
		final_gb = gb * 3 / 10
	}
	if !cfg.txids_off {
		// 32 bytes per transaction: a little over 5% of the datadir on
		// Bitcoin mainnet.
		final_gb += gb * 6 / 100
	}
	raise_open_file_limit()
	log.infof(
		"hugin: mapped %d blk files (%d GB); expect up to ~%d GB of work-dir scratch at peak and ~%d GB of final index%s",
		len(b.files),
		gb,
		gb * 3 / 4,
		final_gb,
		" (compact)" if cfg.compact else "",
	)

	// --- phase 0: headers -------------------------------------------------
	build_status_set("phase 0: scanning headers")
	defer build_status_set("")
	phase0_start := time.now()
	{
		dag: Header_Dag
		header_dag_init(&dag, allocator)
		defer header_dag_destroy(&dag)

		// One task per file: the scan touches a page per block across the
		// whole datadir, which on one thread was a minute or more of
		// waiting on the disk before any real work began. The headers are
		// then added to the DAG in file order, exactly as the serial scan
		// did, so chain selection sees the same input.
		p0_workers := cfg.workers
		if p0_workers <= 0 {
			p0_workers = os.get_processor_core_count()
		}
		p0_tasks := make([]P0_Task, len(b.files), allocator)
		defer {
			for &t in p0_tasks {delete(t.entries)}
			delete(p0_tasks, allocator)
		}
		p0_done: int
		pool0: thread.Pool
		thread.pool_init(&pool0, allocator, max(p0_workers, 1))
		for t in pool0.threads {
			t.init_context = context
		}
		thread.pool_start(&pool0)
		for &f, fi in b.files {
			p0_tasks[fi] = P0_Task {
				f       = &f,
				magic   = config_magic(cfg),
				entries = make([dynamic]Header_Entry, allocator),
				done    = &p0_done,
				total   = len(b.files),
			}
			thread.pool_add_task(&pool0, allocator, p0_task_proc, &p0_tasks[fi], fi)
		}
		thread.pool_finish(&pool0)
		thread.pool_destroy(&pool0)
		for &t in p0_tasks {
			if t.err != nil {
				return t.err // the first failing file, in file order
			}
		}
		for &t in p0_tasks {
			for &e in t.entries {
				header_dag_add(&dag, e)
			}
			delete(t.entries)
			t.entries = nil
		}

		chain_idx := header_dag_select_chain(&dag, allocator) or_return
		defer delete(chain_idx, allocator)

		n := len(chain_idx)
		if max_height >= 0 && max_height + 1 < n {
			n = max_height + 1
		}
		b.chain = make([]Stored_Header, n, allocator)
		for i in 0 ..< n {
			e := &dag.entries[chain_idx[i]]
			b.chain[i] = Stored_Header {
				hash     = e.hash,
				raw      = e.raw,
				file_no  = e.file_no,
				offset   = e.offset,
				length   = e.length,
				tx_count = e.tx_count,
			}
		}
	}
	headers_store_write(cfg.index_dir, b.chain) or_return
	tip := len(b.chain) - 1

	// Nothing crosses into Munin's immutable main body until it is below
	// the reorg horizon: the bulk build stops at main_tip and catch-up
	// indexes the top horizon blocks into the recent tier.
	main_tip := max(0, tip - int(cfg.horizon))
	log.infof(
		"hugin: phase 0 done in %v: height %d, main body to %d, tip %02x%02x%02x%02x...",
		time.since(phase0_start),
		tip,
		main_tip,
		b.chain[tip].hash[31],
		b.chain[tip].hash[30],
		b.chain[tip].hash[29],
		b.chain[tip].hash[28],
	)

	// --- create stores ----------------------------------------------------
	b.heights_by_file = make(map[u32][dynamic]u32, allocator)
	for &h, height in b.chain {
		if height > main_tip {
			continue
		}
		lst, ok := &b.heights_by_file[h.file_no]
		if !ok {
			b.heights_by_file[h.file_no] = make([dynamic]u32, allocator)
			lst = &b.heights_by_file[h.file_no]
		}
		append(lst, u32(height))
	}

	work := fmt.tprintf("%s/work", cfg.index_dir)
	if cfg.work_dir != "" {
		work = cfg.work_dir
	}
	// Spill files stay open between appends when descriptors allow: half
	// the limit, the rest being for blk files, run files and the unknown.
	// Capped: an "unlimited" answer is not a promise (macOS enforces a
	// separate per-process maximum).
	scatter_set_fd_budget(int(min(raise_open_file_limit() / 2, 32768)))
	scatter_init(&b.sc_history, fmt.tprintf("%s/history", work), b.n_buckets, allocator) or_return
	scatter_init(&b.sc_txloc, fmt.tprintf("%s/txloc", work), b.n_buckets, allocator) or_return
	scatter_init(&b.sc_joinf, fmt.tprintf("%s/joinf", work), b.n_buckets, allocator) or_return
	scatter_init(&b.sc_joins, fmt.tprintf("%s/joins", work), b.n_buckets, allocator) or_return

	// The filter indexes the part of the key every lookup knows: the
	// scripthash or txid. A compact index keeps only 8 bytes of it, and its
	// keys are shorter than 32 bytes altogether — at 32 the filter hashed
	// whole keys, one entry per row, and could answer no scan at all.
	// (Recorded in each database's manifest; an index built before this
	// keeps the filter it has, and scans on it simply are not narrowed.)
	filter_prefix := 8 if cfg.compact else 32
	b.db_history = munin.db_create(
		fmt.tprintf("%s/history", cfg.index_dir),
		munin.Config {
			bucket_bits       = cfg.bucket_bits,
			filter_prefix_len = filter_prefix,
		},
		allocator,
	) or_return
	b.db_txloc = munin.db_create(
		fmt.tprintf("%s/txloc", cfg.index_dir),
		munin.Config {
			bucket_bits       = cfg.bucket_bits,
			filter_prefix_len = filter_prefix,
		},
		allocator,
	) or_return
	b.db_spends = munin.db_create(
		fmt.tprintf("%s/spends", cfg.index_dir),
		munin.Config {
			bucket_bits       = cfg.bucket_bits,
			filter_prefix_len = filter_prefix,
		},
		allocator,
	) or_return

	// --- worker pool ------------------------------------------------------
	
	// One pool PER PHASE: thread.pool_finish drains the queue and then
	// permanently joins the worker threads, so a finished pool silently
	// degrades every later phase to single-threaded execution on the
	// calling thread.
	workers := cfg.workers
	if workers <= 0 {
		workers = os.get_processor_core_count()
	}

	// --- phase 1: parse and scatter --------------------------------------
	build_status_set("phase 1: parsing and scattering blocks")
	phase1_start := time.now()
	// Phase 1 computes every txid; the store keeps them (txid_store.odin).
	// Whatever an interrupted build left is not worth trusting.
	txid_store_remove(cfg.index_dir)
	if !cfg.txids_off {
		b.txids = txid_store_open(cfg.index_dir, true, allocator) or_return
	}
	workers1: int
	workers1, b.p1_scatter_budget = p1_plan(cfg, workers)
	pool1: thread.Pool
	thread.pool_init(&pool1, allocator, workers1)
	// Worker threads must inherit the logger; they do not inherit the
	// context on their own.
	for t in pool1.threads {
		t.init_context = context
	}
	thread.pool_start(&pool1)
	p1_tasks := make([]P1_Task, len(b.files), allocator)
	defer delete(p1_tasks, allocator)
	for &f, i in b.files {
		p1_tasks[i] = P1_Task {
			b          = &b,
			file_index = i,
		}
		if f.file_no not_in b.heights_by_file {
			continue // file holds no main-chain blocks
		}
		thread.pool_add_task(&pool1, allocator, p1_task_proc, &p1_tasks[i], i)
	}
	thread.pool_finish(&pool1)
	thread.pool_destroy(&pool1)
	if b.first_err != nil {
		return b.first_err
	}
	if b.txids != nil {
		txid_store_sync(b.txids) or_return
		dir_sync(cfg.index_dir) or_return
		txid_store_close(b.txids)
		b.txids = nil
	}
	log.infof(
		"hugin: phase 1 done in %v: %d files, %d txs",
		time.since(phase1_start),
		len(b.files),
		sync.atomic_load(&b.txs_done),
	)

	// --- phase 2: join ----------------------------------------------------
	// A phase-2 worker holds both join buckets plus an equal-sized sort
	// buffer for each. Freed memory is not necessarily returned to the OS,
	// so an over-wide phase 2 also raises the baseline phase 3 starts from.
	p2_joinf := scatter_largest_bucket_bytes(&b.sc_joinf, JOINF_ROW_SIZE)
	p2_joins := scatter_largest_bucket_bytes(&b.sc_joins, JOINS_ROW_SIZE)
	p2_max := p2_joinf + p2_joins
	p2_mean := scatter_mean_bucket_bytes(&b.sc_joinf, JOINF_ROW_SIZE) +
		scatter_mean_bucket_bytes(&b.sc_joins, JOINS_ROW_SIZE)
	// Printed so the estimate can be checked against actual RSS. The
	// arithmetic behind these caps is not yet validated on a real chain.
	log.infof(
		"hugin: phase 2: largest joinf bucket %d MB, joins %d MB, rss %d MB",
		p2_joinf / (1024 * 1024),
		p2_joins / (1024 * 1024),
		proc_rss_mb(),
	)
	workers2 := workers_for_memory(cfg, workers, p2_max, p2_mean, "phase 2")
	log.infof(
		"hugin: phase 2: joining %d buckets on %d workers (each: load, sort, derive history rows, ingest spends)",
		b.n_buckets,
		workers2,
	)
	build_status_set("phase 2: resolving spends")
	phase2_start := time.now()
	pool2: thread.Pool
	thread.pool_init(&pool2, allocator, workers2)
	for t in pool2.threads {
		t.init_context = context
	}
	thread.pool_start(&pool2)
	p2_tasks := make([]P2_Task, b.n_buckets, allocator)
	defer delete(p2_tasks, allocator)
	for bucket in 0 ..< b.n_buckets {
		p2_tasks[bucket] = P2_Task {
			b      = &b,
			bucket = bucket,
		}
		thread.pool_add_task(&pool2, allocator, p2_task_proc, &p2_tasks[bucket], bucket)
	}
	thread.pool_finish(&pool2)
	thread.pool_destroy(&pool2)
	if b.first_err != nil {
		return b.first_err
	}
	total_fundings, total_spends := 0, 0
	for &t in p2_tasks {
		total_fundings += t.funding_rows
		total_spends += t.spend_rows
	}
	log.infof(
		"hugin: phase 2 done in %v: %d funding rows, %d spend rows, spends keyspace ingested",
		time.since(phase2_start),
		total_fundings,
		total_spends,
	)

	// --- phase 3: sort and ingest -----------------------------------------
	// Each worker loads a whole bucket and allocates an equal-sized sort
	// buffer, so this is the phase whose peak memory is both largest and
	// exactly predictable.
	p3_hist := scatter_largest_bucket_bytes(&b.sc_history, HISTORY_ROW_SIZE)
	p3_txloc := scatter_largest_bucket_bytes(&b.sc_txloc, TXLOC_ROW_SIZE)
	p3_bucket := max(p3_hist, p3_txloc)
	log.infof(
		"hugin: phase 3: largest history bucket %d MB (%d rows), txloc %d MB (%d rows)",
		p3_hist / (1024 * 1024),
		scatter_largest_bucket_rows(&b.sc_history),
		p3_txloc / (1024 * 1024),
		scatter_largest_bucket_rows(&b.sc_txloc),
	)
	p3_mean := max(
		scatter_mean_bucket_bytes(&b.sc_history, HISTORY_ROW_SIZE),
		scatter_mean_bucket_bytes(&b.sc_txloc, TXLOC_ROW_SIZE),
	)
	workers3 := workers_for_memory(cfg, workers, p3_bucket, p3_mean, "phase 3")
	log.infof(
		"hugin: phase 3: sorting and ingesting %d history+txloc buckets on %d workers (largest bucket %d MB, rss %d MB)",
		2 * b.n_buckets,
		workers3,
		p3_bucket / (1024 * 1024),
		proc_rss_mb(),
	)
	build_status_set("phase 3: sorting and ingesting the index")
	phase3_start := time.now()
	pool3: thread.Pool
	thread.pool_init(&pool3, allocator, workers3)
	for t in pool3.threads {
		t.init_context = context
	}
	thread.pool_start(&pool3)
	p3_tasks := make([]P3_Task, 2 * b.n_buckets, allocator)
	defer delete(p3_tasks, allocator)
	for bucket in 0 ..< b.n_buckets {
		p3_tasks[bucket * 2 + 0] = P3_Task{b = &b, bucket = bucket, keyspace = .History}
		p3_tasks[bucket * 2 + 1] = P3_Task{b = &b, bucket = bucket, keyspace = .Txloc}
		thread.pool_add_task(&pool3, allocator, p3_task_proc, &p3_tasks[bucket * 2 + 0], bucket)
		thread.pool_add_task(&pool3, allocator, p3_task_proc, &p3_tasks[bucket * 2 + 1], bucket)
	}
	thread.pool_finish(&pool3)
	thread.pool_destroy(&pool3)
	if b.first_err != nil {
		return b.first_err
	}

	munin.db_commit(b.db_history) or_return
	munin.db_commit(b.db_txloc) or_return
	munin.db_commit(b.db_spends) or_return
	log.infof("hugin: phase 3 done in %v", time.since(phase3_start))

	// The work directory is scratch; the index is committed.
	scatter_remove_all(&b.sc_history)
	scatter_remove_all(&b.sc_txloc)
	scatter_remove_all(&b.sc_joinf)
	scatter_remove_all(&b.sc_joins)
	os.remove(work)

	// The checkpoint records the indexed tip: the main body's top. Blocks
	// above it are catch-up's job (they belong in the recent tier).
	checkpoint_write(cfg.index_dir, u32(main_tip), b.chain[main_tip].hash) or_return

	log.infof(
		"hugin: bulk build complete in %v: main body to height %d (chain tip %d; run catchup for the rest)",
		time.since(start_time),
		main_tip,
		tip,
	)
	return nil
}

@(private = "file")
build_teardown :: proc(b: ^Build) {
	if b.txids != nil {txid_store_close(b.txids)}
	if b.db_history != nil {munin.db_close(b.db_history)}
	if b.db_txloc != nil {munin.db_close(b.db_txloc)}
	if b.db_spends != nil {munin.db_close(b.db_spends)}
	if b.sc_history.dir != "" {scatter_destroy(&b.sc_history)}
	if b.sc_txloc.dir != "" {scatter_destroy(&b.sc_txloc)}
	if b.sc_joinf.dir != "" {scatter_destroy(&b.sc_joinf)}
	if b.sc_joins.dir != "" {scatter_destroy(&b.sc_joins)}
	for _, &lst in b.heights_by_file {delete(lst)}
	delete(b.heights_by_file)
	delete(b.file_index)
	delete(b.chain, b.allocator)
	if b.files != nil {blkfiles_destroy(b.files, b.allocator)}
}

// ---------------------------------------------------------------------------
// Phase 1 task: one blk file.

P1_Task :: struct {
	b:          ^Build,
	file_index: int,
	err:        Error,
}

@(private = "file")
p1_task_proc :: proc(task: thread.Task) {
	// Pool threads own a temp arena that nothing else resets; without
	// this every tprintf and stat in a task stayed allocated until the
	// process exited — gigabytes over a full build.
	defer free_all(context.temp_allocator)
	t := cast(^P1_Task)task.data
	if build_should_stop(t.b) {
		// Not recorded through build_set_err when another task failed
		// first: that task's error is the one to report.
		t.err = Usage_Error.Cancelled
		if stop_was_requested() {
			build_set_err(t.b, t.err)
		}
		return
	}
	t.err = p1_run(t.b, t.file_index)
	build_set_err(t.b, t.err)
}

@(private = "file")
P0_Task :: struct {
	f:       ^Blk_File,
	magic:   [4]u8,
	entries: [dynamic]Header_Entry,
	err:     Error,
	done:    ^int, // atomic, shared: files finished
	total:   int,
}

@(private = "file")
p0_task_proc :: proc(task: thread.Task) {
	defer free_all(context.temp_allocator)
	t := cast(^P0_Task)task.data
	if stop_was_requested() {
		t.err = Usage_Error.Cancelled
		return
	}
	it: Blk_Record_Iter
	blk_record_iter_init(&it, t.f, t.magic)
	for {
		rec, ok := blk_record_iter_next(&it)
		if !ok {break}
		e, herr := header_entry_from_record(t.f, rec)
		if herr != nil {
			t.err = herr
			return
		}
		append(&t.entries, e)
	}
	if it.err != nil {
		log.errorf("hugin: bad framing in %s: %v", t.f.path, it.err)
		t.err = it.err
		return
	}
	if done := sync.atomic_add(t.done, 1) + 1; done % 500 == 0 {
		log.infof("hugin: phase 0: scanning headers, %d/%d files", done, t.total)
	}
}

@(private = "file")
p1_run :: proc(b: ^Build, file_index: int) -> (err: Error) {
	f := &b.files[file_index]
	heights, has := b.heights_by_file[f.file_no]
	if !has {
		return nil
	}

	ws_txloc, ws_joinf, ws_joins: Worker_Scatter
	worker_scatter_init(&ws_txloc, &b.sc_txloc, TXLOC_ROW_SIZE, budget = b.p1_scatter_budget)
	worker_scatter_init(&ws_joinf, &b.sc_joinf, JOINF_ROW_SIZE, budget = b.p1_scatter_budget)
	worker_scatter_init(&ws_joins, &b.sc_joins, JOINS_ROW_SIZE, budget = b.p1_scatter_budget)
	defer {
		worker_scatter_destroy(&ws_txloc)
		worker_scatter_destroy(&ws_joinf)
		worker_scatter_destroy(&ws_joins)
	}

	trow: [TXLOC_ROW_SIZE]byte
	jfrow: [JOINF_ROW_SIZE]byte
	jsrow: [JOINS_ROW_SIZE]byte

	bits := b.cfg.bucket_bits
	txs: u64

	// De-obfuscation scratch, reused per block; a no-op slice pass-through
	// on plain datadirs.
	deobf := make([dynamic]byte)
	defer delete(deobf)
	block_txids := make([dynamic][32]u8)
	defer delete(block_txids)

	for height in heights {
		h := &b.chain[height]
		clear(&block_txids)
		block, berr := blk_payload_bytes(f, h.offset, h.length, &deobf)
		if berr != nil {
			log.errorf("hugin: block at height %d extends past %s", height, f.path)
			return berr
		}

		it: Tx_Iter
		tx_iter_init(&it, block) or_return
		// The block is held to its header's merkle root either by the
		// walk or, when the txids are being stored, by the store: writing
		// a record works the same tree out, so it is not done twice.
		it.verify_merkle = b.txids == nil
		for {
			tx, ok := tx_iter_next(&it)
			if !ok {break}
			txnum := u32(it.index - 1)
			txs += 1
			if b.txids != nil {
				append(&block_txids, tx.txid)
			}

			// txloc row: absolute offset of the tx within the blk file.
			txloc_row_encode(
				trow[:],
				tx.txid,
				u16(f.file_no),
				h.offset + tx.offset,
				u32(len(tx.raw)),
				height,
			)
			worker_scatter_add(&ws_txloc, key_bucket(trow[:], bits), trow[:]) or_return

			// Outputs: funding join rows only. Phase 2 derives the history
			// funding rows from these, so no separate history scatter.
			oit: Tx_Output_Iter
			tx_output_iter_init(&oit, &tx)
			for {
				out, vout, ook := tx_output_iter_next(&oit)
				if !ook {break}
				sh := scripthash(out.script)
				joinf_row_encode(jfrow[:], tx.txid, u32(vout), sh, out.value, height, txnum)
				worker_scatter_add(&ws_joinf, key_bucket(jfrow[:], bits), jfrow[:]) or_return
			}

			// Inputs: spend join rows. Phase 2 ingests these directly as
			// the spends keyspace. Coinbase has none.
			if !tx.is_coinbase {
				iit: Tx_Input_Iter
				tx_input_iter_init(&iit, &tx)
				for {
					inp, vin, iok := tx_input_iter_next(&iit)
					if !iok {break}
					joins_row_encode(jsrow[:], inp.prev_txid, inp.vout, height, txnum, u32(vin))
					worker_scatter_add(&ws_joins, key_bucket(jsrow[:], bits), jsrow[:]) or_return
				}
			}
		}
		if it.err != nil {
			log.errorf("hugin: bad transaction data at height %d in %s: %v", height, f.path, it.err)
			return it.err
		}
		if b.txids != nil {
			mroot: [32]u8
			copy(mroot[:], h.raw[36:68])
			if perr := txid_store_put(b.txids, height, h.hash, block_txids[:], &mroot); perr != nil {
				log.errorf("hugin: block at height %d in %s: %v", height, f.path, perr)
				return perr
			}
		}
	}

	worker_scatter_flush(&ws_txloc) or_return
	worker_scatter_flush(&ws_joinf) or_return
	worker_scatter_flush(&ws_joins) or_return

	sync.atomic_add(&b.txs_done, txs)
	done := sync.atomic_add(&b.files_done, 1) + 1
	log.infof(
		"hugin: phase 1: %s done (%d blocks, %d txs) [%d/%d files]",
		f.path,
		len(heights),
		txs,
		done,
		len(b.files),
	)
	return nil
}

// ---------------------------------------------------------------------------
// Phase 2 task: one join bucket.

P2_Task :: struct {
	b:            ^Build,
	bucket:       int,
	funding_rows: int,
	spend_rows:   int,
	err:          Error,
}

@(private = "file")
p2_task_proc :: proc(task: thread.Task) {
	// Pool threads own a temp arena that nothing else resets; without
	// this every tprintf and stat in a task stayed allocated until the
	// process exited — gigabytes over a full build.
	defer free_all(context.temp_allocator)
	t := cast(^P2_Task)task.data
	if build_should_stop(t.b) {
		// Not recorded through build_set_err when another task failed
		// first: that task's error is the one to report.
		t.err = Usage_Error.Cancelled
		if stop_was_requested() {
			build_set_err(t.b, t.err)
		}
		return
	}
	ws: Worker_Scatter
	worker_scatter_init(&ws, &t.b.sc_history, HISTORY_ROW_SIZE)
	defer worker_scatter_destroy(&ws)

	t.funding_rows, t.spend_rows, t.err = join_bucket(
		&t.b.sc_joinf,
		&t.b.sc_joins,
		t.bucket,
		&ws,
		t.b.cfg.bucket_bits,
		t.b.db_spends,
		t.b.cfg.compact,
	)
	if t.err == nil {
		t.err = worker_scatter_flush(&ws)
	}
	build_set_err(t.b, t.err)

	build_progress_tick(t.b, &t.b.p2_done, t.b.n_buckets, "phase 2: joined")
}

// ---------------------------------------------------------------------------
// Phase 3 task: one bucket of one keyspace.

P3_Keyspace :: enum {
	History,
	Txloc,
}

P3_Task :: struct {
	b:        ^Build,
	bucket:   int,
	keyspace: P3_Keyspace,
	err:      Error,
}

@(private = "file")
p3_task_proc :: proc(task: thread.Task) {
	// Pool threads own a temp arena that nothing else resets; without
	// this every tprintf and stat in a task stayed allocated until the
	// process exited — gigabytes over a full build.
	defer free_all(context.temp_allocator)
	t := cast(^P3_Task)task.data
	if build_should_stop(t.b) {
		// Not recorded through build_set_err when another task failed
		// first: that task's error is the one to report.
		t.err = Usage_Error.Cancelled
		if stop_was_requested() {
			build_set_err(t.b, t.err)
		}
		return
	}
	t.err = p3_run(t.b, t.bucket, t.keyspace)
	build_set_err(t.b, t.err)

	build_progress_tick(t.b, &t.b.p3_done, 2 * t.b.n_buckets, "phase 3: sorted and ingested")
}

Compact_Keyspace :: enum {
	History,
	Txloc,
	Spends,
}

// compact_ingest converts full rows to their compact form, re-sorts (the
// full-key order does not survive prefix truncation: bytes 8..31 of the
// hash broke ties that the compact key breaks differently), and ingests
// one bucket. Shared by the bulk build and tier promotion.
compact_ingest :: proc(db: ^munin.Db, bucket: u32, data: []byte, ks: Compact_Keyspace) -> (err: Error) {
	full_size, crow, ckey: int
	switch ks {
	case .History:
		full_size = HISTORY_ROW_SIZE
		crow = C_HISTORY_ROW_SIZE
		ckey = C_HISTORY_KEY_LEN
	case .Txloc:
		full_size = TXLOC_ROW_SIZE
		crow = C_TXLOC_ROW_SIZE
		ckey = C_TXLOC_KEY_LEN
	case .Spends:
		full_size = SPENDS_ROW_SIZE
		crow = C_SPENDS_ROW_SIZE
		ckey = C_SPENDS_KEY_LEN
	}
	n := len(data) / full_size
	if n == 0 {
		return nil
	}
	cdata := make([]byte, n * crow)
	defer delete(cdata)
	for i in 0 ..< n {
		src := data[i * full_size:(i + 1) * full_size]
		dst := cdata[i * crow:(i + 1) * crow]
		switch ks {
		case .History:
			history_row_compact(src, dst)
		case .Txloc:
			txloc_row_compact(src, dst)
		case .Spends:
			spends_row_compact(src, dst)
		}
	}
	scratch := make([]byte, len(cdata))
	defer delete(scratch)
	radix_sort_rows(cdata, crow, ckey, scratch)

	ing := munin.ingest_begin(db, bucket) or_return
	for i in 0 ..< n {
		row := cdata[i * crow:(i + 1) * crow]
		if i > 0 && bytes_equal(cdata[(i - 1) * crow:][:ckey], row[:ckey]) {
			// Real entries have unique compact keys by construction (disk
			// locations and io slots are unique); a duplicate means the
			// same row was fed twice.
			munin.ingest_abort(ing)
			return Corruption.Bad_Record
		}
		if aerr := munin.ingest_add(ing, row[:ckey], row[ckey:]); aerr != nil {
			munin.ingest_abort(ing) // or the half-written run and its handle stay behind
			return aerr
		}
	}
	if _, ferr := munin.ingest_finish(ing); ferr != nil {
		return ferr
	}
	return nil
}

@(private = "file")
p3_run :: proc(b: ^Build, bucket: int, keyspace: P3_Keyspace) -> (err: Error) {
	sc: ^Scatter
	db: ^munin.Db
	row_size, key_len: int
	switch keyspace {
	case .History:
		sc = &b.sc_history
		db = b.db_history
		row_size = HISTORY_ROW_SIZE
		key_len = HISTORY_KEY_LEN
	case .Txloc:
		sc = &b.sc_txloc
		db = b.db_txloc
		row_size = TXLOC_ROW_SIZE
		key_len = TXLOC_KEY_LEN
	}

	data := scatter_read_bucket(sc, bucket) or_return
	defer delete(data)
	// In memory now: free the spill file so the index being written below
	// can reuse the space.
	scatter_delete_bucket(sc, bucket)
	if len(data) == 0 {
		return nil
	}
	if len(data) % row_size != 0 {
		return Corruption.Bad_Record
	}
	n := len(data) / row_size

	if b.cfg.compact {
		// BIP-30 duplicate txids keep both rows in compact form (their
		// disk locations differ); queries pick the later height.
		return compact_ingest(
			db,
			u32(bucket),
			data,
			.History if keyspace == .History else .Txloc,
		)
	}

	scratch := make([]byte, len(data))
	defer delete(scratch)
	radix_sort_rows(data, row_size, key_len, scratch)

	ing := munin.ingest_begin(db, u32(bucket)) or_return
	added := 0
	for i in 0 ..< n {
		row := data[i * row_size:(i + 1) * row_size]
		key := row[:key_len]
		value := row[key_len:]

		if i + 1 < n {
			next := data[(i + 1) * row_size:]
			if bytes_equal(key, next[:key_len]) {
				// Duplicate key. For txloc this is BIP-30: identical
				// coinbase txids at two heights, later height wins — skip
				// this earlier row. Rows are height-ordered within equal
				// txids because phase 1 encodes height into the value and
				// the radix sort is stable only over the key, so compare
				// heights explicitly.
				if keyspace == .Txloc {
					v_this := txloc_value_decode(value)
					v_next := txloc_value_decode(next[key_len:key_len + 14])
					h_this := v_this.height
					h_next := v_next.height
					// A txid can repeat across blocks (a duplicated
					// coinbase) but never within one. Same height means
					// the same row was fed twice — keeping one and
					// carrying on would hide that.
					if h_this == h_next {
						log.errorf(
							"hugin: transaction %02x%02x%02x%02x... appears twice at height %d",
							key[31], key[30], key[29], key[28],
							h_this,
						)
						munin.ingest_abort(ing)
						return Corruption.Bad_Record
					}
					if h_this <= h_next {
						continue // later height wins
					}
					// This row is the later one: skip the next instead by
					// swapping it forward.
					copy(next[:row_size], row)
					continue
				}
				// Any other keyspace: duplicate keys are impossible on a
				// valid chain.
				log.errorf(
					"hugin: duplicate key in %v bucket %04x",
					keyspace,
					bucket,
				)
				munin.ingest_abort(ing)
				return Corruption.Bad_Record
			}
		}
		if aerr := munin.ingest_add(ing, key, value); aerr != nil {
			munin.ingest_abort(ing)
			return aerr
		}
		added += 1
	}
	_, ferr := munin.ingest_finish(ing)
	if ferr != nil {
		return ferr
	}
	_ = added
	return nil
}

@(private)
bytes_equal :: proc "contextless" (a, b: []byte) -> bool {
	if len(a) != len(b) {return false}
	for i in 0 ..< len(a) {
		if a[i] != b[i] {return false}
	}
	return true
}
