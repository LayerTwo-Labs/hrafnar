package hugin

// Every block's transaction ids, on disk.
//
// The index names a transaction by where it is (height and position, or
// file and offset), never by its id: the id is a hash of the bytes, so it
// can always be worked out. But working it out for one merkle proof means
// hashing every transaction in the block, and for one history entry
// walking the block to the transaction. The per-block cache
// (block_cache.odin) pays that once per block it holds, and on a long
// chain it holds a week or two of blocks: a wallet asking about older
// transactions pays in full each time.
//
// So the ids are kept: 32 bytes per transaction, in two flat files.
//
//   txids.dat   header, then one record per block, in no particular
//               order: its txids in groups of TXID_GROUP, each group
//               followed by a CRC32C over (block hash, group number, the
//               group's bytes); then, for a block of more than one group,
//               the merkle node above each group (the tree's level 6)
//               and a CRC32C over those.
//   txids.idx   header, then one fixed record per height: where the
//               block's record starts, how many txids it has, the first
//               bytes of the block's hash, and a CRC32C over the height
//               and the rest of the record.
//
// A record proves itself, like the serving caches do, and is never
// invalidated by anyone. The index record names the block it was written
// for; a reader that finds another block at that height on its chain
// treats the height as not stored. Each group's checksum is bound to the
// block hash and its position, so bytes that are damaged, torn, or belong
// to another block do not pass. Whatever does not pass is simply not
// used: the block file is still there, and every reader falls back to it.
// That is also why an index built before this existed, or with
// `txids = off`, needs nothing: a missing file is every height not stored.
//
// The stored merkle nodes make a proof cheap without the cache: the 64
// txids of one group give the bottom six steps of the branch, the nodes
// above the groups give the rest, and the root that comes out is compared
// with the header's — so a proof read from here is checked against the
// chain every time, by more than a checksum.
//
// Writes need no ordering between the two files for the same reason. The
// bulk build writes records from all its workers and syncs both files at
// the end; catch-up writes a block's record when the block is promoted
// into the main body, and never one for a block a reorg can still
// replace; a backfill (txid_backfill.odin) writes the records an older
// index lacks, possibly while a daemon is promoting. A record is appended
// under flock on txids.dat, so writers in different processes never
// claim the same bytes; its index record is written only after it.

import "base:runtime"
import "core:log"
import "core:os"
import "core:sync"

import munin "../munin"

TXID_DAT_NAME :: "txids.dat"
TXID_IDX_NAME :: "txids.idx"
TXID_STORE_VERSION :: 1
// Txids per checksummed group: a lookup of one txid reads and checks one
// group, about 2 KB.
TXID_GROUP :: 64

@(private = "file")
TXID_HEADER_LEN :: 16
@(private = "file")
TXID_IDX_REC :: 24 // offset8 | count4 | hash8 | crc4
@(private = "file")
TXID_GROUP_BYTES :: TXID_GROUP * 32 + 4

@(private = "file", rodata)
TXID_DAT_MAGIC := [8]u8{'H', 'R', 'T', 'X', 'D', 'A', 'T', 0}
@(private = "file", rodata)
TXID_IDX_MAGIC := [8]u8{'H', 'R', 'T', 'X', 'I', 'D', 'X', 0}

Txid_Store :: struct {
	dat:       ^os.File,
	idx:       ^os.File,
	append_mu: sync.Mutex, // with flock on dat: one record appended at a time
	writable:  bool,
	complaints: int, // atomic: damaged records reported so far
	allocator: runtime.Allocator,
}

