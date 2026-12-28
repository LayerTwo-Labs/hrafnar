package hugin

// The writer lock. Exactly one process may modify an index directory at a
// time: the daemon, or a one-shot `index` / `catchup`. Two writers — or a
// writer and anything that "cleans up" on open — delete each other's
// uncommitted run files, and the survivor then commits a manifest naming
// files that no longer exist.
//
// The lock is flock(2) on <index>/LOCK: advisory, held for the life of the
// descriptor, released by the kernel when the process dies however it dies,
// so there is no stale-lock case to clean up. Readers do not take it; they
// open read-only and never modify anything (see index_open).

import "core:c"
import "core:fmt"
import "core:log"
import "core:os"
import "core:sys/posix"

foreign import libc "system:c"

@(private = "file")
foreign libc {
	flock :: proc(fd: c.int, operation: c.int) -> c.int ---
}

@(private = "file")
LOCK_EX :: 2
@(private = "file")
LOCK_NB :: 4
@(private = "file")
LOCK_UN :: 8

LOCK_FILE_NAME :: "LOCK"

Index_Lock :: struct {
	fd: posix.FD,
}

// index_lock_acquire takes the exclusive writer lock, creating the index
// directory if needed. It never waits: a held lock is an operator error to
// report, not something to queue behind.
index_lock_acquire :: proc(index_dir: string) -> (lock: Index_Lock, err: Error) {
	lock.fd = -1
	ensure_dir(index_dir) or_return
	path := fmt.ctprintf("%s/%s", index_dir, LOCK_FILE_NAME)
	fd := posix.open(path, {.RDWR, .CREAT, .CLOEXEC}, {.IRUSR, .IWUSR, .IRGRP, .IROTH})
	if fd < 0 {
		log.errorf("hugin: cannot open %s: %v", path, posix.errno())
		return lock, os.Error(os.General_Error.Invalid_File)
	}
	if flock(c.int(fd), LOCK_EX | LOCK_NB) != 0 {
		posix.close(fd)
		log.errorf(
			"hugin: another hrafnar process is writing the index at %s (a running daemon, or an `index`/`catchup` in progress). Stop it first; two writers on one index destroy it.",
			index_dir,
		)
		return lock, Usage_Error.Index_Locked
	}
	lock.fd = fd
	return lock, nil
}

index_lock_release :: proc(lock: ^Index_Lock) {
	if lock.fd >= 0 {
		// Unlock explicitly, then close. Closing alone drops the lock only
		// once every copy of the descriptor is closed, and a copy can
		// outlive this one (a child forked while it was open): the index
		// would stay locked with no writer.
		flock(c.int(lock.fd), LOCK_UN)
		posix.close(lock.fd)
		lock.fd = -1
	}
}

// file_lock_exclusive takes flock(2) on an open file, waiting for it;
// file_unlock gives it back. The lock excludes other open file
// descriptions — other processes, or another open of the same file in
// this one — and not threads sharing this one, which need a mutex of
// their own.
file_lock_exclusive :: proc(f: ^os.File) -> (err: Error) {
	for {
		if flock(c.int(os.fd(f)), LOCK_EX) == 0 {
			return nil
		}
		if posix.errno() != .EINTR {
			return os.Error(os.General_Error.Invalid_File)
		}
	}
}

file_unlock :: proc(f: ^os.File) {
	flock(c.int(os.fd(f)), LOCK_UN)
}
