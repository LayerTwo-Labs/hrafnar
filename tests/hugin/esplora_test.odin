package hugin_tests

// Esplora handler tests: routes in, JSON-parsed responses out, against
// the same synthetic worlds as everything else.

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import hugin "../../hugin"

@(private = "file")
ea_get :: proc(t: ^testing.T, ctx: ^hugin.Electrum_Ctx, path: string, want_status: int, what: string) -> string {
	status, _, resp := hugin.esplora_handle(ctx, "GET", path, "", context.temp_allocator)
	testing.expectf(t, status == want_status, "%s: status %d, want %d (%q)", what, status, want_status, resp)
	return resp
}

@(test)
test_esplora_handler :: proc(t: ^testing.T) {
	w: Catchup_World
	world_init(t, &w, 2)
	defer world_destroy(&w)

	COIN :: u64(100_000_000)
	sbufA, sbufB: [22]byte
	script_a := bb_script(0xD1, sbufA[:])
	script_b := bb_script(0xD2, sbufB[:])

	h0, cb0_id := world_coinbase(t, &w, {}, script_a, 1)
	cb1, _ := bb_tx(nil, {{50 * COIN, script_a}}, 2)
	append(&w.tx_raws, cb1)
	spend, spend_id := bb_tx({{prev = {cb0_id, 0}}}, {{49 * COIN, script_b}})
	append(&w.tx_raws, spend)
	blk1, _ := bb_block(h0, {cb1, spend}, 2)
	append(&w.blocks, blk1)
	world_flush(t, &w)
	testing.expect_value(t, hugin.build_index(w.cfg), nil)
	testing.expect_value(t, hugin.catchup_run(w.cfg), nil)

	idx, oerr := hugin.index_open(w.cfg)
	testing.expect_value(t, oerr, nil)
	if oerr != nil {return}
	defer hugin.index_close(idx)

	ctx := hugin.Electrum_Ctx {
		idx     = idx,
		version = "hrafnar esploratest",
	}
	hexbuf: [64]byte
	spend_hex := strings.clone(hugin.txid_to_hex(spend_id, hexbuf[:]))
	defer delete(spend_hex)

	// tip height and hash
	resp := ea_get(t, &ctx, "/blocks/tip/height", 200, "tip height")
	testing.expect_value(t, resp, "1")
	tip_hash := strings.clone(ea_get(t, &ctx, "/blocks/tip/hash", 200, "tip hash"))
	defer delete(tip_hash)
	testing.expect_value(t, len(tip_hash), 64)

	// block-height -> hash -> block json roundtrip
	bh := ea_get(t, &ctx, "/block-height/1", 200, "block-height")
	testing.expect_value(t, bh, tip_hash)
	bj := ea_get(t, &ctx, fmt.tprintf("/block/%s", tip_hash), 200, "block json")
	bv, bjerr := json.parse_string(bj, .JSON, false, context.temp_allocator)
	testing.expect_value(t, bjerr, nil)
	if bobj, bok := bv.(json.Object); bok {
		testing.expect_value(t, bobj["height"].(json.Float), 1)
		testing.expect_value(t, bobj["tx_count"].(json.Float), 2)
	}

	// block txids
	txids_json := ea_get(t, &ctx, fmt.tprintf("/block/%s/txids", tip_hash), 200, "block txids")
	tv, tverr := json.parse_string(txids_json, .JSON, false, context.temp_allocator)
	testing.expect_value(t, tverr, nil)
	if tarr, tok := tv.(json.Array); tok {
		testing.expect_value(t, len(tarr), 2)
		testing.expect_value(t, tarr[1].(json.String), spend_hex)
	}

	// decoded tx: prevout resolved, fee exact (50 - 49 = 1 BTC)
	txj := ea_get(t, &ctx, fmt.tprintf("/tx/%s", spend_hex), 200, "tx json")
	xv, xerr := json.parse_string(txj, .JSON, false, context.temp_allocator)
	testing.expect_value(t, xerr, nil)
	if xobj, xok := xv.(json.Object); xok {
		testing.expect_value(t, xobj["fee"].(json.Float), f64(1 * COIN))
		vin := xobj["vin"].(json.Array)
		if len(vin) == 1 {
			in0 := vin[0].(json.Object)
			prevout, pok := in0["prevout"].(json.Object)
			testing.expect(t, pok, "prevout missing")
			if pok {
				testing.expect_value(t, prevout["value"].(json.Float), f64(50 * COIN))
			}
		}
		st := xobj["status"].(json.Object)
		testing.expect_value(t, st["confirmed"].(json.Boolean), true)
		testing.expect_value(t, st["block_height"].(json.Float), 1)
	}

	// outspend of cb0:0 -> spent by spend tx
	cb0_hex := strings.clone(hugin.txid_to_hex(cb0_id, hexbuf[:]))
	defer delete(cb0_hex)
	osj := ea_get(t, &ctx, fmt.tprintf("/tx/%s/outspend/0", cb0_hex), 200, "outspend")
	ov, oerr2 := json.parse_string(osj, .JSON, false, context.temp_allocator)
	testing.expect_value(t, oerr2, nil)
	if oobj, ook := ov.(json.Object); ook {
		testing.expect_value(t, oobj["spent"].(json.Boolean), true)
		testing.expect_value(t, oobj["txid"].(json.String), spend_hex)
	}

	// address summary: A funded 2x50, spent 50
	// (bb_script scripts aren't standard classes, so use scripthash route)
	sh_a := hugin.scripthash(script_a)
	sh_hex := strings.clone(hex64(sh_a, hexbuf[:])) // esplora: forward hex
	defer delete(sh_hex)
	sj := ea_get(t, &ctx, fmt.tprintf("/scripthash/%s", sh_hex), 200, "scripthash summary")
	sv, serr := json.parse_string(sj, .JSON, false, context.temp_allocator)
	testing.expect_value(t, serr, nil)
	if sobj, sok := sv.(json.Object); sok {
		cs := sobj["chain_stats"].(json.Object)
		testing.expect_value(t, cs["funded_txo_count"].(json.Float), 2)
		testing.expect_value(t, cs["funded_txo_sum"].(json.Float), f64(100 * COIN))
		testing.expect_value(t, cs["spent_txo_sum"].(json.Float), f64(50 * COIN))
		testing.expect_value(t, cs["tx_count"].(json.Float), 3)
	}

	// utxo list for A: one remaining coinbase output
	uj := ea_get(t, &ctx, fmt.tprintf("/scripthash/%s/utxo", sh_hex), 200, "utxo")
	uv, uerr := json.parse_string(uj, .JSON, false, context.temp_allocator)
	testing.expect_value(t, uerr, nil)
	if uarr, uok := uv.(json.Array); uok {
		testing.expect_value(t, len(uarr), 1)
	}

	// txs listing: newest first, both txs of A present
	tj := ea_get(t, &ctx, fmt.tprintf("/scripthash/%s/txs", sh_hex), 200, "txs")
	tv2, tverr2 := json.parse_string(tj, .JSON, false, context.temp_allocator)
	testing.expect_value(t, tverr2, nil)
	if tarr2, tok2 := tv2.(json.Array); tok2 {
		testing.expect_value(t, len(tarr2), 3)
	}

	// unknown route
	_ = ea_get(t, &ctx, "/definitely/not/a/route", 404, "unknown route")
	// mempool info without a mempool: zeros
	mj := ea_get(t, &ctx, "/mempool", 200, "mempool")
	testing.expect(t, strings.contains(mj, `"count":0`), "mempool should be empty")
}

