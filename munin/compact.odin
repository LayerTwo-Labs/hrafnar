package munin

// In-bucket compaction: merge every run in a bucket into a single level-1
// run and atomically swap the manifest. Because keys are unique and never
// overwritten this is a plain k-way merge — no tombstones, no versions.
//
// Old run files pinned by open iterators are not deleted until the last
// iterator releases them (refcount-deferred deletion).

import "core:log"
import "core:sync"

// db_run_count reports how many runs the database holds in total. Every
// one of them costs a Run struct and a parsed manifest record each time
// the database is opened, so this is the number that makes reopening
// progressively more expensive when compaction falls behind.
db_run_count :: proc(db: ^Db) -> int {
	sync.mutex_lock(&db.mu)
	defer sync.mutex_unlock(&db.mu)
	return len(db.manifest.runs)
}

// db_bucket_run_count reports how many runs a bucket currently holds,
// the signal callers use to decide when compaction pays.
db_bucket_run_count :: proc(db: ^Db, bucket: u32) -> int {
	sync.mutex_lock(&db.mu)
	defer sync.mutex_unlock(&db.mu)
	if runs, has := db.bucket_runs[bucket]; has {
		return len(runs)
	}
	return 0
}

// db_compact_bucket merges all of a bucket's runs into one level-1 run.
// No-op when the bucket has fewer than two runs. Concurrent ingest into
// the same bucket is excluded via the same reservation ingests use.
//
// staged = false publishes at once: one manifest rewrite (the whole
// manifest, with two fsyncs) per call. That is the right cost for one
// bucket and ruinous for a sweep — thousands of buckets each rewriting a
// manifest that lists every run in the database.
//
// staged = true does the merge and switches this handle's readers to the
// merged run, but leaves the manifest and the old files alone until
// db_compact_commit, which publishes any number of staged merges with a
// single rewrite. Until then the directory is exactly what the manifest
// on disk describes, so stopping at any point loses nothing.
db_compact_bucket :: proc(db: ^Db, bucket: u32, staged := false) -> (err: Error) {
	if bucket >= 1 << db.cfg.bucket_bits {
		return Usage_Error.Wrong_Bucket
	}

	// Reserve the bucket against concurrent ingest/compaction.
	sync.mutex_lock(&db.mu)
	if bucket in db.active_ingests {
		sync.mutex_unlock(&db.mu)
		return Usage_Error.Bucket_Busy
	}
	db.active_ingests[bucket] = nil
	old_runs := make([dynamic]^Run, context.temp_allocator)
	if runs, has := db.bucket_runs[bucket]; has {
		for r in runs {
			append(&old_runs, r)
		}
	}
	if len(old_runs) < 2 {
		delete_key(&db.active_ingests, bucket)
		sync.mutex_unlock(&db.mu)
		return nil
	}
	// Pin the inputs for the duration of the merge.
	for r in old_runs {r.refs += 1}
	run_id := db.manifest.next_run_id
	db.manifest.next_run_id += 1
	sync.mutex_unlock(&db.mu)

	defer {
		sync.mutex_lock(&db.mu)
		delete_key(&db.active_ingests, bucket)
		sync.mutex_unlock(&db.mu)
	}
	unpin := true
	defer if unpin {
		sync.mutex_lock(&db.mu)
		for r in old_runs {r.refs -= 1}
		sync.mutex_unlock(&db.mu)
	}

	// Merge into a new run file.
	it: Iter
	iter_init(&it, context.temp_allocator)
	defer iter_close(&it)
	for r in old_runs {
		iter_add_run(&it, r)
	}

	path := run_path(db.dir, run_id)
	w: Run_Writer
	run_writer_begin(
		&w,
		path,
		Run_Writer_Config {
			block_size          = db.cfg.block_size,
			restart_interval    = db.cfg.restart_interval,
			key_only            = db.cfg.key_only,
			filter_prefix_len   = db.cfg.filter_prefix_len,
			filter_bits_per_key = db.cfg.filter_bits_per_key,
		},
		db.allocator,
	) or_return
	// After a successful finish the writer's file handle is nil, so this
	// destroys buffers only; on an earlier error it also removes the
	// partial file.
	defer run_writer_abort(&w)

	iter_seek(&it, []byte{}) or_return
	for iter_valid(&it) {
		run_writer_add(&w, iter_key(&it), iter_value(&it)) or_return
		iter_next(&it) or_return
	}

	res := run_writer_finish(&w) or_return

	min_key := make([]byte, len(w.min_key), db.allocator)
	copy(min_key, w.min_key[:])
	max_key := make([]byte, len(w.max_key), db.allocator)
	copy(max_key, w.max_key[:])

	// Swap the manifest: drop the old records, add the new one.
	sync.mutex_lock(&db.mu)
	defer sync.mutex_unlock(&db.mu)

	old_ids := make(map[u64]struct {}, context.temp_allocator)
	for r in old_runs {
		old_ids[r.run_id] = {}
	}

	if staged {
		new_run, oerr := run_make_lazy(path, run_id, res.file_size, &db.cache, db.allocator)
		if oerr != nil {
			delete(min_key, db.allocator)
			delete(max_key, db.allocator)
			return oerr
		}
		append(
			&db.staged_new,
			Manifest_Run {
				run_id      = run_id,
				bucket      = bucket,
				level       = 1,
				entry_count = res.entry_count,
				file_size   = res.file_size,
				min_key     = min_key,
				max_key     = max_key,
			},
		)
		db_swap_bucket_runs(db, bucket, old_ids, new_run)
		unpin = false
		for r in old_runs {
			db.staged_dropped[r.run_id] = {}
			delete_key(&db.runs, r.run_id)
			r.refs -= 1
			append(&db.staged_old, r)
		}
		return nil
	}

	// The dropped records' keys are freed only once the new manifest is
	// durable. Freeing them here, before the write, left the rollback
	// below restoring records with dangling keys: the next manifest
	// encode serialised freed memory under a valid CRC, and the next
	// compaction or close freed it a second time.
	kept := make([dynamic]Manifest_Run, db.allocator)
	dropped := make([dynamic]Manifest_Run, context.temp_allocator)
	for &mr in db.manifest.runs {
		if mr.run_id in old_ids {
			append(&dropped, mr)
			continue
		}
		append(&kept, mr)
	}
	append(
		&kept,
		Manifest_Run {
			run_id      = run_id,
			bucket      = bucket,
			level       = 1,
			entry_count = res.entry_count,
			file_size   = res.file_size,
			min_key     = min_key,
			max_key     = max_key,
		},
	)
	old_manifest_runs := db.manifest.runs
	db.manifest.runs = kept

	published, werr := manifest_write(db.dir, &db.manifest, db.debug_fail_dir_sync)
	if werr != nil && !published {
		// Restore the previous manifest state; the new file becomes an
		// orphan for the next open to clean up.
		for &mr in db.manifest.runs {
			if mr.run_id == run_id {
				delete(mr.min_key, db.allocator)
				delete(mr.max_key, db.allocator)
			}
		}
		delete(db.manifest.runs)
		db.manifest.runs = old_manifest_runs
		return werr
	}
	delete(old_manifest_runs)
	if werr != nil {
		// Published, durability unknown. If the rename is lost in a crash
		// the OLD manifest comes back, and it names the runs about to be
		// retired: their files must outlive this handle. Left in place
		// they are orphans to whichever manifest survives, and the next
		// owner's open removes them.
		db.keep_retired_files = true
	}
	for &mr in dropped {
		delete(mr.min_key, db.allocator)
		delete(mr.max_key, db.allocator)
	}

	// Register the new run (lazily opened) and swap the in-memory maps.
	new_run, oerr := run_make_lazy(path, run_id, res.file_size, &db.cache, db.allocator)
	if oerr != nil {
		// The manifest is already durable with the new run; failing to
		// open it now is a hard fault.
		return oerr
	}

	db_swap_bucket_runs(db, bucket, old_ids, new_run)

	// Unpin and retire the old runs.
	unpin = false
	for r in old_runs {
		delete_key(&db.runs, r.run_id)
		r.refs -= 1
	}
	db_retire_runs(db, old_runs[:])
	log.debugf(
		"munin: compacted bucket %04x: %d runs -> run %08x (%d entries)",
		bucket,
		len(old_runs),
		run_id,
		res.entry_count,
	)
	// Non-nil: the merge is published but not known to be durable.
	return werr
}

