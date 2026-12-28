package hugin

// Direct JSON writers for the lists that are rendered by the hundred per
// request. fmt.sbprintf parses its format string and boxes every argument
// each time it is called; for a history of a few hundred entries that was
// most of the request.

import "core:strings"

// jw_uint appends v in decimal.
jw_uint :: proc(b: ^strings.Builder, v: u64) {
	buf: [20]byte
	i := len(buf)
	v := v
	for {
		i -= 1
		buf[i] = byte('0' + v % 10)
		v /= 10
		if v == 0 {break}
	}
	strings.write_bytes(b, buf[i:])
}

// jw_txid appends a txid as the 64 hex digits it is displayed with
// (byte-reversed).
jw_txid :: proc(b: ^strings.Builder, txid: [32]u8) {
	// Straight into the builder: no pass through a buffer of its own.
	txid := txid
	at := len(b.buf)
	if non_zero_resize(&b.buf, at + 64) != nil {
		return
	}
	hex_encode_reversed32((^[64]byte)(raw_data(b.buf[at:])), &txid)
}