// End-to-end HTTP: real daemon, real TCP, real GET.
@(test)
test_esplora_http :: proc(t: ^testing.T) {
	w: Catchup_World
	world_init(t, &w, 2)
	defer world_destroy(&w)

	sbufA: [22]byte
	script_a := bb_script(0xD3, sbufA[:])
	h0, _ := world_coinbase(t, &w, {}, script_a, 1)
	_, _ = world_coinbase(t, &w, h0, script_a, 2)
	world_flush(t, &w)
	testing.expect_value(t, hugin.build_index(w.cfg), nil)
	testing.expect_value(t, hugin.catchup_run(w.cfg), nil)

	box := Daemon_Box {
		cfg = w.cfg,
	}
	box.cfg.electrum = false
	box.cfg.esplora = true
	box.cfg.esplora_bind = "127.0.0.1:43121"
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
		s, derr := net.dial_tcp("127.0.0.1:43121")
		if derr == nil {
			sock = s
			connected = true
			break
		}
		time.sleep(50 * time.Millisecond)
	}
	testing.expect(t, connected, "esplora port never opened")
	if !connected {return}

	req := "GET /blocks/tip/height HTTP/1.1\r\nHost: x\r\n\r\n"
	_, serr := net.send_tcp(sock, transmute([]byte)req)
	testing.expect_value(t, serr, nil)
	buf: [4096]byte
	total := 0
	deadline := time.now()
	for {
		if time.duration_seconds(time.since(deadline)) > 5 {break}
		n, rerr := net.recv_tcp(sock, buf[total:])
		if rerr != nil || n == 0 {break}
		total += n
		if strings.contains(string(buf[:total]), "\r\n\r\n") &&
		   strings.has_suffix(string(buf[:total]), "1") {break}
	}
	resp := string(buf[:total])
	testing.expectf(t, strings.contains(resp, "200 OK"), "bad response: %q", resp)
	testing.expectf(t, strings.has_suffix(resp, "\r\n\r\n1"), "body should be tip height 1: %q", resp)

	// keep-alive: second request on the same connection
	req2 := "GET /blocks/tip/hash HTTP/1.1\r\nHost: x\r\n\r\n"
	_, serr2 := net.send_tcp(sock, transmute([]byte)req2)
	testing.expect_value(t, serr2, nil)
	total2 := 0
	buf2: [4096]byte
	deadline = time.now()
	for {
		if time.duration_seconds(time.since(deadline)) > 5 {break}
		n, rerr := net.recv_tcp(sock, buf2[total2:])
		if rerr != nil || n == 0 {break}
		total2 += n
		if strings.contains(string(buf2[:total2]), "\r\n\r\n") {
			body_at := strings.index(string(buf2[:total2]), "\r\n\r\n")
			if total2 - body_at - 4 >= 64 {break}
		}
	}
	resp2 := string(buf2[:total2])
	testing.expectf(t, strings.contains(resp2, "200 OK"), "keep-alive request failed: %q", resp2)

	net.close(sock)
	time.sleep(300 * time.Millisecond)
}

