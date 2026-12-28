package hugin_tests

// End-to-end Electrum socket test: real daemon thread, real TCP client.

import "core:fmt"
import "core:log"
import "core:net"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

import hugin "../../hugin"

Daemon_Box :: struct {
	cfg:  hugin.Config,
	err:  hugin.Error,
	done: bool,
	// Per-instance shutdown. Tests must NOT use the process-global stop
	// flag: it is shared, so stopping one test's daemon cancelled catch-up
	// in whatever other test happened to be running at the time.
	stop: bool,
}

daemon_thread :: proc(t: ^thread.Thread) {
	box := (^Daemon_Box)(t.data)
	// Deliberately temp-allocated: the daemon must copy it, because its
	// serve loop resets the temp allocator every cycle (regression: the
	// version string turned to garbage on the wire).
	version := fmt.tprintf("hrafnar %s", "sockettest")
	box.err = hugin.daemon_run(box.cfg, 1, version, &box.stop)
	sync.atomic_store(&box.done, true)
}

@(test)
test_electrum_socket :: proc(t: ^testing.T) {
	w: Catchup_World
	world_init(t, &w, 2)
	defer world_destroy(&w)

	sbufA: [22]byte
	script_a := bb_script(0x8A, sbufA[:])

	h0, _ := world_coinbase(t, &w, {}, script_a, 1)
	_, _ = world_coinbase(t, &w, h0, script_a, 2)
	world_flush(t, &w)
	testing.expect_value(t, hugin.build_index(w.cfg), nil)
	testing.expect_value(t, hugin.catchup_run(w.cfg), nil)

	box := Daemon_Box {
		cfg = w.cfg,
	}
	box.cfg.electrum = true
	box.cfg.electrum_bind = "127.0.0.1:43117"
	box.cfg.mempool_off = true

	th := thread.create(daemon_thread)
	th.data = &box
	th.init_context = context
	thread.start(th)
	defer {
		sync.atomic_store(&box.stop, true)
		thread.join(th)
		thread.destroy(th)
	}

	// Connect, retrying while the daemon starts up.
	sock: net.TCP_Socket
	connected := false
	for _ in 0 ..< 100 {
		s, derr := net.dial_tcp("127.0.0.1:43117")
		if derr == nil {
			sock = s
			connected = true
			break
		}
		time.sleep(50 * time.Millisecond)
	}
	testing.expect(t, connected, "could not connect to electrum port")
	if !connected {return}

	req := "{\"id\":1,\"method\":\"server.version\",\"params\":[\"t\",\"1.4\"]}\n"
	sent, serr := net.send_tcp(sock, transmute([]byte)req)
	testing.expect_value(t, serr, nil)
	testing.expect_value(t, sent, len(req))

	buf: [4096]byte
	total := 0
	deadline := time.now()
	for total == 0 || buf[total - 1] != '\n' {
		if time.duration_seconds(time.since(deadline)) > 5 {
			break
		}
		n, rerr := net.recv_tcp(sock, buf[total:])
		if rerr != nil || n == 0 {
			break
		}
		total += n
	}
	resp := string(buf[:total])
	testing.expectf(
		t,
		strings.contains(resp, "hrafnar sockettest") && strings.contains(resp, `"id":1`),
		"unexpected response: %q",
		resp,
	)

	// A second request on the SAME connection: persistence.
	req2 := "{\"id\":2,\"method\":\"blockchain.headers.subscribe\"}\n"
	_, serr2 := net.send_tcp(sock, transmute([]byte)req2)
	testing.expect_value(t, serr2, nil)
	total = 0
	deadline = time.now()
	for total == 0 || buf[total - 1] != '\n' {
		if time.duration_seconds(time.since(deadline)) > 5 {
			break
		}
		n, rerr := net.recv_tcp(sock, buf[total:])
		if rerr != nil || n == 0 {
			break
		}
		total += n
	}
	resp2 := string(buf[:total])
	testing.expectf(
		t,
		strings.contains(resp2, `"height":1`),
		"unexpected headers.subscribe response: %q",
		resp2,
	)

	net.close(sock)
	// Let the daemon notice the disconnect and free the connection before
	// shutdown, so the tracking allocator sees no leaks.
	time.sleep(500 * time.Millisecond)
}