// db_retire_run removes a run that is no longer in the manifest. Deletion
// happens now if unpinned, or when the last iterator releases it.
// Caller holds db.mu.
db_retire_run :: proc(db: ^Db, r: ^Run, cache_dropped := false) {
	if r.refs > 0 {
		append(&db.obsolete, r)
		return
	}
	db_delete_run_now(db, r, cache_dropped)
}

// db_retire_runs retires a set of runs with one pass over the block cache.
// Caller holds db.mu.
@(private = "file")
db_retire_runs :: proc(db: ^Db, runs: []^Run) {
	ids := make(map[u64]struct {}, context.temp_allocator)
	for r in runs {
		if r.refs == 0 {
			ids[r.run_id] = {}
		}
	}
	cache_drop_runs(&db.cache, &ids)
	for r in runs {
		db_retire_run(db, r, true)
	}
}

// cache_dropped: the caller has already cleared this run's blocks from the
// cache. Caller holds db.mu.
db_delete_run_now :: proc(db: ^Db, r: ^Run, cache_dropped := false) {
	if !cache_dropped {
		cache_drop_run(&db.cache, r.run_id)
	}
	path := r.path
	if db.keep_retired_files {
		log.debugf("munin: retired run %08x (file left for the next open to remove)", r.run_id)
	} else {
		log.debugf("munin: deleting obsolete run %08x", r.run_id)
		os_remove_best_effort(path)
	}
	run_close(r)
}