// Concurrency: parallel HTTP clients, every response correct.
@(private = "file")
H_Hammer :: struct {
	port: int,
	n:    int,
	got:  int,
	fail: bool,
}

@(private = "file")
h_hammer_thread :: proc(t: ^thread.Thread) {
	box := (^H_Hammer)(t.data)
	sock, derr := net.dial_tcp(fmt.tprintf("127.0.0.1:%d", box.port))
	if derr != nil {
		box.fail = true
		return
	}
	defer net.close(sock)
	buf: [8192]byte
	for _ in 0 ..< box.n {
		req := "GET /blocks/tip/height HTTP/1.1\r\nHost: x\r\n\r\n"
		if _, serr := net.send_tcp(sock, transmute([]byte)req); serr != nil {
			box.fail = true
			return
		}
		total := 0
		deadline := time.now()
		done := false
		for !done {
			if time.duration_seconds(time.since(deadline)) > 5 {
				box.fail = true
				return
			}
			n, rerr := net.recv_tcp(sock, buf[total:])
			if rerr != nil || n == 0 {
				box.fail = true
				return
			}
			total += n
			s := string(buf[:total])
			if strings.contains(s, "\r\n\r\n1") {done = true}
		}
		box.got += 1
	}
}

@(test)
test_esplora_concurrent :: proc(t: ^testing.T) {
	w: Catchup_World
	world_init(t, &w, 2)
	defer world_destroy(&w)

	sbufA: [22]byte
	script_a := bb_script(0xD4, sbufA[:])
	h0, _ := world_coinbase(t, &w, {}, script_a, 1)
	_, _ = world_coinbase(t, &w, h0, script_a, 2)
	world_flush(t, &w)
	testing.expect_value(t, hugin.build_index(w.cfg), nil)
	testing.expect_value(t, hugin.catchup_run(w.cfg), nil)

	box := Daemon_Box {
		cfg = w.cfg,
	}
	box.cfg.electrum = false
	box.cfg.esplora = true
	box.cfg.esplora_bind = "127.0.0.1:43123"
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

	ready := false
	for _ in 0 ..< 100 {
		s, derr := net.dial_tcp("127.0.0.1:43123")
		if derr == nil {
			net.close(s)
			ready = true
			break
		}
		time.sleep(50 * time.Millisecond)
	}
	testing.expect(t, ready, "esplora port never opened")
	if !ready {return}

	N :: 4
	M :: 15
	boxes: [N]H_Hammer
	clients: [N]^thread.Thread
	for i in 0 ..< N {
		boxes[i] = H_Hammer {
			port = 43123,
			n    = M,
		}
		clients[i] = thread.create(h_hammer_thread)
		clients[i].data = &boxes[i]
		clients[i].init_context = context
		thread.start(clients[i])
	}
	for i in 0 ..< N {
		thread.join(clients[i])
		thread.destroy(clients[i])
	}
	for i in 0 ..< N {
		testing.expectf(t, !boxes[i].fail, "client %d failed", i)
		testing.expect_value(t, boxes[i].got, M)
	}
	time.sleep(300 * time.Millisecond)
}

