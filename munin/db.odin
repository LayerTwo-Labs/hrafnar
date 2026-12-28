package munin

// Db lifecycle: create, open (with recovery), commit, point get, iterators.

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"

Db :: struct {
	dir:            string, // owned
	cfg:            Config,
	manifest:       Manifest,
	runs:           map[u64]^Run, // open runs by id
	bucket_runs:    map[u32][dynamic]^Run, // open runs grouped by bucket
	cache:          Cache,
	mu:             sync.Mutex, // guards manifest, runs, ingests, pending
	active_ingests: map[u32]^Ingest,
	pending_runs:   [dynamic]Manifest_Run, // finished ingests awaiting commit
	obsolete:       [dynamic]^Run, // dropped from manifest, pinned by iterators
	// Staged compactions (db_compact_bucket with staged = true): merged in
	// memory and on disk, not yet in the manifest. See db_compact_commit.
	staged_new:     [dynamic]Manifest_Run, // records for the merged runs
	staged_dropped: map[u64]struct {}, // ids of the runs they replace
	staged_old:     [dynamic]^Run, // those runs' handles; files still on disk
	// Leave a compacted-away run's file on disk instead of unlinking it.
	// Pins protect readers on THIS handle only. A second, read-only handle
	// on the same directory still lists the old runs and opens them
	// lazily, so unlinking at once turns its next read into Not_Exist.
	// With this set the file simply becomes an orphan, and the owner's
	// next db_open removes it — by which time such a reader has reopened.
	keep_retired_files: bool,
	// Tests only: make the directory sync after a manifest rename fail.
	debug_fail_dir_sync: bool,
	allocator:      runtime.Allocator,
}

@(private)
run_path :: proc(dir: string, run_id: u64) -> string {
	return fmt.tprintf("%s/%08x.run", dir, run_id)
}

@(private)
os_remove_best_effort :: proc(path: string) {
	if rerr := os.remove(path); rerr != nil {
		log.warnf("munin: could not delete %s: %v", path, rerr)
	}
}

// ensure_dir is make_directory_all treating an existing path as success
// (os.make_directory_all returns .Exist for one, unlike most mkdir -p
// analogues).
@(private)
ensure_dir :: proc(dir: string) -> Error {
	merr := os.make_directory_all(dir)
	if merr != nil {
		if ge, is_ge := merr.(os.General_Error); is_ge && ge == .Exist {
			return nil
		}
		return merr
	}
	return nil
}

db_create :: proc(
	dir: string,
	cfg: Config,
	allocator := context.allocator,
) -> (
	db: ^Db,
	err: Error,
) {
	cfg := config_fill_defaults(cfg)
	config_validate(cfg) or_return

	ensure_dir(dir) or_return

	manifest_path := fmt.tprintf("%s/%s", dir, MANIFEST_NAME)
	if _, serr := os.stat(manifest_path, context.temp_allocator); serr == nil {
		return nil, os.Error(os.General_Error.Exist)
	}

	db = db_alloc(dir, cfg, allocator) or_return
	manifest_init(&db.manifest, cfg, allocator)

	_, werr := manifest_write(dir, &db.manifest)
	if werr != nil {
		db_free(db)
		return nil, werr
	}
	return db, nil
}

