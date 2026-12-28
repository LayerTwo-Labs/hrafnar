#+build !darwin
package munin

import "core:os"

// file_sync_full makes everything written so far durable against power
// loss. Outside macOS, fsync already asks the device to flush.
file_sync_full :: proc(f: ^os.File) -> os.Error {
	return os.sync(f)
}