// Scripthash wire conventions — the bug that made a real wallet see an
// empty history while the CLI showed it correctly.
//
// Electrum sends sha256(spk) REVERSED (protocol spec: hashes are
// little-endian in hex). Esplora clients send it FORWARD (rust-bitcoin
// only reverses txid-like hashes; a plain sha256 prints big-endian).
// Both must land on the same index rows, and both must agree with the
// address route.
@(test)
test_scripthash_wire_conventions :: proc(t: ^testing.T) {
	w: Catchup_World
	world_init(t, &w, 2)
	defer world_destroy(&w)

	COIN :: u64(100_000_000)
	sbufA: [22]byte
	script_a := bb_script(0xE7, sbufA[:]) // P2WPKH: a real, addressable script
	sh_a := hugin.scripthash(script_a)

	h0, _ := world_coinbase(t, &w, {}, script_a, 1)
	_, _ = world_coinbase(t, &w, h0, script_a, 2)
	world_flush(t, &w)
	testing.expect_value(t, hugin.build_index(w.cfg), nil)
	testing.expect_value(t, hugin.catchup_run(w.cfg), nil)

	idx, oerr := hugin.index_open(w.cfg)
	testing.expect_value(t, oerr, nil)
	if oerr != nil {return}
	defer hugin.index_close(idx)

	ctx := hugin.Electrum_Ctx {
		idx     = idx,
		version = "hrafnar wiretest",
	}

	hexbuf: [64]byte
	forward := strings.clone(hex64(sh_a, hexbuf[:])) // sha256 as-is
	defer delete(forward)
	reversed := strings.clone(hugin.txid_to_hex(sh_a, hexbuf[:])) // display order
	defer delete(reversed)
	testing.expect(t, forward != reversed, "test vector is a palindrome; pick another script")

	addr, aok := hugin.script_to_address(script_a, .Mainnet)
	testing.expect(t, aok, "P2WPKH script must render as an address")
	defer delete(addr)

	// --- Electrum: REVERSED hex resolves; forward must NOT ---------------
	er := hugin.electrum_handle(
		&ctx,
		fmt.tprintf(`{{"id":1,"method":"blockchain.scripthash.get_history","params":["%s"]}}`, reversed),
		context.temp_allocator,
	)
	testing.expectf(t, strings.count(er, "tx_hash") == 2, "electrum reversed hex must find 2 entries: %q", er)

	ew := hugin.electrum_handle(
		&ctx,
		fmt.tprintf(`{{"id":2,"method":"blockchain.scripthash.get_history","params":["%s"]}}`, forward),
		context.temp_allocator,
	)
	testing.expectf(t, strings.count(ew, "tx_hash") == 0, "electrum forward hex must find nothing: %q", ew)

	// --- Esplora /scripthash: FORWARD hex resolves -----------------------
	st, _, sr := hugin.esplora_handle(&ctx, "GET", fmt.tprintf("/scripthash/%s/txs", forward), "", context.temp_allocator)
	testing.expect_value(t, st, 200)
	testing.expectf(t, strings.count(sr, `"txid"`) >= 2, "esplora forward scripthash must find 2 txs: %q", sr)

	sum_status, _, sum := hugin.esplora_handle(&ctx, "GET", fmt.tprintf("/scripthash/%s", forward), "", context.temp_allocator)
	testing.expect_value(t, sum_status, 200)
	testing.expectf(t, strings.contains(sum, `"funded_txo_count":2`), "esplora scripthash summary wrong: %q", sum)

	// --- Esplora /address: must match the scripthash route ---------------
	at, _, ar := hugin.esplora_handle(&ctx, "GET", fmt.tprintf("/address/%s", addr), "", context.temp_allocator)
	testing.expect_value(t, at, 200)
	testing.expectf(t, strings.contains(ar, `"funded_txo_count":2`), "esplora address summary wrong: %q", ar)
	testing.expectf(
		t,
		strings.contains(ar, fmt.tprintf(`"funded_txo_sum":%d`, 2 * 50 * COIN)),
		"esplora address sum wrong: %q",
		ar,
	)
}