// db_open opens an existing database.
//
// read_only opens it without modifying the directory: no stale tmp manifest
// is discarded and no orphan run is deleted. Those cleanups are only safe
// for the one handle that owns the directory — a run file that is not in
// the manifest is an orphan to that owner, but to anyone else it may be
// another handle's ingest or compaction output, written and not yet
// committed. Deleting it there loses the data and leaves the owner to
// commit a manifest that names a missing file.
//
// cache_bytes sizes this handle's block cache (0 = the default). It is the
// one setting the manifest does not record: it belongs to the process
// opening the database, not to the files. There used to be no way to pass
// it, so every handle took the 256 MiB default whatever its owner wanted.
db_open :: proc(
	dir: string,
	allocator := context.allocator,
	read_only := false,
	cache_bytes := 0,
) -> (
	db: ^Db,
	err: Error,
) {
	m, merr := manifest_read(dir, allocator)
	if merr != nil {
		// A tmp manifest without a real one is a crash before the rename
		// committed: a complete but unpublished generation. Never promote
		// it; the caller was never told it committed.
		if !read_only && os_is_not_exist(merr) {
			tmp := fmt.tprintf("%s/%s", dir, MANIFEST_TMP_NAME)
			if _, terr := os.stat(tmp, context.temp_allocator); terr == nil {
				log.warnf("munin: discarding uncommitted %s", tmp)
				os.remove(tmp)
			}
		}
		return nil, merr
	}

	cfg := config_fill_defaults(
		Config {
			bucket_bits         = m.bucket_bits,
			key_only            = m.key_only,
			filter_prefix_len   = int(m.prefix_len) if m.has_filter else 0,
			filter_bits_per_key = int(m.bits_per_key),
			cache_bytes         = max(cache_bytes, 0),
		},
	)

	aerr: Error
	db, aerr = db_alloc(dir, cfg, allocator)
	if aerr != nil {
		manifest_destroy(&m, allocator)
		return nil, aerr
	}
	db.manifest = m
	// The named return db must keep pointing at the allocation for this
	// cleanup to work, so error paths below set err and return rather than
	// returning a nil db directly.
	defer if err != nil {
		db_free(db)
		db = nil
	}

	// Leftover tmp manifest from a crash after a successful generation was
	// already committed: stale, discard.
	tmp := fmt.tprintf("%s/%s", dir, MANIFEST_TMP_NAME)
	if _, terr := os.stat(tmp, context.temp_allocator); !read_only && terr == nil {
		log.warnf("munin: discarding stale %s", tmp)
		os.remove(tmp)
	}

	// Register every referenced run WITHOUT touching its file: opening and
	// verifying thousands of runs here costs tens of seconds on slow
	// disks, and queries reach a handful. The manifest's size claim is
	// enforced on each run's first use.
	for &mr in db.manifest.runs {
		path := fmt.tprintf("%s/%08x.run", dir, mr.run_id)
		r := run_make_lazy(path, mr.run_id, mr.file_size, &db.cache, allocator) or_return
		db_track_run(db, mr.bucket, r)
	}

	// Any .run file not in the manifest is an orphan from an interrupted
	// write: log and delete.
	if !read_only {
		db_delete_orphans(db) or_return
	}
	return db, nil
}

db_close :: proc(db: ^Db) {
	if db == nil {return}
	db_free(db)
}

// db_commit publishes all finished ingests: rewrites the manifest with the
// full durability protocol, then opens the new runs for reading.
db_commit :: proc(db: ^Db) -> (err: Error) {
	sync.mutex_lock(&db.mu)
	defer sync.mutex_unlock(&db.mu)

	if len(db.pending_runs) == 0 {
		return nil
	}

	old_count := len(db.manifest.runs)
	append(&db.manifest.runs, ..db.pending_runs[:])
	clear(&db.pending_runs)

	published, werr := manifest_write(db.dir, &db.manifest, db.debug_fail_dir_sync)
	if werr != nil && !published {
		// Roll the in-memory manifest back; the files stay on disk as
		// orphans for the next open to clean.
		for &mr in db.manifest.runs[old_count:] {
			delete(mr.min_key, db.allocator)
			delete(mr.max_key, db.allocator)
		}
		resize(&db.manifest.runs, old_count)
		return werr
	}

	for &mr in db.manifest.runs[old_count:] {
		path := fmt.tprintf("%s/%08x.run", db.dir, mr.run_id)
		r := run_make_lazy(path, mr.run_id, mr.file_size, &db.cache, db.allocator) or_return
		db_track_run(db, mr.bucket, r)
	}
	// Non-nil here means: published (this handle and every reader now see
	// the new runs) but not known to be durable.
	return werr
}