// Concurrency: several clients hammer the daemon at once; every request
// gets its own well-formed response with its own id.
@(private = "file")
Hammer_Box :: struct {
	port:    int,
	base_id: int,
	n:       int,
	got:     int,
	fail:    bool,
}

@(private = "file")
hammer_thread :: proc(t: ^thread.Thread) {
	box := (^Hammer_Box)(t.data)
	sock, derr := net.dial_tcp(fmt.tprintf("127.0.0.1:%d", box.port))
	if derr != nil {
		box.fail = true
		return
	}
	defer net.close(sock)
	buf: [8192]byte
	for i in 0 ..< box.n {
		id := box.base_id + i
		req := fmt.tprintf(`{{"id":%d,"method":"blockchain.headers.subscribe"}}` + "\n", id)
		if _, serr := net.send_tcp(sock, transmute([]byte)req); serr != nil {
			box.fail = true
			return
		}
		total := 0
		for total == 0 || buf[total - 1] != '\n' {
			n, rerr := net.recv_tcp(sock, buf[total:])
			if rerr != nil || n == 0 {
				box.fail = true
				return
			}
			total += n
		}
		want := fmt.tprintf(`"id":%d`, id)
		if !strings.contains(string(buf[:total]), want) {
			box.fail = true
			return
		}
		box.got += 1
	}
}

@(test)
test_electrum_concurrent_clients :: proc(t: ^testing.T) {
	w: Catchup_World
	world_init(t, &w, 2)
	defer world_destroy(&w)

	sbufA: [22]byte
	script_a := bb_script(0x8B, sbufA[:])
	h0, _ := world_coinbase(t, &w, {}, script_a, 1)
	_, _ = world_coinbase(t, &w, h0, script_a, 2)
	world_flush(t, &w)
	testing.expect_value(t, hugin.build_index(w.cfg), nil)
	testing.expect_value(t, hugin.catchup_run(w.cfg), nil)

	box := Daemon_Box {
		cfg = w.cfg,
	}
	box.cfg.electrum = true
	box.cfg.electrum_bind = "127.0.0.1:43119"
	box.cfg.mempool_off = true

	th := thread.create(daemon_thread)
	th.data = &box
	th.init_context = context
	thread.start(th)
	defer {
		sync.atomic_store(&box.stop, true)
		thread.join(th)
		thread.destroy(th)
	}

	// Wait for the listener.
	ready := false
	for _ in 0 ..< 100 {
		s, derr := net.dial_tcp("127.0.0.1:43119")
		if derr == nil {
			net.close(s)
			ready = true
			break
		}
		time.sleep(50 * time.Millisecond)
	}
	testing.expect(t, ready, "electrum port never opened")
	if !ready {return}

	N_CLIENTS :: 4
	N_REQS :: 25
	boxes: [N_CLIENTS]Hammer_Box
	clients: [N_CLIENTS]^thread.Thread
	for i in 0 ..< N_CLIENTS {
		boxes[i] = Hammer_Box {
			port    = 43119,
			base_id = 1000 * (i + 1),
			n       = N_REQS,
		}
		clients[i] = thread.create(hammer_thread)
		clients[i].data = &boxes[i]
		clients[i].init_context = context
		thread.start(clients[i])
	}
	for i in 0 ..< N_CLIENTS {
		thread.join(clients[i])
		thread.destroy(clients[i])
	}
	for i in 0 ..< N_CLIENTS {
		testing.expectf(t, !boxes[i].fail, "client %d failed", i)
		testing.expect_value(t, boxes[i].got, N_REQS)
	}
	time.sleep(300 * time.Millisecond) // let disconnects settle before shutdown
}

