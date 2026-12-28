package hugin

// Lowercase hex, sixteen bytes at a time.
//
// Most of what the server sends is hex — transaction ids, scripts, raw
// transactions, headers — and writing it a digit at a time was among the
// larger costs of rendering a page of transactions. Each step here splits
// sixteen bytes into their high and low halves, turns all thirty-two
// halves into characters at once and interleaves them. Only operations
// every target has in its baseline (SSE2, NEON) are used, so there is no
// runtime dispatch and no second code path to keep right; the last few
// bytes of an input go through the plain loop.

import "base:intrinsics"
import "core:simd"

@(private = "file", rodata)
HEX_DIGITS := [16]u8{'0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'a', 'b', 'c', 'd', 'e', 'f'}

@(private = "file")
hex_chars :: #force_inline proc "contextless" (nibbles: simd.u8x16) -> simd.u8x16 {
	// '0'..'9' are 48 + n; 'a'..'f' are 87 + n, 39 further on.
	nine: simd.u8x16 = 9
	zero: simd.u8x16 = '0'
	gap: simd.u8x16 = 'a' - '0' - 10
	return nibbles + zero + (simd.lanes_gt(nibbles, nine) & gap)
}

@(private = "file")
hex_store16 :: #force_inline proc "contextless" (dst: [^]byte, v: simd.u8x16) {
	low_mask: simd.u8x16 = 0x0F
	four: simd.u8x16 = 4
	hi := hex_chars(simd.shr(v, four))
	lo := hex_chars(v & low_mask)
	a := simd.shuffle(hi, lo, 0, 16, 1, 17, 2, 18, 3, 19, 4, 20, 5, 21, 6, 22, 7, 23)
	b := simd.shuffle(hi, lo, 8, 24, 9, 25, 10, 26, 11, 27, 12, 28, 13, 29, 14, 30, 15, 31)
	intrinsics.unaligned_store((^simd.u8x16)(dst), a)
	intrinsics.unaligned_store((^simd.u8x16)(dst[16:]), b)
}

// hex_encode writes the hex of src into dst, which must hold twice its
// length, and returns how many bytes it wrote. A dst that is too short
// gets nothing.
hex_encode :: proc "contextless" (dst: []byte, src: []byte) -> int {
	n := len(src)
	if len(dst) < 2 * n {
		return 0
	}
	#no_bounds_check {
		i := 0
		for ; i + 16 <= n; i += 16 {
			v := intrinsics.unaligned_load((^simd.u8x16)(&src[i]))
			hex_store16(raw_data(dst[2 * i:]), v)
		}
		for ; i < n; i += 1 {
			dst[2 * i] = HEX_DIGITS[src[i] >> 4]
			dst[2 * i + 1] = HEX_DIGITS[src[i] & 0xF]
		}
	}
	return 2 * n
}

// hex_encode_reversed32 writes a 32-byte hash in display order — last
// byte first, the way transaction ids and block hashes are shown — into
// the first 64 bytes of dst.
hex_encode_reversed32 :: proc "contextless" (dst: ^[64]byte, hash: ^[32]u8) {
	upper := intrinsics.unaligned_load((^simd.u8x16)(&hash[16]))
	lower := intrinsics.unaligned_load((^simd.u8x16)(&hash[0]))
	hex_store16(raw_data(dst[:]), simd.lanes_reverse(upper))
	hex_store16(raw_data(dst[32:]), simd.lanes_reverse(lower))
}