// db_get returns a copy of the value for key, allocated from the given
// allocator.
db_get :: proc(
	db: ^Db,
	key: []byte,
	allocator := context.allocator,
) -> (
	value: []byte,
	found: bool,
	err: Error,
) {
	bucket := bucket_of(key, db.cfg.bucket_bits) or_return

	// Snapshot and pin under the lock so compaction cannot delete a run
	// out from under the read.
	sync.mutex_lock(&db.mu)
	candidates := make([dynamic]^Run, context.temp_allocator)
	// Indexing the map inside the for-header iterates the entry by
	// reference and crashes on a missing bucket; fetch with comma-ok.
	if runs, has := db.bucket_runs[bucket]; has {
		for r in runs {
			r.refs += 1
			append(&candidates, r)
		}
	}
	sync.mutex_unlock(&db.mu)
	defer {
		sync.mutex_lock(&db.mu)
		for r in candidates {
			r.refs -= 1
		}
		db_sweep_obsolete(db)
		sync.mutex_unlock(&db.mu)
	}

	for r in candidates {
		if !run_filter_check(r, key) {
			continue
		}
		it: Run_Iter
		run_iter_init(&it, r, context.temp_allocator)
		defer run_iter_destroy(&it)
		run_iter_seek(&it, key)
		if it.err != nil {
			return nil, false, it.err
		}
		if run_iter_valid(&it) && string(run_iter_key(&it)) == string(key) {
			v := run_iter_value(&it)
			value = make([]byte, len(v), allocator)
			copy(value, v)
			return value, true, nil
		}
	}
	return nil, false, nil
}

// iter_make returns a merging iterator over every run in the database.
// Additional sources (a caller's in-memory tier) attach via
// iter_add_source before the first seek.
iter_make :: proc(db: ^Db, allocator := context.allocator) -> ^Iter {
	it := new(Iter, allocator)
	iter_init(it, allocator)
	it.db = db

	sync.mutex_lock(&db.mu)
	for _, r in db.runs {
		r.refs += 1
		iter_add_run(it, r)
	}
	sync.mutex_unlock(&db.mu)
	return it
}

// iter_make_bucket returns a merging iterator over a single bucket's runs
// — the right tool whenever the key prefix determines the bucket, which
// turns a merge over thousands of runs into one over a handful.
//
// prefix, when given, is a promise: the caller will only read keys that
// start with it (seek at or after it, stop at the first key without it).
// Runs whose filter proves they hold no such key are then left out, so a
// scan costs a seek — an index search and usually a block read — only in
// the runs that can contribute. Without it, a scan for one prefix paid
// that in every run of the bucket, and a bucket collects a run per ingest
// until it is merged. Keys outside the prefix may be missing from what
// such an iterator returns; a caller that needs them must not pass one.
iter_make_bucket :: proc(db: ^Db, bucket: u32, allocator := context.allocator, prefix: []byte = nil) -> ^Iter {
	it := new(Iter, allocator)
	iter_init(it, allocator)
	it.db = db

	// Pin under the lock; consult filters outside it (loading one reads
	// the file).
	pinned := make([dynamic]^Run, context.temp_allocator)
	sync.mutex_lock(&db.mu)
	if runs, has := db.bucket_runs[bucket]; has {
		for r in runs {
			r.refs += 1
			append(&pinned, r)
		}
	}
	sync.mutex_unlock(&db.mu)

	skipped := 0
	for r, i in pinned {
		if len(prefix) > 0 && !run_filter_check_prefix(r, prefix) {
			pinned[skipped], pinned[i] = pinned[i], pinned[skipped]
			skipped += 1
			continue
		}
		iter_add_run(it, r)
	}
	if skipped > 0 {
		sync.mutex_lock(&db.mu)
		for r in pinned[:skipped] {
			r.refs -= 1
		}
		db_sweep_obsolete(db)
		sync.mutex_unlock(&db.mu)
	}
	return it
}

// db_iter_closed unpins the iterator's runs, deleting any retired run
// whose last pin this was. Called from iter_close.
db_iter_closed :: proc(db: ^Db, it: ^Iter) {
	sync.mutex_lock(&db.mu)
	for &b in it.backends {
		if b.run_it != nil {
			b.run_it.run.refs -= 1
		}
	}
	db_sweep_obsolete(db)
	sync.mutex_unlock(&db.mu)
}

