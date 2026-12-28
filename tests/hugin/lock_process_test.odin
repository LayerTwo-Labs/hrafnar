package hugin_tests

// The writer lock between two real processes. The in-process test proves
// two handles exclude each other; this one proves what the lock is for —
// a second PROCESS is refused, and the kernel frees the lock when the
// holder dies without releasing it.

import "core:c"
import "core:fmt"
import "core:log"
import "core:os"
import "core:sys/posix"
import "core:testing"

import hugin "../../hugin"

foreign import libc_lock "system:c"

@(private = "file")
foreign libc_lock {
	flock :: proc(fd: c.int, operation: c.int) -> c.int ---
}

// The child of a fork in a threaded process may only make async-signal-
// safe calls: raw open/flock/read/write/_exit, nothing that allocates or
// logs. It answers through its exit status.
//
// A forked child also holds a copy of every descriptor open in the test
// process at that instant, other tests' index locks included. That is
// harmless only because index_lock_release unlocks explicitly rather than
// relying on close — which is the reason it does.
@(private = "file")
child_try_lock_and_exit :: proc "contextless" (path: cstring) -> ! {
	fd := posix.open(path, {.RDWR})
	if fd < 0 {
		posix._exit(3)
	}
	// LOCK_EX | LOCK_NB
	if flock(c.int(fd), 2 | 4) == 0 {
		posix._exit(1) // got the lock: exclusion failed
	}
	posix._exit(0) // refused, as it must be
}

@(private = "file")
child_hold_lock_until_told :: proc "contextless" (path: cstring, ready_w, wait_r: posix.FD) -> ! {
	fd := posix.open(path, {.RDWR, .CREAT}, {.IRUSR, .IWUSR})
	if fd < 0 || flock(c.int(fd), 2 | 4) != 0 {
		posix._exit(3)
	}
	one := [1]u8{1}
	posix.write(ready_w, &one[0], 1)
	// Blocks until the parent closes its end; then die WITHOUT unlocking.
	posix.read(wait_r, &one[0], 1)
	posix._exit(0)
}

@(private = "file")
wait_exit_code :: proc(pid: posix.pid_t) -> int {
	status: c.int
	for {
		r := posix.waitpid(pid, &status, {})
		if r == pid {break}
		if r < 0 && posix.errno() != .EINTR {return -1}
	}
	if !posix.WIFEXITED(status) {return -2}
	return int(posix.WEXITSTATUS(status))
}

@(test)
test_index_writer_lock_across_processes :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "hugin_lockp_*", context.allocator)
	testing.expect_value(t, derr, nil)
	defer {os.remove_all(dir); delete(dir)}
	path := fmt.caprintf("%s/%s", dir, hugin.LOCK_FILE_NAME)
	defer delete(path)

	// --- this process holds it; another process is refused --------------
	mine, merr := hugin.index_lock_acquire(dir)
	testing.expect_value(t, merr, nil)
	if merr != nil {return}
	pid := posix.fork()
	if pid == 0 {
		child_try_lock_and_exit(path)
	}
	testing.expect(t, pid > 0, "fork failed")
	if pid > 0 {
		testing.expect_value(t, wait_exit_code(pid), 0)
	}
	hugin.index_lock_release(&mine)

	// --- another process holds it; this one is refused -------------------
	ready, wait: [2]posix.FD
	testing.expect(t, posix.pipe(&ready) == .OK && posix.pipe(&wait) == .OK, "pipe failed")
	pid = posix.fork()
	if pid == 0 {
		posix.close(ready[0])
		posix.close(wait[1])
		child_hold_lock_until_told(path, ready[1], wait[0])
	}
	testing.expect(t, pid > 0, "fork failed")
	if pid <= 0 {return}
	posix.close(ready[1])
	posix.close(wait[0])
	one: [1]u8
	got := posix.read(ready[0], &one[0], 1) // the child has the lock now
	posix.close(ready[0])
	testing.expect_value(t, got, 1)

	refused: hugin.Error
	{
		ctx := context
		ctx.logger = log.nil_logger() // the refusal logs at error level
		context = ctx
		second: hugin.Index_Lock
		second, refused = hugin.index_lock_acquire(dir)
		hugin.index_lock_release(&second)
	}
	testing.expect_value(t, refused, hugin.Error(hugin.Usage_Error.Index_Locked))

	// --- the holder dies without unlocking: the lock is free -------------
	posix.close(wait[1])
	testing.expect_value(t, wait_exit_code(pid), 0)
	after, aerr := hugin.index_lock_acquire(dir)
	testing.expect_value(t, aerr, nil)
	hugin.index_lock_release(&after)
}