// Fault containment: a request that PANICS inside a worker must yield an
// internal-error response — and the daemon must keep serving afterwards.
@(test)
test_worker_fault_containment :: proc(t: ^testing.T) {
	w: Catchup_World
	world_init(t, &w, 2)
	defer world_destroy(&w)

	sbufA: [22]byte
	script_a := bb_script(0x8C, sbufA[:])
	h0, _ := world_coinbase(t, &w, {}, script_a, 1)
	_, _ = world_coinbase(t, &w, h0, script_a, 2)
	world_flush(t, &w)
	testing.expect_value(t, hugin.build_index(w.cfg), nil)
	testing.expect_value(t, hugin.catchup_run(w.cfg), nil)

	box := Daemon_Box {
		cfg = w.cfg,
	}
	box.cfg.electrum = true
	box.cfg.electrum_bind = "127.0.0.1:43125"
	box.cfg.mempool_off = true
	box.cfg.debug_fault_injection = true

	th := thread.create(daemon_thread)
	th.data = &box
	// The fault handler rightly logs errors; the test runner would count
	// them as failures, so this daemon runs mute.
	quiet := context
	quiet.logger = log.nil_logger()
	th.init_context = quiet
	thread.start(th)
	defer {
		sync.atomic_store(&box.stop, true)
		thread.join(th)
		thread.destroy(th)
	}

	sock: net.TCP_Socket
	connected := false
	for _ in 0 ..< 100 {
		s, derr := net.dial_tcp("127.0.0.1:43125")
		if derr == nil {
			sock = s
			connected = true
			break
		}
		time.sleep(50 * time.Millisecond)
	}
	testing.expect(t, connected, "could not connect")
	if !connected {return}

	read_line :: proc(sock: net.TCP_Socket, buf: []byte) -> string {
		total := 0
		deadline := time.now()
		for total == 0 || buf[total - 1] != '\n' {
			if time.duration_seconds(time.since(deadline)) > 5 {break}
			n, rerr := net.recv_tcp(sock, buf[total:])
			if rerr != nil || n == 0 {break}
			total += n
		}
		return string(buf[:total])
	}

	// The magic line trips a deliberate panic inside the worker.
	req := "__hrafnar_fault_injection__\n"
	_, serr := net.send_tcp(sock, transmute([]byte)req)
	testing.expect_value(t, serr, nil)
	buf: [4096]byte
	resp := read_line(sock, buf[:])
	testing.expectf(t, strings.contains(resp, "internal server error"), "fault response wrong: %q", resp)

	// Same connection must still work...
	req2 := "{\"id\":7,\"method\":\"server.ping\"}\n"
	_, serr2 := net.send_tcp(sock, transmute([]byte)req2)
	testing.expect_value(t, serr2, nil)
	resp2 := read_line(sock, buf[:])
	testing.expectf(t, strings.contains(resp2, `"id":7`), "post-fault request failed: %q", resp2)

	// ...and repeated faults must not exhaust the worker pool.
	for _ in 0 ..< 8 {
		_, _ = net.send_tcp(sock, transmute([]byte)string("__hrafnar_fault_injection__\n"))
		_ = read_line(sock, buf[:])
	}
	req3 := "{\"id\":8,\"method\":\"server.ping\"}\n"
	_, serr3 := net.send_tcp(sock, transmute([]byte)req3)
	testing.expect_value(t, serr3, nil)
	resp3 := read_line(sock, buf[:])
	testing.expectf(t, strings.contains(resp3, `"id":8`), "daemon unhealthy after repeated faults: %q", resp3)

	net.close(sock)
	time.sleep(300 * time.Millisecond)
}