// bdk_esplora rebuilds each transaction from the JSON (version, locktime,
// inputs with prevout/scriptsig/SEQUENCE/witness, outputs) and derives its
// txid. A wrong field there yields a wrong txid and the wallet silently
// discards everything — which is exactly how a placeholder "sequence":0
// produced an empty wallet against a perfectly good index. Assert the
// fields a rebuild depends on.
@(test)
test_esplora_tx_rebuildable :: proc(t: ^testing.T) {
	w: Catchup_World
	world_init(t, &w, 2)
	defer world_destroy(&w)

	COIN :: u64(100_000_000)
	sbufA, sbufB: [22]byte
	script_a := bb_script(0xE9, sbufA[:])
	script_b := bb_script(0xEA, sbufB[:])

	h0, cb0_id := world_coinbase(t, &w, {}, script_a, 1)
	cb1, _ := bb_tx(nil, {{50 * COIN, script_a}}, 2)
	append(&w.tx_raws, cb1)
	spend, spend_id := bb_tx({{prev = {cb0_id, 0}}}, {{49 * COIN, script_b}})
	append(&w.tx_raws, spend)
	blk1, _ := bb_block(h0, {cb1, spend}, 2)
	append(&w.blocks, blk1)
	world_flush(t, &w)
	testing.expect_value(t, hugin.build_index(w.cfg), nil)
	testing.expect_value(t, hugin.catchup_run(w.cfg), nil)

	idx, oerr := hugin.index_open(w.cfg)
	testing.expect_value(t, oerr, nil)
	if oerr != nil {return}
	defer hugin.index_close(idx)

	ctx := hugin.Electrum_Ctx{idx = idx, version = "hrafnar rebuild"}
	hexbuf: [64]byte
	spend_hex := strings.clone(hugin.txid_to_hex(spend_id, hexbuf[:]))
	defer delete(spend_hex)

	_, _, body := hugin.esplora_handle(&ctx, "GET", fmt.tprintf("/tx/%s", spend_hex), "", context.temp_allocator)
	// The same page again comes from what the first rendering remembered
	// (transaction locations, previous outputs, addresses) and must not
	// differ by a byte.
	_, _, body_again := hugin.esplora_handle(&ctx, "GET", fmt.tprintf("/tx/%s", spend_hex), "", context.temp_allocator)
	testing.expect(t, body == body_again, "a transaction rendered twice must render the same")
	testing.expect(t, strings.contains(body_again, `"prevout":{`), "a spend's inputs must show what they spend")
	v, jerr := json.parse_string(body, .JSON, false, context.temp_allocator)
	testing.expect_value(t, jerr, nil)
	obj, ok := v.(json.Object)
	testing.expect(t, ok, "tx json must be an object")
	if !ok {return}

	// The real transaction, for comparison.
	real_tx, consumed := hugin.tx_parse(spend, false)
	testing.expect(t, consumed > 0, "test tx must parse")

	testing.expect_value(t, obj["txid"].(json.String), spend_hex)
	testing.expect_value(t, obj["size"].(json.Float), f64(len(spend)))
	testing.expect_value(t, obj["weight"].(json.Float), f64(real_tx.weight))

	vin, vok := obj["vin"].(json.Array)
	testing.expect(t, vok && len(vin) == 1, "one input expected")
	if !vok || len(vin) != 1 {return}
	in0 := vin[0].(json.Object)

	// Sequence must be the REAL value from the wire, never a placeholder.
	iit: hugin.Tx_Input_Iter
	hugin.tx_input_iter_init(&iit, &real_tx)
	inp, _, iok := hugin.tx_input_iter_next(&iit)
	testing.expect(t, iok, "input must iterate")
	testing.expect_value(t, in0["sequence"].(json.Float), f64(inp.sequence))
	testing.expectf(t, inp.sequence != 0, "test vector should use a nonzero sequence (got %d)", inp.sequence)

	testing.expect_value(t, in0["txid"].(json.String), strings.clone(hugin.txid_to_hex(cb0_id, hexbuf[:]), context.temp_allocator))
	testing.expect_value(t, in0["vout"].(json.Float), 0)
	testing.expect_value(t, obj["version"].(json.Float), f64(u32(spend[0]) | u32(spend[1])<<8 | u32(spend[2])<<16 | u32(spend[3])<<24))
	testing.expect_value(t, obj["locktime"].(json.Float), f64(u32(spend[len(spend)-4]) | u32(spend[len(spend)-3])<<8 | u32(spend[len(spend)-2])<<16 | u32(spend[len(spend)-1])<<24))
}