// db_swap_bucket_runs replaces exactly the runs that were merged. The lock
// was released for the merge, and a db_commit in that window may have added
// a run to this bucket; clearing the whole list dropped it from every read
// path (while it stayed in the manifest) until the next open.
// Caller holds db.mu.
@(private = "file")
db_swap_bucket_runs :: proc(db: ^Db, bucket: u32, old_ids: map[u64]struct {}, new_run: ^Run) {
	blist := &db.bucket_runs[bucket]
	survivors := 0
	for r in blist^ {
		if r.run_id in old_ids {
			continue
		}
		blist[survivors] = r
		survivors += 1
	}
	resize(blist, survivors)
	append(blist, new_run)
	db.runs[new_run.run_id] = new_run
}

// db_compact_staged reports how many merges are waiting for
// db_compact_commit.
db_compact_staged :: proc(db: ^Db) -> int {
	sync.mutex_lock(&db.mu)
	defer sync.mutex_unlock(&db.mu)
	return len(db.staged_new)
}

// db_compact_commit publishes every staged merge with one manifest
// rewrite, then retires the runs they replaced. On failure nothing is
// published and the staged state is kept: the caller may retry, or close —
// the manifest on disk still describes files that are all present.
db_compact_commit :: proc(db: ^Db) -> (err: Error) {
	sync.mutex_lock(&db.mu)
	defer sync.mutex_unlock(&db.mu)
	if len(db.staged_new) == 0 {
		return nil
	}

	kept := make([dynamic]Manifest_Run, 0, len(db.manifest.runs) + len(db.staged_new), db.allocator)
	dropped := make([dynamic]Manifest_Run, context.temp_allocator)
	for &mr in db.manifest.runs {
		if mr.run_id in db.staged_dropped {
			append(&dropped, mr)
		} else {
			append(&kept, mr)
		}
	}
	// A staged run can itself have been merged again before any commit;
	// it then appears in both lists and must never reach the manifest.
	for &mr in db.staged_new {
		if mr.run_id not_in db.staged_dropped {
			append(&kept, mr)
		}
	}
	old_manifest_runs := db.manifest.runs
	db.manifest.runs = kept

	published, werr := manifest_write(db.dir, &db.manifest, db.debug_fail_dir_sync)
	if werr != nil && !published {
		delete(kept)
		db.manifest.runs = old_manifest_runs
		return werr
	}
	delete(old_manifest_runs)
	if werr != nil {
		// Published, durability unknown. If the rename is lost in a crash
		// the OLD manifest comes back, and it names the runs about to be
		// retired: their files must outlive this handle. Left in place
		// they are orphans to whichever manifest survives, and the next
		// owner's open removes them.
		db.keep_retired_files = true
	}
	for &mr in dropped {
		delete(mr.min_key, db.allocator)
		delete(mr.max_key, db.allocator)
	}
	for &mr in db.staged_new {
		if mr.run_id in db.staged_dropped {
			delete(mr.min_key, db.allocator)
			delete(mr.max_key, db.allocator)
		}
	}
	log.debugf("munin: published %d staged merges, retiring %d runs", len(db.staged_new), len(db.staged_old))
	clear(&db.staged_new)
	clear(&db.staged_dropped)
	db_retire_runs(db, db.staged_old[:])
	clear(&db.staged_old)
	// Non-nil: the merges are published but not known to be durable.
	return werr
}