// A malformed HTTP request closes the connection — and used to free it and
// then arm a receive on the freed struct, a use-after-free any client could
// trigger with three bytes. The daemon must stay healthy afterwards and
// shut down without touching freed connections (the tracking allocator
// reports the double free that the stale callback performed).
@(test)
test_esplora_malformed_request_closes_cleanly :: proc(t: ^testing.T) {
	w: Catchup_World
	world_init(t, &w, 2)
	defer world_destroy(&w)

	sbufA: [22]byte
	script_a := bb_script(0x8D, sbufA[:])
	h0, _ := world_coinbase(t, &w, {}, script_a, 1)
	_, _ = world_coinbase(t, &w, h0, script_a, 2)
	world_flush(t, &w)
	testing.expect_value(t, hugin.build_index(w.cfg), nil)
	testing.expect_value(t, hugin.catchup_run(w.cfg), nil)

	box := Daemon_Box {
		cfg = w.cfg,
	}
	box.cfg.esplora = true
	box.cfg.esplora_bind = "127.0.0.1:43131"
	box.cfg.mempool_off = true

	th := thread.create(daemon_thread)
	th.data = &box
	th.init_context = context
	thread.start(th)
	defer {
		sync.atomic_store(&box.stop, true)
		thread.join(th)
		thread.destroy(th)
	}

	dial :: proc() -> (sock: net.TCP_Socket, ok: bool) {
		for _ in 0 ..< 100 {
			s, derr := net.dial_tcp("127.0.0.1:43131")
			if derr == nil {
				return s, true
			}
			time.sleep(50 * time.Millisecond)
		}
		return {}, false
	}

	bad := []string {
		"X\r\n\r\n",
		"POST /tx HTTP/1.1\r\nContent-Length: 99999999\r\n\r\n",
		"POST /tx HTTP/1.1\r\nContent-Length: -5\r\n\r\n",
	}
	buf: [4096]byte
	for req in bad {
		sock, ok := dial()
		testing.expect(t, ok, "could not connect to esplora port")
		if !ok {return}
		_, _ = net.send_tcp(sock, transmute([]byte)req)
		// The server closes without a response: read to EOF.
		n, _ := net.recv_tcp(sock, buf[:])
		testing.expect_value(t, n, 0)
		net.close(sock)
	}

	// Still serving.
	sock, ok := dial()
	testing.expect(t, ok, "could not reconnect")
	if !ok {return}
	defer net.close(sock)
	get := "GET /blocks/tip/height HTTP/1.1\r\nHost: x\r\n\r\n"
	_, serr := net.send_tcp(sock, transmute([]byte)get)
	testing.expect_value(t, serr, nil)
	net.set_option(sock, .Receive_Timeout, 5 * time.Second)
	n, _ := net.recv_tcp(sock, buf[:])
	testing.expectf(t, strings.contains(string(buf[:n]), "200 OK"), "daemon unhealthy after malformed requests: %q", string(buf[:n]))
}