// txid_store_open opens the store in index_dir. For reading, a store that
// does not exist is not an error: the result is nil, and every lookup on a
// nil store says "not stored". For writing it is created.
txid_store_open :: proc(
	index_dir: string,
	writable: bool,
	allocator := context.allocator,
) -> (
	s: ^Txid_Store,
	err: Error,
) {
	dat_path := index_subpath(index_dir, TXID_DAT_NAME)
	idx_path := index_subpath(index_dir, TXID_IDX_NAME)
	flags := os.File_Flags{.Read}
	if writable {
		flags = {.Read, .Write, .Create}
	}
	perm := os.Permissions_Read_All + {.Write_User}
	dat, derr := os.open(dat_path, flags, perm)
	if derr != nil {
		if !writable && txid_not_exist(derr) {
			return nil, nil
		}
		return nil, derr
	}
	idx, ierr := os.open(idx_path, flags, perm)
	if ierr != nil {
		os.close(dat)
		if !writable && txid_not_exist(ierr) {
			return nil, nil
		}
		return nil, ierr
	}
	// Checked before anything is allocated, so that every failure below
	// has only the two files to close. (A deferred `s = nil` would not do:
	// `or_return` has already taken the value it returns.)
	herr := txid_header_check(dat, TXID_DAT_MAGIC, writable)
	if herr == nil {
		herr = txid_header_check(idx, TXID_IDX_MAGIC, writable)
	}
	if herr != nil {
		os.close(dat)
		os.close(idx)
		return nil, herr
	}
	s = new(Txid_Store, allocator)
	s.dat = dat
	s.idx = idx
	s.writable = writable
	s.allocator = allocator
	return s, nil
}

txid_store_close :: proc(s: ^Txid_Store) {
	if s == nil {
		return
	}
	if s.dat != nil {os.close(s.dat)}
	if s.idx != nil {os.close(s.idx)}
	free(s, s.allocator)
}

// txid_store_remove deletes the store's files, if any: a bulk build
// starts from nothing.
txid_store_remove :: proc(index_dir: string) {
	os.remove(index_subpath(index_dir, TXID_DAT_NAME))
	os.remove(index_subpath(index_dir, TXID_IDX_NAME))
}

@(private = "file")
index_subpath :: proc(index_dir, name: string) -> string {
	buf := make([]byte, len(index_dir) + 1 + len(name), context.temp_allocator)
	n := copy(buf, index_dir)
	buf[n] = '/'
	copy(buf[n + 1:], name)
	return string(buf)
}

@(private = "file")
txid_not_exist :: proc(err: os.Error) -> bool {
	ge, is_ge := err.(os.General_Error)
	return is_ge && ge == .Not_Exist
}

// A new (empty) file gets its header; an existing one must carry ours. A
// file from a later version is refused, never read on a guess.
@(private = "file")
txid_header_check :: proc(f: ^os.File, magic: [8]u8, writable: bool) -> (err: Error) {
	magic := magic
	hdr: [TXID_HEADER_LEN]byte
	size := os.file_size(f) or_return
	if size == 0 && writable {
		copy(hdr[0:8], magic[:])
		put_u32le(hdr[8:], TXID_STORE_VERSION)
		n := os.write_at(f, hdr[:], 0) or_return
		if n != len(hdr) {
			return Corruption.Truncated
		}
		return nil
	}
	n, rerr := os.read_at(f, hdr[:], 0)
	if n != len(hdr) {
		if rerr != nil && rerr != .EOF {
			return rerr
		}
		return Corruption.Truncated
	}
	for b, i in magic {
		if hdr[i] != b {
			return Corruption.Bad_Magic
		}
	}
	if get_u32le(hdr[8:]) != TXID_STORE_VERSION {
		return Corruption.Bad_Header
	}
	return nil
}

@(private = "file")
txid_group_crc :: proc "contextless" (hash: ^[32]u8, group: u32, data: []byte) -> u32 {
	g: [4]byte
	put_u32le(g[:], group)
	c := munin.crc32c_update(0, hash[:])
	c = munin.crc32c_update(c, g[:])
	return munin.crc32c_update(c, data)
}

@(private = "file")
txid_idx_crc :: proc "contextless" (height: u32, rec: []byte) -> u32 {
	h: [4]byte
	put_u32le(h[:], height)
	c := munin.crc32c_update(0, h[:])
	return munin.crc32c_update(c, rec[:TXID_IDX_REC - 4])
}

@(private = "file")
TXID_MIDS_TAG :: 0xFFFF_FFFF // the "group number" the merkle nodes are checksummed under

@(private = "file")
txid_groups :: proc "contextless" (count: int) -> int {
	return (count + TXID_GROUP - 1) / TXID_GROUP
}