// Paging through an address's transactions must be BOUNDED and CORRECT.
//
// It used to resolve the address's ENTIRE history to emit one 25-entry page,
// so every page cost what the deepest page costs — thousands of block reads
// to return 25 rows on a busy address. That is why the endpoint carried a
// history guard at all. It now walks rows (cheap) and resolves txids only
// for the page it emits, so the guard is gone from this route.
//
// The delicate part is the cursor: Txloc_Value carries height but not txnum,
// so when an address appears in several transactions in the SAME block,
// height alone does not say where to resume.
//
// The fixture is shaped to actually exercise that. SEVEN transactions per
// block means a 25-entry page ends 4 transactions into a block (25 = 3*7+4),
// so the cursor is NOT the top entry at its height. With 3 per block the
// boundary always lands on a block's first entry and a cursor that ignores
// txnum passes anyway — verified, which is why the shape matters. The
// coinbase also pays the address 8 times, so several history rows share one
// (height, txnum) and the dedupe is exercised too.
@(test)
test_esplora_txs_pagination_is_bounded_and_exact :: proc(t: ^testing.T) {
	w: Catchup_World
	world_init(t, &w, 2)
	defer world_destroy(&w)

	COIN :: u64(100_000_000)
	sbuf: [22]byte
	script := bb_script(0xE7, sbuf[:])

	Spendable :: struct {
		id:   [32]u8,
		vout: u32,
	}
	pool := make([dynamic]Spendable, 0, 128, context.allocator)
	defer delete(pool)

	BLOCKS :: 14
	PER_BLOCK_SPENDS :: 6
	total_txs := 0
	prev: [32]u8
	for b in 0 ..< BLOCKS {
		txs := make([dynamic][]byte, 0, 8, context.allocator)
		defer delete(txs)

		cb_outs := make([dynamic]BB_Output, 0, 8, context.temp_allocator)
		for _ in 0 ..< 8 {
			append(&cb_outs, BB_Output{6 * COIN, script})
		}
		cb, cb_id := bb_tx(nil, cb_outs[:], u32(1000 + b))
		append(&w.tx_raws, cb)
		append(&txs, cb)

		fresh := make([dynamic]Spendable, 0, 16, context.temp_allocator)
		for v in 0 ..< 8 {
			append(&fresh, Spendable{cb_id, u32(v)})
		}
		spends := 0
		for len(pool) > 0 && spends < PER_BLOCK_SPENDS {
			src := pool[len(pool) - 1]
			pop(&pool)
			raw, id := bb_tx({{prev = {src.id, src.vout}}}, {{5 * COIN, script}})
			append(&w.tx_raws, raw)
			append(&txs, raw)
			append(&fresh, Spendable{id, 0})
			spends += 1
		}
		for sp in fresh {
			append(&pool, sp)
		}
		total_txs += len(txs)

		blk, h := bb_block(prev, txs[:], u32(1000 + b))
		append(&w.blocks, blk)
		prev = h
	}
	world_flush(t, &w)
	testing.expect_value(t, hugin.build_index(w.cfg), nil)
	testing.expect_value(t, hugin.catchup_run(w.cfg), nil)
	testing.expectf(t, total_txs > 25, "fixture must exceed one page, got %d", total_txs)

	idx, oerr := hugin.index_open(w.cfg)
	testing.expect_value(t, oerr, nil)
	if oerr != nil {return}
	defer hugin.index_close(idx)

	ctx := hugin.Electrum_Ctx {
		idx         = idx,
		version     = "hrafnar pagetest",
		// Deliberately BELOW this address's history size: a bounded page must
		// serve it anyway. This is the guard that used to reject the route.
		max_history = 5,
	}

	sh := hugin.scripthash(script)
	hexbuf: [64]byte
	sh_hex := strings.clone(hex64(sh, hexbuf[:])) // esplora: forward hex
	defer delete(sh_hex)

	seen := make([dynamic]string, 0, 128, context.temp_allocator)
	dedupe := make(map[string]bool, context.temp_allocator)
	heights := make([dynamic]int, 0, 128, context.temp_allocator)
	cursor := ""
	for _ in 0 ..< 20 {
		path := fmt.tprintf("/scripthash/%s/txs/chain", sh_hex)
		if cursor != "" {
			path = fmt.tprintf("/scripthash/%s/txs/chain/%s", sh_hex, cursor)
		}
		body := ea_get(t, &ctx, path, 200, "txs page")
		parsed, perr := json.parse_string(body, .JSON, false, context.temp_allocator)
		testing.expect_value(t, perr, nil)
		arr, aok := parsed.(json.Array)
		if !aok || len(arr) == 0 {break}
		for v in arr {
			obj, ook := v.(json.Object)
			if !ook {continue}
			id, idok := obj["txid"].(json.String)
			if !idok {continue}
			if id in dedupe {
				testing.expectf(t, false, "txid %s was served on more than one page", id)
			}
			dedupe[id] = true
			append(&seen, id)
			if st, sok := obj["status"].(json.Object); sok {
				if hf, hok := st["block_height"].(json.Float); hok {
					append(&heights, int(hf))
				}
			}
		}
		cursor = seen[len(seen) - 1]
	}

	testing.expectf(
		t,
		len(seen) == total_txs,
		"paging returned %d of %d transactions — pages drop or repeat entries across same-height boundaries",
		len(seen),
		total_txs,
	)
	for i in 1 ..< len(heights) {
		testing.expectf(
			t,
			heights[i] <= heights[i - 1],
			"pages are not newest-first across the boundary: height %d followed %d",
			heights[i],
			heights[i - 1],
		)
	}

	// Over the limit, on an exact index: the totals are still served (they
	// cost the same for any address); the full unspent list is refused.
	summary := ea_get(t, &ctx, fmt.tprintf("/scripthash/%s", sh_hex), 200, "summary of an address over the limit")
	testing.expectf(t, strings.contains(summary, `"chain_stats"`), "summary lacks chain_stats: %s", summary)
	_ = ea_get(t, &ctx, fmt.tprintf("/scripthash/%s/utxo", sh_hex), 400, "unspent list of an address over the limit")
}