// What one client may ask of the daemon is bounded, and the bounds do not
// break well-behaved clients:
//  - the deliberate worker-fault line is not honoured unless a test turns
//    it on (it used to be live on every public port);
//  - a height that does not fit a u32 is an error, not a wrapped lookup
//    that answers with some other block;
//  - a batch over the limit is refused whole;
//  - far more pipelined requests than the pending queue holds are all
//    answered, in order (reading pauses and resumes rather than queueing
//    without limit).
@(test)
test_electrum_connection_limits :: proc(t: ^testing.T) {
	w: Catchup_World
	world_init(t, &w, 2)
	defer world_destroy(&w)

	sbufA: [22]byte
	script_a := bb_script(0x8D, sbufA[:])
	h0, _ := world_coinbase(t, &w, {}, script_a, 1)
	_, _ = world_coinbase(t, &w, h0, script_a, 2)
	world_flush(t, &w)
	testing.expect_value(t, hugin.build_index(w.cfg), nil)
	testing.expect_value(t, hugin.catchup_run(w.cfg), nil)

	box := Daemon_Box {
		cfg = w.cfg,
	}
	box.cfg.electrum = true
	box.cfg.electrum_bind = "127.0.0.1:43133"
	box.cfg.mempool_off = true

	th := thread.create(daemon_thread)
	th.data = &box
	th.init_context = context
	thread.start(th)
	defer {
		sync.atomic_store(&box.stop, true)
		thread.join(th)
		thread.destroy(th)
	}

	sock: net.TCP_Socket
	connected := false
	for _ in 0 ..< 100 {
		s, derr := net.dial_tcp("127.0.0.1:43133")
		if derr == nil {
			sock = s
			connected = true
			break
		}
		time.sleep(50 * time.Millisecond)
	}
	testing.expect(t, connected, "could not connect")
	if !connected {return}
	defer net.close(sock)
	_ = net.set_option(sock, .Receive_Timeout, 5 * time.Second)

	// read_lines reads until `want` newline-terminated lines have arrived.
	read_lines :: proc(sock: net.TCP_Socket, out: ^[dynamic]byte, want: int) -> int {
		clear(out)
		chunk: [16384]byte
		lines := 0
		for lines < want {
			n, rerr := net.recv_tcp(sock, chunk[:])
			if rerr != nil || n == 0 {break}
			for c in chunk[:n] {
				if c == '\n' {lines += 1}
			}
			append(out, ..chunk[:n])
		}
		return lines
	}
	got := make([dynamic]byte)
	defer delete(got)

	// 1. The fault hook is off: the line is just bad JSON.
	_, _ = net.send_tcp(sock, transmute([]byte)string("__hrafnar_fault_injection__\n"))
	testing.expect_value(t, read_lines(sock, &got, 1), 1)
	testing.expectf(t, strings.contains(string(got[:]), "-32700"), "fault hook must be inert by default, got %q", string(got[:]))

	// 2. 2^32 is not height 0.
	_, _ = net.send_tcp(sock, transmute([]byte)string(`{"id":1,"method":"blockchain.block.header","params":[4294967296]}` + "\n"))
	testing.expect_value(t, read_lines(sock, &got, 1), 1)
	testing.expectf(t, strings.contains(string(got[:]), `"error"`), "an out-of-range height must be refused, got %q", string(got[:]))
	_, _ = net.send_tcp(sock, transmute([]byte)string(`{"id":2,"method":"blockchain.block.header","params":[1.5]}` + "\n"))
	testing.expect_value(t, read_lines(sock, &got, 1), 1)
	testing.expectf(t, strings.contains(string(got[:]), `"error"`), "a fractional height must be refused, got %q", string(got[:]))

	// 3. An oversized batch is refused; one at the limit is served.
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	make_batch :: proc(b: ^strings.Builder, n: int) {
		strings.builder_reset(b)
		strings.write_byte(b, '[')
		for i in 0 ..< n {
			if i > 0 {strings.write_byte(b, ',')}
			fmt.sbprintf(b, `{{"id":%d,"method":"server.ping"}}`, i)
		}
		strings.write_string(b, "]\n")
	}
	make_batch(&b, hugin.ELECTRUM_MAX_BATCH + 1)
	_, _ = net.send_tcp(sock, b.buf[:])
	testing.expect_value(t, read_lines(sock, &got, 1), 1)
	testing.expectf(t, strings.contains(string(got[:]), "batch too large"), "oversized batch must be refused, got %.120q", string(got[:]))
	make_batch(&b, hugin.ELECTRUM_MAX_BATCH)
	_, _ = net.send_tcp(sock, b.buf[:])
	testing.expect_value(t, read_lines(sock, &got, 1), 1)
	testing.expect(t, strings.contains(string(got[:]), fmt.tprintf(`"id":%d`, hugin.ELECTRUM_MAX_BATCH - 1)), "a batch at the limit must be served")

	// 4. Pipelining well past the pending limit: every request answered,
	// in order.
	N :: hugin.ELECTRUM_MAX_PENDING * 20
	strings.builder_reset(&b)
	for i in 0 ..< N {
		fmt.sbprintf(&b, `{{"id":%d,"method":"server.ping"}}` + "\n", i)
	}
	_, serr := net.send_tcp(sock, b.buf[:])
	testing.expect_value(t, serr, nil)
	testing.expect_value(t, read_lines(sock, &got, N), N)
	in_order := true
	i := 0
	rest := string(got[:])
	for line in strings.split_lines_iterator(&rest) {
		if !strings.contains(line, fmt.tprintf(`"id":%d}`, i)) && !strings.contains(line, fmt.tprintf(`"id":%d,`, i)) {
			in_order = false
			break
		}
		i += 1
	}
	testing.expectf(t, in_order && i == N, "pipelined responses out of order or missing at %d of %d", i, N)
}