// db_sweep_obsolete deletes retired runs whose pin count reached zero.
// Caller holds db.mu.
@(private)
db_sweep_obsolete :: proc(db: ^Db) {
	i := 0
	for i < len(db.obsolete) {
		r := db.obsolete[i]
		if r.refs == 0 {
			db_delete_run_now(db, r)
			db.obsolete[i] = db.obsolete[len(db.obsolete) - 1]
			resize(&db.obsolete, len(db.obsolete) - 1)
			continue
		}
		i += 1
	}
}

// ---------------------------------------------------------------------------

@(private = "file")
db_alloc :: proc(
	dir: string,
	cfg: Config,
	allocator: runtime.Allocator,
) -> (
	db: ^Db,
	err: Error,
) {
	db = new(Db, allocator)
	perr: runtime.Allocator_Error
	db.dir, perr = clone_string(dir, allocator)
	if perr != nil {
		free(db, allocator)
		return nil, os.Error(perr)
	}
	db.cfg = cfg
	db.runs = make(map[u64]^Run, allocator)
	db.bucket_runs = make(map[u32][dynamic]^Run, allocator)
	db.active_ingests = make(map[u32]^Ingest, allocator)
	db.pending_runs = make([dynamic]Manifest_Run, allocator)
	db.obsolete = make([dynamic]^Run, allocator)
	db.staged_new = make([dynamic]Manifest_Run, allocator)
	db.staged_dropped = make(map[u64]struct {}, allocator)
	db.staged_old = make([dynamic]^Run, allocator)
	cache_init(&db.cache, cfg.cache_bytes, allocator)
	db.allocator = allocator
	return db, nil
}

@(private = "file")
db_free :: proc(db: ^Db) {
	for _, r in db.runs {
		run_close(r)
	}
	delete(db.runs)
	for r in db.obsolete {
		run_close(r)
	}
	delete(db.obsolete)
	// Staged but never committed: the manifest on disk still names the old
	// runs, whose files were left alone, so nothing is lost. The merged
	// files are orphans for the next open.
	for &mr in db.staged_new {
		delete(mr.min_key, db.allocator)
		delete(mr.max_key, db.allocator)
	}
	delete(db.staged_new)
	delete(db.staged_dropped)
	for r in db.staged_old {
		run_close(r)
	}
	delete(db.staged_old)
	for _, &lst in db.bucket_runs {
		delete(lst)
	}
	delete(db.bucket_runs)
	delete(db.active_ingests)
	for &mr in db.pending_runs {
		delete(mr.min_key, db.allocator)
		delete(mr.max_key, db.allocator)
	}
	delete(db.pending_runs)
	manifest_destroy(&db.manifest, db.allocator)
	cache_destroy(&db.cache)
	delete(db.dir, db.allocator)
	free(db, db.allocator)
}

@(private = "file")
db_track_run :: proc(db: ^Db, bucket: u32, r: ^Run) {
	db.runs[r.run_id] = r
	lst, ok := &db.bucket_runs[bucket]
	if !ok {
		db.bucket_runs[bucket] = make([dynamic]^Run, db.allocator)
		lst = &db.bucket_runs[bucket]
	}
	append(lst, r)
}

@(private = "file")
db_delete_orphans :: proc(db: ^Db) -> (err: Error) {
	entries, rerr := os.read_directory_by_path(db.dir, -1, context.temp_allocator)
	if rerr != nil {
		return rerr
	}
	removed := 0
	for e in entries {
		name := e.name
		if !strings.has_suffix(name, ".run") {
			continue
		}
		id, ok := strconv.parse_u64_of_base(strings.trim_suffix(name, ".run"), 16)
		known := false
		if ok {
			_, known = db.runs[id]
		}
		if !known {
			log.debugf("munin: deleting orphan run file %s", name)
			os.remove(fmt.tprintf("%s/%s", db.dir, name))
			removed += 1
		}
	}
	if removed > 0 {
		// Either retired by a compaction that left its inputs for a
		// reader (keep_retired_files), or written by an ingest or
		// compaction that never committed.
		log.infof("munin: removed %d run files in %s that the manifest no longer references", removed, db.dir)
	}
	return nil
}

@(private = "file")
os_is_not_exist :: proc(err: Error) -> bool {
	oe, ok := err.(os.Error)
	if !ok {return false}
	ge, gok := oe.(os.General_Error)
	return gok && ge == .Not_Exist
}