@(private = "file")
txid_record_len :: proc "contextless" (count: int) -> int {
	groups := txid_groups(count)
	n := count * 32 + groups * 4
	if groups > 1 {
		n += groups * 32 + 4
	}
	return n
}

// merkle_pair is one step of Bitcoin's merkle tree.
@(private = "file")
merkle_pair :: proc(a, b: ^[32]u8) -> [32]u8 {
	buf: [64]byte
	copy(buf[0:32], a[:])
	copy(buf[32:64], b[:])
	return sha256d(buf[:])
}

// merkle_level_up computes the next level of the tree in place and
// returns its width. An odd level's last node is paired with itself.
@(private = "file")
merkle_level_up :: proc(level: [][32]u8) -> int {
	n := len(level)
	for i in 0 ..< (n + 1) / 2 {
		level[i] = merkle_pair(&level[2 * i], &level[min(2 * i + 1, n - 1)])
	}
	return (n + 1) / 2
}

// txid_store_put writes the record of the block with this hash at this
// height. Safe to call from several threads at once. Nothing is synced:
// see txid_store_sync.
//
// Writing the record works out most of the block's merkle tree. Given the
// header's merkle root, the rest is worked out too and compared, and a
// block whose txids do not lead to it is refused with Bad_Merkle_Root and
// not written — so a caller that passes the root need not check the block
// against its header separately.
txid_store_put :: proc(
	s: ^Txid_Store,
	height: u32,
	hash: [32]u8,
	txids: [][32]u8,
	root: ^[32]u8 = nil,
) -> (
	err: Error,
) {
	if s == nil || !s.writable || len(txids) == 0 {
		return nil
	}
	hash := hash
	total := txid_record_len(len(txids))
	// Not the temporary allocator: a build worker calls this for every
	// block of a file without a reset in between.
	buf := make([]byte, total, s.allocator)
	defer delete(buf, s.allocator)
	at := 0
	for g := 0; g * TXID_GROUP < len(txids); g += 1 {
		part := txids[g * TXID_GROUP:min((g + 1) * TXID_GROUP, len(txids))]
		start := at
		for &id in part {
			copy(buf[at:], id[:])
			at += 32
		}
		put_u32le(buf[at:], txid_group_crc(&hash, u32(g), buf[start:at]))
		at += 4
	}
	groups := txid_groups(len(txids))
	if groups > 1 || root != nil {
		// Level 6 of the merkle tree: six halvings of the whole level,
		// so the pairing at each odd width is the block's own.
		level := make([][32]u8, len(txids), s.allocator)
		defer delete(level, s.allocator)
		copy(level, txids)
		width := len(level)
		for _ in 0 ..< 6 {
			if width == 1 {
				break
			}
			width = merkle_level_up(level[:width])
		}
		if groups > 1 {
			start := at
			for &node in level[:width] {
				copy(buf[at:], node[:])
				at += 32
			}
			put_u32le(buf[at:], txid_group_crc(&hash, TXID_MIDS_TAG, buf[start:at]))
			at += 4
		}
		if root != nil {
			for width > 1 {
				width = merkle_level_up(level[:width])
			}
			if level[0] != root^ {
				return Corruption.Bad_Merkle_Root
			}
		}
	}
	// Appended at the file's end as it is now, under a lock that other
	// processes honour too: the daemon writes records as it promotes
	// blocks while a backfill (txid_backfill.odin) writes older ones.
	offset: i64
	{
		sync.mutex_lock(&s.append_mu)
		defer sync.mutex_unlock(&s.append_mu)
		file_lock_exclusive(s.dat) or_return
		defer file_unlock(s.dat)
		offset = max(os.file_size(s.dat) or_return, TXID_HEADER_LEN)
		n := os.write_at(s.dat, buf, offset) or_return
		if n != total {
			return Corruption.Truncated
		}
	}
	n: int

	rec: [TXID_IDX_REC]byte
	put_u64le(rec[0:], u64(offset))
	put_u32le(rec[8:], u32(len(txids)))
	copy(rec[12:20], hash[0:8])
	put_u32le(rec[20:], txid_idx_crc(height, rec[:]))
	n = os.write_at(s.idx, rec[:], TXID_HEADER_LEN + i64(height) * TXID_IDX_REC) or_return
	if n != len(rec) {
		return Corruption.Truncated
	}
	return nil
}