// Clients that connect to the query socket and then say nothing must not
// hold the query workers. With as many silent connections as there are
// workers, a real request used to wait forever; now the silent ones time
// out and it is answered.
@(test)
test_unix_socket_silent_clients_do_not_starve_workers :: proc(t: ^testing.T) {
	w: Catchup_World
	world_init(t, &w, 2)
	defer world_destroy(&w)

	sbufA: [22]byte
	script_a := bb_script(0x8E, sbufA[:])
	h0, _ := world_coinbase(t, &w, {}, script_a, 1)
	_, _ = world_coinbase(t, &w, h0, script_a, 2)
	world_flush(t, &w)
	testing.expect_value(t, hugin.build_index(w.cfg), nil)
	testing.expect_value(t, hugin.catchup_run(w.cfg), nil)

	WORKERS :: 2
	box := Daemon_Box {
		cfg = w.cfg,
	}
	box.cfg.electrum = true // the worker pool only exists with a network listener
	box.cfg.electrum_bind = "127.0.0.1:43134"
	box.cfg.mempool_off = true
	box.cfg.query_workers = WORKERS

	th := thread.create(daemon_thread)
	th.data = &box
	th.init_context = context
	thread.start(th)
	defer {
		sync.atomic_store(&box.stop, true)
		thread.join(th)
		thread.destroy(th)
	}

	// Wait for the daemon to answer at all.
	up := false
	for _ in 0 ..< 100 {
		if resp, ok := hugin.daemon_query(w.cfg.index_dir, "tip\n", context.temp_allocator); ok && len(resp) > 0 {
			up = true
			break
		}
		time.sleep(50 * time.Millisecond)
	}
	testing.expect(t, up, "daemon did not come up on its query socket")
	if !up {return}

	// One silent connection per worker.
	spath := fmt.tprintf("%s/hrafnar.sock", w.cfg.index_dir)
	silent: [WORKERS]posix.FD
	for &fd in silent {
		fd = posix.socket(.UNIX, .STREAM)
		addr: posix.sockaddr_un
		addr.sun_family = .UNIX
		copy(addr.sun_path[:], spath)
		cres := posix.connect(fd, cast(^posix.sockaddr)&addr, posix.socklen_t(size_of(addr)))
		testing.expect(t, cres == .OK, "could not open a silent connection")
	}
	defer for fd in silent {posix.close(fd)}
	time.sleep(300 * time.Millisecond) // let the workers pick them up

	start := time.now()
	resp, ok := hugin.daemon_query(w.cfg.index_dir, "tip\n", context.temp_allocator)
	waited := time.duration_seconds(time.since(start))
	testing.expectf(t, ok && len(resp) > 0, "request behind silent clients got no answer after %.1fs", waited)
	testing.expectf(
		t,
		waited < f64(hugin.UNIX_REQUEST_TIMEOUT_SECONDS) + 3,
		"request waited %.1fs behind silent clients",
		waited,
	)
}

