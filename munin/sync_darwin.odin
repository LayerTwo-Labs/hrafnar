package munin

// On macOS fsync(2) only hands the data to the drive; it can sit in the
// drive's own cache and be lost on power failure. F_FULLFSYNC asks the
// drive to flush. It flushes the whole device, so one call at a commit
// point also covers files that were merely fsync'd before it — which is
// how it is used: at commit points only, never per data file.

import "core:c"
import "core:os"

foreign import libc "system:c"

@(private = "file")
foreign libc {
	fcntl :: proc(fd: c.int, cmd: c.int, #c_vararg args: ..any) -> c.int ---
}

@(private = "file")
F_FULLFSYNC :: 51

// file_sync_full makes everything written so far durable against power
// loss, as far as the platform allows.
file_sync_full :: proc(f: ^os.File) -> os.Error {
	if fcntl(c.int(os.fd(f)), F_FULLFSYNC, c.int(0)) == 0 {
		return nil
	}
	// Not every filesystem supports it (network mounts, some FUSE): fall
	// back to the ordinary guarantee rather than fail the commit.
	return os.sync(f)
}