// txid_store_sync makes everything written so far durable.
txid_store_sync :: proc(s: ^Txid_Store) -> (err: Error) {
	if s == nil || !s.writable {
		return nil
	}
	munin.file_sync_full(s.dat) or_return
	munin.file_sync_full(s.idx) or_return
	return nil
}

// txid_store_locate reads and checks the index record of a height. ok is
// false when the store has no record for this block: none written, one
// for another block at this height, or one that fails its checksum.
@(private = "file")
txid_store_locate :: proc(s: ^Txid_Store, height: u32, hash: ^[32]u8) -> (offset: i64, count: int, ok: bool) {
	if s == nil {
		return
	}
	rec: [TXID_IDX_REC]byte
	n, _ := os.read_at(s.idx, rec[:], TXID_HEADER_LEN + i64(height) * TXID_IDX_REC)
	if n != len(rec) {
		return // past the end: never written
	}
	c := get_u32le(rec[8:])
	if c == 0 {
		return // a hole: never written
	}
	if get_u32le(rec[20:]) != txid_idx_crc(height, rec[:]) {
		txid_store_complain(s, height, "index record")
		return
	}
	for i in 0 ..< 8 {
		if rec[12 + i] != hash[i] {
			return // written for a block that is not on this chain
		}
	}
	return i64(get_u64le(rec[0:])), int(c), true
}

@(private = "file")
txid_store_complain :: proc(s: ^Txid_Store, height: u32, what: string) {
	if sync.atomic_add(&s.complaints, 1) < 8 {
		log.errorf(
			"hugin: txid store: %s of height %d fails its checksum; reading the block instead. The store is damaged there (txids.dat / txids.idx)",
			what,
			height,
		)
	}
}

// txid_store_count: how many transactions the stored record of this
// block has; ok is false when it is not stored.
txid_store_count :: proc(s: ^Txid_Store, height: u32, hash: [32]u8) -> (count: int, ok: bool) {
	hash := hash
	_, count, ok = txid_store_locate(s, height, &hash)
	return
}

// txid_store_get returns the txid of transaction txnum of the block with
// this hash at this height. ok is false when the store cannot vouch for
// it; the caller reads the block.
txid_store_get :: proc(s: ^Txid_Store, height: u32, hash: [32]u8, txnum: u32) -> (txid: [32]u8, ok: bool) {
	hash := hash
	offset, count, found := txid_store_locate(s, height, &hash)
	if !found || int(txnum) >= count {
		return
	}
	g := int(txnum) / TXID_GROUP
	in_group := min(TXID_GROUP, count - g * TXID_GROUP)
	buf: [TXID_GROUP_BYTES]byte
	want := in_group * 32 + 4
	n, _ := os.read_at(s.dat, buf[:want], offset + i64(g) * TXID_GROUP_BYTES)
	if n != want {
		txid_store_complain(s, height, "a record that ends early")
		return
	}
	if get_u32le(buf[want - 4:]) != txid_group_crc(&hash, u32(g), buf[:want - 4]) {
		txid_store_complain(s, height, "a txid group")
		return
	}
	at := (int(txnum) - g * TXID_GROUP) * 32
	copy(txid[:], buf[at:at + 32])
	return txid, true
}