// End to end through the worker pool: a subscribed client must be pushed
// the new status (and the new tip) when a block touching its address
// arrives. Statuses are computed on workers and applied on the I/O thread.
@(test)
test_electrum_socket_pushes_status_on_new_block :: proc(t: ^testing.T) {
	w: Catchup_World
	world_init(t, &w, 2)
	defer world_destroy(&w)

	sbufA: [22]byte
	script_a := bb_script(0x8F, sbufA[:])
	sh_a := hugin.scripthash(script_a)

	h0, _ := world_coinbase(t, &w, {}, script_a, 1)
	h1, _ := world_coinbase(t, &w, h0, script_a, 2)
	world_flush(t, &w)
	testing.expect_value(t, hugin.build_index(w.cfg), nil)
	testing.expect_value(t, hugin.catchup_run(w.cfg), nil)

	box := Daemon_Box {
		cfg = w.cfg,
	}
	box.cfg.electrum = true
	box.cfg.electrum_bind = "127.0.0.1:43135"
	box.cfg.mempool_off = true

	th := thread.create(daemon_thread)
	th.data = &box
	th.init_context = context
	thread.start(th)
	defer {
		sync.atomic_store(&box.stop, true)
		thread.join(th)
		thread.destroy(th)
	}

	sock: net.TCP_Socket
	connected := false
	for _ in 0 ..< 100 {
		s, derr := net.dial_tcp("127.0.0.1:43135")
		if derr == nil {
			sock = s
			connected = true
			break
		}
		time.sleep(50 * time.Millisecond)
	}
	testing.expect(t, connected, "could not connect to electrum port")
	if !connected {return}
	defer net.close(sock)
	net.set_option(sock, .Receive_Timeout, 500 * time.Millisecond)

	// Reads until `want` shows up in what has been received, or the time
	// runs out; returns everything received so far.
	inbox := make([dynamic]byte)
	defer delete(inbox)
	wait_for :: proc(sock: net.TCP_Socket, inbox: ^[dynamic]byte, want: string, seconds: f64) -> bool {
		start := time.now()
		buf: [4096]byte
		for {
			if strings.contains(string(inbox[:]), want) {
				return true
			}
			if time.duration_seconds(time.since(start)) > seconds {
				return false
			}
			n, _ := net.recv_tcp(sock, buf[:])
			if n > 0 {
				append(inbox, ..buf[:n])
			}
		}
	}

	hexbuf: [64]byte
	sh_hex := strings.clone(hugin.txid_to_hex(sh_a, hexbuf[:]))
	defer delete(sh_hex)

	req := fmt.tprintf(
		`{{"id":1,"method":"blockchain.scripthash.subscribe","params":["%s"]}}` + "\n" +
		`{{"id":2,"method":"blockchain.headers.subscribe"}}` + "\n",
		sh_hex,
	)
	_, serr := net.send_tcp(sock, transmute([]byte)req)
	testing.expect_value(t, serr, nil)
	testing.expect(t, wait_for(sock, &inbox, `"id":2`, 10), "no answer to the subscriptions")
	first := strings.clone(string(inbox[:]))
	defer delete(first)
	testing.expectf(t, strings.contains(first, `"id":1`) && strings.contains(first, `"height":1`), "unexpected subscribe answers: %q", first)
	clear(&inbox)

	// A new block paying the subscribed script.
	_, _ = world_coinbase(t, &w, h1, script_a, 3)
	world_flush(t, &w)

	status_push := fmt.tprintf(`"method":"blockchain.scripthash.subscribe","params":["%s","`, sh_hex)
	got_status := wait_for(sock, &inbox, status_push, 30)
	got_tip := wait_for(sock, &inbox, `"height":2`, 10)
	pushed := string(inbox[:])
	testing.expectf(t, got_status, "no status push for the subscribed address: %q", pushed)
	testing.expectf(t, got_tip, "no header push for the new tip: %q", pushed)
	// One push, not one per worker or per retry.
	testing.expect_value(t, strings.count(pushed, status_push), 1)
}