// Script disassembly is the text electrs writes, opcode for opcode. These
// are scripts from the chain with the disassembly a public electrs-based
// explorer gives for them: coinbase scripts (where OP_2DROP, OP_NUMEQUAL
// and the high opcodes turn up as stray bytes), pushes that run past the
// end of the script, a long push, multisig. The table once named thirty-odd
// opcodes and printed OP_UNKNOWN for the rest.
@(test)
test_esplora_script_asm_matches_electrs :: proc(t: ^testing.T) {
	Vector :: struct {
		script: string,
		asm_:   string,
	}
	vectors := []Vector {
		{"6a224e6f7420796f757220696e707574732c206e6f7420796f7572206f7574707574732e005152535455565758595a5b5c5d5e5f60", "OP_RETURN OP_PUSHBYTES_34 4e6f7420796f757220696e707574732c206e6f7420796f7572206f7574707574732e OP_0 OP_PUSHNUM_1 OP_PUSHNUM_2 OP_PUSHNUM_3 OP_PUSHNUM_4 OP_PUSHNUM_5 OP_PUSHNUM_6 OP_PUSHNUM_7 OP_PUSHNUM_8 OP_PUSHNUM_9 OP_PUSHNUM_10 OP_PUSHNUM_11 OP_PUSHNUM_12 OP_PUSHNUM_13 OP_PUSHNUM_14 OP_PUSHNUM_15 OP_PUSHNUM_16"},
		{"03205a07f4d3f9da09acf878c2c9c96c410d69758f0eae0e479184e0564589052e832c42899c867100010000000000000000db9901006052ce25d80acfde2f425443432f20537570706f7274202f4e59412f000000000000000000000000000000000000", "OP_PUSHBYTES_3 205a07 OP_RETURN_244 OP_RETURN_211 OP_RETURN_249 OP_RETURN_218 OP_PUSHBYTES_9 acf878c2c9c96c410d OP_VERIFY OP_DROP OP_NEGATE OP_PUSHBYTES_14 ae0e479184e0564589052e832c42 OP_RESERVED1 OP_NUMEQUAL OP_XOR OP_2ROT OP_0 OP_PUSHBYTES_1 00 OP_0 OP_0 OP_0 OP_0 OP_0 OP_0 OP_0 OP_RETURN_219 OP_RSHIFT OP_PUSHBYTES_1 00 OP_PUSHNUM_16 OP_PUSHNUM_2 OP_RETURN_206 OP_PUSHBYTES_37 d80acfde2f425443432f20537570706f7274202f4e59412f00000000000000000000000000 OP_0 OP_0 OP_0 OP_0 OP_0"},
		{"0378d40315e4b883e5bda9e7a59ee4bb99e9b1bc520424f41000fabe6d6d5a5ed7b0ae6b4a6532f5c0aa01f14b700a783d471eb65bd5f5dc2c524a6e96d1040000000000000018ce35070000000000000637", "OP_PUSHBYTES_3 78d403 OP_PUSHBYTES_21 e4b883e5bda9e7a59ee4bb99e9b1bc520424f41000 OP_RETURN_250 OP_RETURN_190 OP_2DROP OP_2DROP OP_PUSHNUM_10 OP_PUSHNUM_14 OP_RETURN_215 OP_NOP1 OP_CHECKMULTISIG OP_TOALTSTACK OP_PUSHBYTES_74 <push past end>"},
		{"76a914ec95e18ca209db1a346b46e5b2548fb5a6c741d288ac", "OP_DUP OP_HASH160 OP_PUSHBYTES_20 ec95e18ca209db1a346b46e5b2548fb5a6c741d2 OP_EQUALVERIFY OP_CHECKSIG"},
		{"03da160f102f65636173682e65786368616e67652f0464db6785c5af6d810300162200000000", "OP_PUSHBYTES_3 da160f OP_PUSHBYTES_16 2f65636173682e65786368616e67652f OP_PUSHBYTES_4 64db6785 OP_RETURN_197 OP_CHECKMULTISIGVERIFY OP_2DROP OP_RIGHT OP_PUSHBYTES_3 001622 OP_0 OP_0 OP_0 OP_0"},
		{"03706408fabe6d6d39369afd4ea6132131f2fb5845801020ca484ae4aa70db796980aff8f0e505a10100000000000000286510007a261b000031564acb1a2f736c7573682f", "OP_PUSHBYTES_3 706408 OP_RETURN_250 OP_RETURN_190 OP_2DROP OP_2DROP OP_PUSHBYTES_57 369afd4ea6132131f2fb5845801020ca484ae4aa70db796980aff8f0e505a10100000000000000286510007a261b000031564acb1a2f736c75 OP_IFDUP OP_ENDIF OP_PUSHBYTES_47 <push past end>"},
		{"0350f80c0f2f736c7573682f3c00ab05a4cfdfc7fabe6d6d7ec3238a244076bde571abc7b5e96d101080a65bc19d5306f2e26d4dcc0a685b1000000000000000000037291a00660000000000", "OP_PUSHBYTES_3 50f80c OP_PUSHBYTES_15 2f736c7573682f3c00ab05a4cfdfc7 OP_RETURN_250 OP_RETURN_190 OP_2DROP OP_2DROP OP_CAT OP_RETURN_195 OP_PUSHBYTES_35 8a244076bde571abc7b5e96d101080a65bc19d5306f2e26d4dcc0a685b100000000000 OP_0 OP_0 OP_0 OP_0 OP_PUSHBYTES_55 <push past end>"},
		{"a914f663fa1523cae236cf72549fa954f1bc2f79682387", "OP_HASH160 OP_PUSHBYTES_20 f663fa1523cae236cf72549fa954f1bc2f796823 OP_EQUAL"},
		{"03a8070f0c45435820536f6c6f706f6f6c048f89d5f1f1395cd10000002461352900", "OP_PUSHBYTES_3 a8070f OP_PUSHBYTES_12 45435820536f6c6f706f6f6c OP_PUSHBYTES_4 8f89d5f1 OP_RETURN_241 OP_PUSHBYTES_57 <push past end>"},
		{"6a4c2952534b424c4f434b3ae36d45bffb1129ddc03e3195fc61177001f9239c3c51ea1114bb33d6f88b84f4", "OP_RETURN OP_PUSHDATA1 52534b424c4f434b3ae36d45bffb1129ddc03e3195fc61177001f9239c3c51ea1114bb33d6f88b84f4"},
		{"031c17040d00456c6967697573005278d514fabe6d6d7389943a57e573229a5d4dd68c3d137ec3754e587dd4362d0cf1cee0540473980400000000000000002f7373352f00900a5880bf7f0000f5830100", "OP_PUSHBYTES_3 1c1704 OP_PUSHBYTES_13 00456c6967697573005278d514 OP_RETURN_250 OP_RETURN_190 OP_2DROP OP_2DROP OP_IFDUP OP_RESERVED1 OP_SUB OP_PUSHBYTES_58 <push past end>"},
		{"03d06c040d00456c696769757300531ec90dfabe6d6d0ef9e15e23ddd27d41e918fee20be72ab1d31ee5b7bf513747a075bc98b2a6100400000000000000002f7330746573742f0050217a1500000000b45f0100", "OP_PUSHBYTES_3 d06c04 OP_PUSHBYTES_13 00456c696769757300531ec90d OP_RETURN_250 OP_RETURN_190 OP_2DROP OP_2DROP OP_PUSHBYTES_14 f9e15e23ddd27d41e918fee20be7 OP_PUSHBYTES_42 b1d31ee5b7bf513747a075bc98b2a6100400000000000000002f7330746573742f0050217a1500000000 OP_NOP5 OP_PUSHNUM_15 OP_PUSHBYTES_1 00"},
		{"03f09c091b4d696e656420627920416e74506f6f6c313139ae006f20074d6528fabe6d6d2ab1948d50b3d991e2a0821df74358ed9c2553af00c7a61f97771ca0acee106e0400000000000000cbec00802461f905", "OP_PUSHBYTES_3 f09c09 OP_PUSHBYTES_27 4d696e656420627920416e74506f6f6c313139ae006f20074d6528 OP_RETURN_250 OP_RETURN_190 OP_2DROP OP_2DROP OP_PUSHBYTES_42 b1948d50b3d991e2a0821df74358ed9c2553af00c7a61f97771ca0acee106e0400000000000000cbec00 OP_LEFT OP_PUSHBYTES_36 <push past end>"},
	}
	unhex :: proc(s: string) -> []byte {
		out := make([]byte, len(s) / 2, context.temp_allocator)
		val :: proc(c: byte) -> byte {
			switch c {
			case '0' ..= '9':
				return c - '0'
			case 'a' ..= 'f':
				return c - 'a' + 10
			}
			return 0
		}
		for i in 0 ..< len(out) {
			out[i] = val(s[2 * i]) << 4 | val(s[2 * i + 1])
		}
		return out
	}
	for v in vectors {
		b := strings.builder_make(context.temp_allocator)
		hugin.esplora_script_asm(&b, unhex(v.script))
		testing.expectf(t, strings.to_string(b) == v.asm_, "script %s\n   got: %s\n  want: %s", v.script, strings.to_string(b), v.asm_)
	}

	// Not from the chain, but the rest of the same rules: every opcode has
	// a name, an empty push is its opcode alone, and a script cut short
	// inside a push's length ends in its own marker, with no opcode and no
	// space before it.
	more := []Vector {
		{"", ""},
		{"00", "OP_0"},
		{"4f50", "OP_PUSHNUM_NEG1 OP_RESERVED"},
		{"6162636465666768", "OP_NOP OP_VER OP_IF OP_NOTIF OP_VERIF OP_VERNOTIF OP_ELSE OP_ENDIF"},
		{"a6a7a8a9aaabacadaeaf", "OP_RIPEMD160 OP_SHA1 OP_SHA256 OP_HASH160 OP_HASH256 OP_CODESEPARATOR OP_CHECKSIG OP_CHECKSIGVERIFY OP_CHECKMULTISIG OP_CHECKMULTISIGVERIFY"},
		{"b0b1b2b3b9babbfeff", "OP_NOP1 OP_CLTV OP_CSV OP_NOP4 OP_NOP10 OP_CHECKSIGADD OP_RETURN_187 OP_RETURN_254 OP_INVALIDOPCODE"},
		{"4c00", "OP_PUSHDATA1"},
		{"4c02abcd", "OP_PUSHDATA1 abcd"},
		{"4d0200abcd", "OP_PUSHDATA2 abcd"},
		{"4e02000000abcd", "OP_PUSHDATA4 abcd"},
		{"4c05ab", "OP_PUSHDATA1 <push past end>"},
		{"4effffffff", "OP_PUSHDATA4 <push past end>"},
		{"764c", "OP_DUP<unexpected end>"},
		{"4d01", "<unexpected end>"},
		{"02ab", "OP_PUSHBYTES_2 <push past end>"},
	}
	for v in more {
		b := strings.builder_make(context.temp_allocator)
		hugin.esplora_script_asm(&b, unhex(v.script))
		testing.expectf(t, strings.to_string(b) == v.asm_, "script %s\n   got: %s\n  want: %s", v.script, strings.to_string(b), v.asm_)
	}
}