// txid_store_block fills out with every txid of the block, in order. out
// must have the length txid_store_count gave. ok is false when any part
// of the record does not check out.
txid_store_block :: proc(s: ^Txid_Store, height: u32, hash: [32]u8, out: [][32]u8) -> (ok: bool) {
	hash := hash
	offset, count, found := txid_store_locate(s, height, &hash)
	if !found || count != len(out) {
		return false
	}
	total := txid_record_len(count)
	buf := make([]byte, total, context.temp_allocator)
	n, _ := os.read_at(s.dat, buf, offset)
	if n != total {
		txid_store_complain(s, height, "a record that ends early")
		return false
	}
	at := 0
	for g := 0; g * TXID_GROUP < count; g += 1 {
		in_group := min(TXID_GROUP, count - g * TXID_GROUP)
		data := buf[at:at + in_group * 32]
		if get_u32le(buf[at + in_group * 32:]) != txid_group_crc(&hash, u32(g), data) {
			txid_store_complain(s, height, "a txid group")
			return false
		}
		for i in 0 ..< in_group {
			copy(out[g * TXID_GROUP + i][:], data[i * 32:i * 32 + 32])
		}
		at += in_group * 32 + 4
	}
	return true
}

// txid_store_proof builds the merkle proof of txid in the block with this
// hash at this height: its position and the branch from leaf to root. ok
// is false when the block is not stored, the txid is not in it, or what
// is stored does not hash to `root` (the header's merkle root) — in which
// case the caller works the proof out from the block.
txid_store_proof :: proc(
	s: ^Txid_Store,
	height: u32,
	hash: [32]u8,
	root: [32]u8,
	txid: [32]u8,
	allocator := context.allocator,
) -> (
	pos: u32,
	branch: [][32]u8,
	ok: bool,
) {
	hash, txid := hash, txid
	offset, count, found := txid_store_locate(s, height, &hash)
	if !found {
		return
	}
	total := txid_record_len(count)
	buf := make([]byte, total, context.temp_allocator)
	n, _ := os.read_at(s.dat, buf, offset)
	if n != total {
		txid_store_complain(s, height, "a record that ends early")
		return
	}
	groups := txid_groups(count)

	// Find the transaction. Nothing read here is trusted until the root
	// comes out right, so no checksum is needed on the way.
	p := -1
	search: for g in 0 ..< groups {
		base := g * TXID_GROUP_BYTES
		for i in 0 ..< min(TXID_GROUP, count - g * TXID_GROUP) {
			id := buf[base + i * 32:base + i * 32 + 32]
			if id[0] == txid[0] && id[31] == txid[31] && string(id) == string(txid[:]) {
				p = g * TXID_GROUP + i
				break search
			}
		}
	}
	if p < 0 {
		return
	}

	out := make([dynamic][32]u8, 0, 16, allocator)
	// The bottom of the tree, inside the transaction's group. Widths are
	// the whole block's, so the last node of an odd level pairs with
	// itself exactly where it does in the block's tree.
	g := p / TXID_GROUP
	level: [TXID_GROUP][32]u8
	in_level := min(TXID_GROUP, count - g * TXID_GROUP)
	for i in 0 ..< in_level {
		copy(level[i][:], buf[g * TXID_GROUP_BYTES + i * 32:])
	}
	width := count // of the whole level
	at := p
	local := p - g * TXID_GROUP
	for _ in 0 ..< 6 {
		if width == 1 {
			break
		}
		sib := local ~ 1
		if sib >= in_level {
			sib = local // the level's last node, paired with itself
		}
		append(&out, level[sib])
		for i in 0 ..< (in_level + 1) / 2 {
			level[i] = merkle_pair(&level[2 * i], &level[min(2 * i + 1, in_level - 1)])
		}
		in_level = (in_level + 1) / 2
		width = (width + 1) / 2
		at >>= 1
		local >>= 1
	}
	node := level[0]

	if groups > 1 {
		// The rest, over the stored nodes above the groups.
		mids_at := count * 32 + groups * 4
		mids := make([][32]u8, groups, context.temp_allocator)
		for &m, i in mids {
			copy(m[:], buf[mids_at + i * 32:])
		}
		if mids[g] != node {
			txid_store_complain(s, height, "a stored merkle node")
			delete(out)
			return 0, nil, false
		}
		w := groups
		for w > 1 {
			sib := at ~ 1
			if sib >= w {
				sib = at
			}
			append(&out, mids[sib])
			w = merkle_level_up(mids[:w])
			at >>= 1
		}
		node = mids[0]
	}
	if node != root {
		txid_store_complain(s, height, "the merkle root of a record")
		delete(out)
		return 0, nil, false
	}
	return u32(p), out[:], true
}
