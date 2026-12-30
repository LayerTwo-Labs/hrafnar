<p align="center">
  <img src="hrafnar_icon.png" alt="Hrafnar" width="200">
</p>

<h1 align="center">Hrafnar</h1>

A fast, standalone address indexer for Bitcoin and [eCash](#running-against-ecash) in
[Odin](https://odin-lang.org), named for
Odin's ravens (*hrafnar*), serving three interfaces from one binary: a **CLI**, an
**Electrum server** for wallets, and an **esplora-compatible HTTP API** for apps and
explorers. It builds its index by reading `blk*.dat` straight from a Bitcoin Core data
directory — no `txindex`, no RPC round-trips, no third-party dependencies — and answers
balance, history, UTXO, transaction, and spent-outpoint queries. Bitcoin Core's
JSON-RPC is used for exactly two optional things: tracking the mempool (so balances
include unconfirmed activity) and relaying broadcasts and fee estimates. Internally: **`hugin/`**
(*thought*) is the indexer, **`munin/`** (*memory*) is the embedded sorted-key storage
engine underneath.

Three design goals, in this order. **Correctness**: the index is trusted for balances,
so everything on disk is checksummed, every store is crash-safe, and nothing becomes
immutable until it is past the reorg horizon. **Sync speed**: a full index of the chain
in about an hour on a modern multicore machine with NVMe. **Serving performance**:
requests answered in tens of microseconds and a new block in front of every subscriber
within tens of milliseconds (see [Benchmarks](#benchmarks)). Speed never buys back
correctness.

## Building from source

The only requirement is the [Odin compiler](https://odin-lang.org/docs/install/),
**`dev-2026-12a`**, the current release, which is what releases and CI build with.
`dev-2026-11` also builds and passes the tests (checked on macOS arm64). Older releases
are not supported: `dev-2026-08` crashes while compiling this code on Linux, and
anything before it lacks the ARM CRC32C intrinsics and the temporary-allocator API the
code uses, so it fails to build rather than silently degrade. There is nothing else to
install — no package manager, no build system. The repository plus Odin's core library
are the entire dependency graph.

**macOS:**

```sh
brew install odin
odin version          # must report dev-2026-11 or newer
```

**Linux (amd64 or arm64)** — Odin ships official tarballs per release:

```sh
ODIN_VERSION=dev-2026-12a
ARCH=amd64                                  # or arm64
# The archive's name is usually odin-linux-$ARCH-$ODIN_VERSION.tar.gz, but not
# always (dev-2026-12a's ends in "-christmas"), so ask the release for it.
URL=$(curl -fsSL "https://api.github.com/repos/odin-lang/Odin/releases/tags/$ODIN_VERSION" |
  grep -o "https://[^\"]*odin-linux-$ARCH-[^\"]*\.tar\.gz")
curl -fsSL -o odin.tar.gz "$URL"
mkdir -p ~/odin && tar -xzf odin.tar.gz -C ~/odin

# The archive extracts to a directory named after the nightly date, not the
# tag, so resolve it rather than hardcoding it. Odin finds its core/ and base/
# collections relative to the binary, so add that directory to PATH.
export PATH="$(dirname "$(find ~/odin -name odin -type f | head -1)"):$PATH"
odin version
```

Add that `export PATH=...` line to your shell profile to make it stick.

**Then build hrafnar:**

```sh
git clone https://github.com/LayerTwo-Labs/hrafnar
cd hrafnar
mkdir -p bin                                        # odin will not create it
odin build cmd/hrafnar -o:speed -out:bin/hrafnar
./bin/hrafnar version
```

`mkdir -p bin` matters: Odin does not create the output directory and reports the
failure as `LLVM Error: No such file or directory`, which points nowhere near the
cause.

Run the suite if you want to confirm the build (a few seconds, no Bitcoin data
required — every test builds its own synthetic chain):

```sh
odin test tests/munin && odin test tests/hugin
```

For profiling or a debugger, keep the symbols:

```sh
odin build cmd/hrafnar -o:speed -debug -out:bin/hrafnar-debug
```

## Pre-built binaries

Every tagged release publishes a tarball for **linux-amd64**, **linux-arm64**, and
**macos-arm64**, each containing a single `hrafnar` binary — no interpreter, no shared libraries
beyond the system libc — plus this README, the licence, and the example config.

Grab one from the [latest release](../../releases/latest), or with the GitHub CLI:

```sh
gh release download --repo LayerTwo-Labs/hrafnar --pattern '*linux-amd64.tar.gz'
tar -xzf hrafnar-*-linux-amd64.tar.gz
cd hrafnar-*-linux-amd64
./hrafnar version
```

CPU features are detected at runtime — SHA-256 extensions, hardware CRC32C, SIMD —
so one binary per platform runs correctly on every CPU of that architecture and
still uses the fast paths where they exist.

## Install system-wide

Whichever way you got the binary — `bin/hrafnar` from a source build, or `./hrafnar`
from a release tarball — put it on `PATH`:

```sh
sudo install -m 755 bin/hrafnar /usr/local/bin/hrafnar     # source build
sudo install -m 755 ./hrafnar   /usr/local/bin/hrafnar     # release tarball
```

Then `hrafnar daemon` / `hrafnar balance …` work from anywhere. The config is found
automatically at `~/.hrafnar/hrafnar.config`; for a system-wide one, put it at
`/etc/hrafnar.config` and pass `--config /etc/hrafnar.config`:

```sh
sudo cp hrafnar.config.example /etc/hrafnar.config
sudo $EDITOR /etc/hrafnar.config          # set datadir and index
```

## Quick start

> **Wait until Bitcoin Core is fully synced before you start.** hrafnar indexes the
> blocks that are on disk, and it has no way to know the network's real tip — so
> against a node that is still catching up it will happily build an index of a
> partial chain and then answer with *incomplete* balances and histories. Those look
> like real answers, which is worse than an error. Check first:
>
> ```sh
> bitcoin-cli getblockchaininfo | grep -E 'blocks|headers|initialblockdownload'
> ```
>
> Start hrafnar once `initialblockdownload` is `false` and `blocks` has caught up to
> `headers`. The same applies to a node restored from an **assumeutxo** snapshot: it
> serves the tip immediately but backfills historical blocks in the background, so
> `blk*.dat` stays incomplete until that finishes.
>
> Nothing is lost if you jump the gun — the daemon keeps following the chain and will
> converge — but you will have spent the bulk build on a partial chain and served
> wrong numbers in the meantime.

Commands below assume `hrafnar` is on your `PATH`. If you have not installed it,
run it in place instead — `./bin/hrafnar` from a source build, `./hrafnar` from a
release tarball.

```sh
# 1. Point hrafnar at your node's blocks and pick an index location.
#    This path is searched automatically, so no --config flag is ever needed.
mkdir -p ~/.hrafnar
cat > ~/.hrafnar/hrafnar.config <<EOF
[hugin]
datadir = /home/you/.bitcoin/blocks
index   = /home/you/.hrafnar/mainnet
EOF

# 2. Run it
hrafnar daemon
```

That's the whole setup. On a fresh index directory the daemon **runs the initial bulk
build itself** (an hour-ish for the full chain — progress lines throughout), then starts
serving queries and follows the chain, picking up new blocks within its poll interval.

## The daemon

```sh
hrafnar daemon               # detaches, returns your prompt, runs until stopped
hrafnar stop                 # stops it (via <index>/hrafnar.pid)
hrafnar logs                 # follow the daemon log, colorized (Ctrl-C to exit)
hrafnar daemon --foreground  # stay attached instead (systemd, or watching live)
hrafnar daemon --poll 10     # catch-up every 10s (default 30 — no flag needed)
```

The daemon runs indefinitely and keeps balances as fresh as the chain: it watches the
newest blk file (one stat per second), so a new block is indexed within a second or two
of bitcoind writing it — the poll interval is only a fallback safety net. Indexing and
mempool syncing happen on their own threads, so neither interrupts serving. Stop it
with `hrafnar stop` from any shell, `kill <pid>`, or `Ctrl-C` if attached — all
safe at any moment, including mid-build: every store is crash-safe.

Everything is logged to `<index>/hrafnar.log` in both modes — plain text, clean for
vi/grep. `hrafnar logs` tails it with colorized level tags (a built-in `tail -f`);
detached, the log is the only output. On startup a log past 50 MB rotates
to `hrafnar.log.1`, so the pair stays bounded. For a daemon that runs for months without
a restart, classic logrotate works too — use `copytruncate` so the open file handle
stays valid:

```
# /etc/logrotate.d/hrafnar
/home/you/.hrafnar/mainnet/hrafnar.log {
    size 50M
    rotate 2
    copytruncate
    compress
    missingok
}
```

Crashes go to `<index>/hrafnar.err` — that file holds *only* a dying process's output,
so if it is non-empty, something died and its last words are in there. Normal operation
never writes to it.

Queries are served on a Unix socket at `<index>/hrafnar.sock`. One daemon per index —
a second invocation refuses and exits, even while the initial build is still running.

On each new block the daemon rescans the tail of the blk files (incremental — seconds), indexes
new blocks into the recent tier, unwinds shallow reorgs automatically, and promotes
blocks aging past the horizon into the immutable main body. A reorg deeper than the
horizon (default 100 blocks) makes it refuse loudly rather than ever serve a wrong
balance.

While the initial bulk build runs, queries answer with its progress instead
of hanging — `hrafnar tip` will say e.g. `index building: phase 2: 1042/4096
buckets`. The Electrum and esplora ports open only once the index is complete.

## Run as a systemd service

Use `--foreground` under systemd — the service manager does the daemonizing:

```ini
# /etc/systemd/system/hrafnar.service
[Unit]
Description=Hrafnar Bitcoin indexer, Electrum and esplora server
After=network.target bitcoind.service
Wants=bitcoind.service

[Service]
Type=simple
User=you
ExecStart=/usr/local/bin/hrafnar daemon --foreground --config /etc/hrafnar.config
Restart=on-failure
RestartSec=30
# One descriptor per open run file, and an index has at least one run per
# bucket (4096 by default, x3 keyspaces). The usual 1024 is far too low.
LimitNOFILE=1048576
# The initial bulk build runs inside the service on first start; watch it
# with: journalctl -u hrafnar -f   (or tail the hrafnar.log in the index dir)

[Install]
WantedBy=multi-user.target
```

```sh
sudo systemctl daemon-reload
sudo systemctl enable --now hrafnar
journalctl -u hrafnar -f
```

One caveat: if the daemon ever exits with a too-deep-reorg error (deliberately fatal —
the index must be rebuilt), `Restart=on-failure` will retry and fail every 30s until you
intervene; the journal will say exactly why.

## Query

Works while the daemon runs (served over its socket) or with no daemon at all (opens the
index directly) — same output either way.

```sh
hrafnar balance  bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4
hrafnar balance  1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa          # base58 too
hrafnar balance  <64-hex-char scripthash>                    # or raw scripthash

hrafnar history  <address> [--from 800000] [--limit 50]  # txid, direction, amount
                                 # a page ends on a block boundary (so it may run a
                                 # little past --limit); next page: --from <last height + 1>
hrafnar utxos    <address>       # unspent outputs + total
hrafnar tx       <txid>          # height, size
hrafnar tx       <txid> --raw    # full transaction hex
hrafnar outpoint <txid>:<vout>   # spent by whom, or unspent
hrafnar header   <height>        # hash, prev, merkle, bits, raw hex
hrafnar merkle   <txid>          # merkle inclusion proof (height, pos, branch)
hrafnar feehist                  # mempool fee histogram (needs the daemon)
hrafnar tip                      # the index's current tip height + hash
```

Every query takes `--json` for machine-readable output (same data, one JSON object) —
handy for scripts and `jq`.

Addresses cover P2PKH, P2SH, P2WPKH, P2WSH, and P2TR. Balances and amounts come straight
from the index (no verification round-trips); raw transactions are served from the
mmapped `blk*.dat` files. Queries include blocks inside the reorg horizon.

**Unconfirmed transactions:** the daemon tracks bitcoind's mempool over JSON-RPC
(cookie-authenticated automatically, or set `rpc_user`/`rpc_pass`; see Configuration).
When an address has pending activity, `balance` shows confirmed / pending / total lines,
`history` appends `mempool` entries, and `utxos` flags outputs with a pending spend.
Mempool data is served by the daemon; without one running, queries show confirmed data
only.

## Electrum server

**On by default**: the daemon speaks Electrum protocol 1.4 on `127.0.0.1:50001` —
point Sparrow, Electrum, or a BDK application at it (choose "no SSL"/tcp). Change
the address with `electrum_bind` in `hrafnar.config` (bind `0.0.0.0:50001` to serve
beyond localhost), or turn it off with `electrum = off`. Supported:
balances, history, UTXOs, transactions, merkle proofs, fee histogram, fee
estimation and broadcast (the last two via bitcoind's RPC), and live push
notifications: subscribed wallets are told about new blocks and address
activity (confirmed and mempool) within seconds, no polling needed.

Requests from different clients run concurrently on a worker pool — one
client's slow query never blocks another's — and scripthash queries on
extremely deep addresses (exchange-scale, beyond `electrum_max_history`,
default 5000 rows) are refused cheaply to keep the server responsive for
everyone. On the default exact index balance queries are never capped. A
compact index has to check every row against its block before it can count
it, so there a balance is bounded like the history: refused past the limit,
never summed over part of the rows.

hrafnar itself never speaks TLS. Wallets that allow plain `tcp://` (BDK
apps, Sparrow, Electrum) connect directly. Wallets that require SSL
(e.g. Bitkey) need a TLS front: stunnel or nginx's stream module
terminating TLS on 50002 and forwarding to 127.0.0.1:50001 — keep
`electrum_bind` on 127.0.0.1 in that setup.

## Esplora HTTP API

Enable in `hrafnar.config` for a Blockstream-esplora-compatible REST API — the
one `bdk_esplora` clients and explorer frontends speak:

```ini
esplora = on
esplora_bind = 127.0.0.1:3000
```

`GET /address/<addr>`, `/address/<addr>/txs` (paginated, 25 per page),
`/tx/<txid>` (fully decoded, input prevouts and fee resolved), `/tx/<txid>/outspends`,
`/block/<hash>/txs`, `/blocks`, `/mempool`, `/fee-estimates`, `POST /tx` broadcast, and
the rest of the core esplora surface. Values are integer satoshis; CORS is open, so
browser apps can call it directly. All of it is served from the same index — no extra
disk — with requests from different clients running concurrently on the worker pool.
Pagination bounds every request, so even exchange-scale addresses serve page by page.

`POST /tx` broadcasts a raw transaction through bitcoind and relays its *actual*
rejection reason on failure (fee too low, missing inputs, and so on) rather than a
generic error.

Same TLS stance as the Electrum port: front with nginx to expose it publicly (its
response cache is a natural fit for explorer traffic).

Unlike the Electrum server, the esplora API is **off by default** — turn it on when you
want it.

## When something goes wrong

**`Index_Locked`.** Another hrafnar process is already writing to this index. Exactly one
writer is allowed at a time — the daemon, or a one-shot `index` / `catchup` — because two
of them delete each other's uncommitted files. Stop the daemon before running `catchup`
by hand or from cron. Query commands (`balance`, `history`, `tx`, …) never take the lock
and never modify the index, so they are always safe beside a running daemon; so is
`backfill-txids`, which writes only the stored transaction ids.

**`hrafnar index` refuses with `Bad_Config` and "an index already exists".** A bulk build
only starts in an empty index directory; it will not overwrite one. Use `catchup` (or the
daemon) to bring an existing index up to date, or delete the directory to rebuild.

**`Bad_Merkle_Root`.** A block's transactions do not hash to the merkle root in its
header: the block data on disk is damaged, or was read while the node was still writing
it. Nothing from that block is indexed. The daemon retries on its next cycle and logs at
error level if it keeps failing; a block that fails every time means the node's blk files
need repair (`-reindex`).

**"finishing an interrupted promotion" / "the recent tier ends at height N but the
checkpoint is at M".** hrafnar was stopped or lost power at an awkward moment, or
`recent.log` was damaged. Both are repaired automatically at the next catch-up — the first
by completing the half-written step, the second by re-indexing the missing blocks from the
node's block files. Until then query commands refuse to answer rather than answer from a
half-updated index.

**Memory climbing over days, or the daemon dying with no error at all.** Check the run
count in the refresh line — `index refreshed, tip N (M history runs, rss X MB)`. Every
index reopen parses the whole manifest and allocates a record per run, so a run count in
the tens of thousands makes each reopen progressively more expensive. Runs accumulate
when compaction cannot keep up; the sweep is time-boxed and runs every cycle, so this
should stay bounded. If it does not, `hrafnar catchup` from cron with the daemon stopped
lets a sweep run uninterrupted.

**`EMFILE`, or "mempool sync failing (is bitcoind's RPC reachable?)" that starts only
after a while.** Too many open files. Munin keeps one descriptor per open run file, and
an index has at least one run per bucket — 12,288 at the defaults, before sockets and
blk files. Against a soft limit of 1024, catch-up exhausts descriptors, the index cannot
be reopened, and even the bitcoind RPC socket fails to open, which is why it can look
like a credentials problem. hrafnar raises its own soft limit to the hard limit at
startup and warns when what it ends up with is still low, but the hard limit is yours to
set:

```sh
ulimit -n 1048576                      # this shell
# systemd: LimitNOFILE=1048576 in the unit (see above)
# permanent: /etc/security/limits.conf
#   youruser soft nofile 1048576
#   youruser hard nofile 1048576
```

A cookie or credentials problem fails from the *first* RPC call. If the mempool synced
successfully and only then began failing, it is descriptors, not auth.

**Balances or histories look too low, or the tip is behind the network.** Almost always
this means hrafnar was pointed at a node that was not fully synced — it indexes the
blocks on disk and cannot tell how many are missing. Compare the two tips:

```sh
hrafnar tip                                        # what hrafnar has indexed
bitcoin-cli getblockchaininfo | grep -E 'blocks|headers|initialblockdownload'
```

If Core is still catching up, let it finish; the daemon will follow along and converge
on its own. If Core is fully synced and hrafnar is still behind by more than a block or
two, that is a real problem — check the log. A node restored from an **assumeutxo**
snapshot behaves the same way: it reports the tip immediately while backfilling
historical blocks in the background, so the index is incomplete until that finishes.

The daemon writes two files, and which one has content tells you what happened:

| symptom | what it means | where to look |
|---|---|---|
| `hrafnar.err` has a stack trace | the process **panicked** | the trace names the file and line |
| `hrafnar.err` is **empty** and the daemon is gone | it was **killed**, not crashed — it never got to write anything | `dmesg`, below |
| log ends mid-operation, no shutdown line | same: killed | `dmesg`, below |
| log ends with `daemon shutting down` | clean stop | nothing wrong |

On the next start, hrafnar detects an unclean exit itself and says so:

```
WARN hrafnar: the previous run (pid 1187461, started) did not shut down cleanly —
     it was killed, not stopped. If memory is the suspect, check:
     dmesg -T | grep -i 'killed process'
```

**Was it the OOM killer?** It cannot leave a note in our logs — `SIGKILL` cannot be
caught — so the kernel's log is the only record:

```sh
sudo dmesg -T | grep -iE "out of memory|killed process"
sudo journalctl -k --since "3 days ago" | grep -i "killed process"
```

A hit looks like `Out of memory: Killed process 1187461 (hrafnar) … anon-rss:24469912kB`,
and that `anon-rss` figure is how much it was using when it died. Catch-up progress
lines carry the live figure (`rss 412 MB`) so growth is visible before it becomes fatal.

**Other things worth checking:**

```sh
hrafnar tip                                   # is the index current, and serving?
bitcoin-cli getmempoolinfo                    # our mempool count should match "size"
grep -E "phase|complete" <index>/hrafnar.log  # build progress and timings
grep -iE "warn|error" <index>/hrafnar.log     # everything the daemon complained about
df -h <index>                                 # a full disk mid-build looks like a hang
```

**Interpreting common messages:**

- `catch-up failed (will retry)` — transient; it retries next cycle. Persistent means
  the datadir moved or the node is gone.
- `mempool sync failing (is bitcoind's RPC reachable?)` — the node is down, busy, or the
  cookie rotated. Confirmed data keeps serving throughout.
- `reorg to height N is below the immutable main body` — **fatal by design**. Rebuild.
- `history too large` — an address exceeded `electrum_max_history`; raise it if you
  meant to query it.
- `index building: phase 2: …` from a query — the initial build is still running.

**Rebuilding.** There is no resume: interrupting a bulk build means it restarts from
phase 0 next time. Interrupting is always *safe* (every store is crash-safe), just not
cheap. Delete the index directory and start the daemon to rebuild from scratch.

## Load testing

`contrib/loadtest.ts` drives both protocols concurrently with a mix of legitimate and
deliberately hostile traffic — malformed JSON, bad hex, unknown routes, absurd
parameters, binary garbage, invalid broadcasts — then health-checks the daemon and exits
non-zero if anything degraded:

```sh
bun contrib/loadtest.ts --host 127.0.0.1 --seconds 60 --clients 32
bun contrib/loadtest.ts --host 127.0.0.1 --seconds 60 --clients 16 --wallets 8
bun contrib/loadtest.ts --host 127.0.0.1 --seconds 60 --clients 32 --whales
```

`--wallets N` is the interesting one: it simulates N BDK wallet syncs on both protocols
— handshake, tip subscribe, a batched gap-limit history scan, a batched fetch of every
discovered transaction, then UTXOs — and reports whole-sync latency, the number a user
actually feels. A wallet sync that errors anywhere fails the run.

`--whales` adds deep-address queries (exchange-scale histories), the most expensive
thing the server can be asked to do. Run it from the same machine for true throughput
numbers; from elsewhere, latency is dominated by the network round trip.

Reading the output: if throughput stays flat while latency rises in proportion to the
client count, the query worker pool is saturated — raise `query_workers`. If both stay
put as clients climb, you have headroom.

## Benchmarks

Measured against [hematite](https://github.com/Psycarlo/hematite) and
[Blockstream's electrs](https://github.com/Blockstream/electrs) (`ef44179`), two Esplora
and Electrum servers with the same job, following the method hematite's README
describes: a regtest chain of 1,500 blocks holding 2.9 million transactions, every
server reading the same node's files on the same machine, one at a time.

Read these as a comparison on one machine on one day, not as absolute figures. The
machine is a 10-core Apple M1 Max laptop running macOS; nothing here was run on Linux.
The load generator is ours (one blocking thread per connection; it and everything else
needed to repeat this are in [`contrib/regtest-bench`](contrib/regtest-bench)) and
shares the machine with the server, so the rows near 140,000 requests/second show the ceiling of that
arrangement rather than of any server. Runs vary by several percent — a difference
under 10% is noise — and the block-arrival figures vary by more. hematite and
electrs were run with their defaults. hrafnar was run with an exact index and its
defaults (here 4 I/O threads and 5 query workers) except one: `electrum_max_history = 0`,
which lifts its limit on listings for addresses with more than 5,000 history rows.
hrafnar's request rows were measured again after its latest changes, a few hours after
the other two's.

**Building the index:**

| | hrafnar | hrafnar, compact | hematite | electrs |
|---|---:|---:|---:|---:|
| wall time | 0.97 s | 0.92 s | 0.96 s | 52.9 s |
| CPU time | 5.1 s | 4.7 s | 4.5 s | 85 s |
| peak memory | 1,464 MB | 1,518 MB | 870 MB | 5,343 MB |
| index on disk | 674 MB | 383 MB | 638 MB | 1,618 MB |

hrafnar's figure is the `index` command; the others' is the time from start until the
server answers with the tip. hrafnar and hematite are medians of 3 runs, electrs one run.
90 MB of each hrafnar index is the stored transaction ids (`txids = off` leaves them
out); writing them does not change the build time.

**Requests per second**, 32 connections, caches warm, median of five one-second runs:

| request | hrafnar | hematite | electrs |
|---|---:|---:|---:|
| REST transaction | 139,600 | 135,500 | 128,100 |
| REST merkle proof | 139,600 | 16,600 | 6,400 |
| REST address | 139,200 | 140,400 | 132,300 |
| REST address transactions | 121,900 | 98,100 | 57,200 |
| REST address UTXOs | 138,900 | 138,500 | 132,900 |
| REST busy address (28,745 history entries) | 140,100 | 142,100 | 132,900 |
| REST busy address, transactions page | 51,900 | 20,900 | 23,100 |
| REST busy address, UTXOs (7 MB response) | 679 | refused ¹ | refused ¹ |
| REST block transactions page | 75,300 | 50,700 | 20,800 |
| REST tip height | 140,400 | 145,500 | 140,700 |
| Electrum transaction | 139,300 | 140,600 | 111,800 |
| Electrum merkle proof | 139,300 | 16,900 | 6,300 |
| Electrum balance | 141,700 | 145,400 | 109,700 |
| Electrum history | 135,400 | 141,700 | 107,600 |
| Electrum history, ~290 entries | 74,600 | 78,400 | 27,200 |
| Electrum unspent, ~290 entries | 68,600 | 38,900 | 17,100 |
| Electrum balance, busy script | 140,300 | 144,600 | 111,200 |

¹ hematite and electrs refuse address listings above 500 entries by default. hrafnar's
default limit is 5,000 history rows and would refuse this one too; it was lifted for
the run, so the row shows what serving all 28,745 outputs costs. The other busy-address
rows are not affected by any of the three limits.

hematite's and electrs's transaction pages are about 15% larger than hrafnar's for the
same transactions, so those rows are not byte for byte the same work.

The merkle-proof rows differ most because hrafnar keeps a block's txids and the upper
levels of its merkle tree in memory once the block has been asked about twice, checked
against the header's merkle root when built; a proof is then a lookup and a few
hashes. Those rows are that case: 2,000 transactions asked about over and over. The
first proof for a block comes from the txids and merkle nodes stored on disk instead,
without reading the block, and takes about 60 µs here against hematite's 300 µs for
any proof, first or not. (Before the txids were stored it took 780 µs: the whole block
had to be read and hashed.) The answers are the
same: the 2,000 proofs of the request set, fetched from all three servers over both
REST and Electrum, were identical in height, position and branch, and each folds to
the merkle root Bitcoin Core reports for its block.

**Time per request, one connection** — median / 99th percentile, from the request
leaving the client to the last byte of the response arriving. With nothing else in the
queue this is what a single request costs:

| request | hrafnar | hematite | electrs |
|---|---:|---:|---:|
| REST transaction | 24 µs / 48 µs | 29 µs / 45 µs | 43 µs / 62 µs |
| REST merkle proof | 26 µs / 50 µs | 287 µs / 308 µs | 1.4 ms / 1.5 ms |
| REST address | 26 µs / 52 µs | 24 µs / 37 µs | 34 µs / 50 µs |
| REST address transactions | 39 µs / 67 µs | 45 µs / 80 µs | 112 µs / 218 µs |
| REST address UTXOs | 27 µs / 51 µs | 26 µs / 40 µs | 36 µs / 52 µs |
| REST busy address (28,745 history entries) | 24 µs / 49 µs | 23 µs / 36 µs | 32 µs / 47 µs |
| REST busy address, transactions page | 60 µs / 87 µs | 106 µs / 126 µs | 361 µs / 389 µs |
| REST busy address, UTXOs (7 MB response) | 10.3 ms / 10.6 ms | refused | refused |
| REST block transactions page | 66 µs / 97 µs | 80 µs / 100 µs | 441 µs / 516 µs |
| REST tip height | 22 µs / 50 µs | 22 µs / 34 µs | 23 µs / 36 µs |
| Electrum transaction | 22 µs / 47 µs | 25 µs / 39 µs | 28 µs / 45 µs |
| Electrum merkle proof | 27 µs / 53 µs | 289 µs / 317 µs | 1.4 ms / 1.4 ms |
| Electrum balance | 24 µs / 47 µs | 22 µs / 35 µs | 33 µs / 49 µs |
| Electrum history | 25 µs / 49 µs | 23 µs / 36 µs | 35 µs / 50 µs |
| Electrum history, ~290 entries | 55 µs / 80 µs | 58 µs / 77 µs | 287 µs / 327 µs |
| Electrum unspent, ~290 entries | 68 µs / 98 µs | 104 µs / 124 µs | 339 µs / 386 µs |
| Electrum balance, busy script | 23 µs / 50 µs | 22 µs / 34 µs | 29 µs / 50 µs |

hrafnar answers a request on the thread that read it when that thread has nothing
else waiting and no worker is busy, and hands anything but the simplest to a worker
otherwise. A lone request therefore skips the two thread wake-ups a hand-over costs.

<details>
<summary>Time per request at 32 connections</summary>

<br />

Median / 99th percentile in the same runs as the requests-per-second table. With 32
requests always in flight the median is mostly queueing — 32 divided by the rate — so
the 99th percentile is the figure that says something the table above does not.

| request | hrafnar | hematite | electrs |
|---|---:|---:|---:|
| REST transaction | 226 µs / 312 µs | 234 µs / 305 µs | 246 µs / 453 µs |
| REST merkle proof | 226 µs / 312 µs | 994 µs / 6.3 ms | 4.8 ms / 9.4 ms |
| REST address | 228 µs / 310 µs | 225 µs / 303 µs | 237 µs / 376 µs |
| REST address transactions | 252 µs / 652 µs | 300 µs / 785 µs | 551 µs / 1.1 ms |
| REST address UTXOs | 227 µs / 334 µs | 228 µs / 300 µs | 236 µs / 392 µs |
| REST busy address (28,745 history entries) | 226 µs / 310 µs | 222 µs / 296 µs | 237 µs / 368 µs |
| REST busy address, transactions page | 580 µs / 1.3 ms | 959 µs / 5.0 ms | 1.4 ms / 2.5 ms |
| REST busy address, UTXOs (7 MB response) | 47.0 ms / 53.1 ms | refused | refused |
| REST block transactions page | 396 µs / 849 µs | 670 µs / 1.6 ms | 1.5 ms / 2.9 ms |
| REST tip height | 226 µs / 299 µs | 216 µs / 296 µs | 224 µs / 321 µs |
| Electrum transaction | 228 µs / 291 µs | 225 µs / 298 µs | 284 µs / 348 µs |
| Electrum merkle proof | 227 µs / 307 µs | 1.6 ms / 6.6 ms | 2.0 ms / 127.7 ms |
| Electrum balance | 224 µs / 299 µs | 217 µs / 296 µs | 290 µs / 359 µs |
| Electrum history | 235 µs / 301 µs | 223 µs / 300 µs | 295 µs / 364 µs |
| Electrum history, ~290 entries | 424 µs / 720 µs | 404 µs / 952 µs | 368 µs / 3.0 ms |
| Electrum unspent, ~290 entries | 465 µs / 756 µs | 838 µs / 3.4 ms | 478 µs / 50.2 ms |
| Electrum balance, busy script | 226 µs / 290 µs | 218 µs / 297 µs | 285 µs / 353 µs |

</details>

**A new block**, mined empty on top of that chain:

| | hrafnar | hematite | electrs |
|---|---:|---:|---:|
| reaches one Electrum subscriber | 10 ms | 25 ms | 4.6 s |
| reaches all of 1,800 clients (each subscribed to headers and 20 scripts) | 40 ms | 47 ms | 3.5 s |
| 1,800 clients connected and subscribed | 0.36 s | 0.26 s | 0.27 s |
| daemon memory after the request run | 947 MB | 1,478 MB | 477 MB |
| daemon memory with the 1,800 clients | 964 MB | 1,009 MB | 926 MB |

Medians of 12 blocks for one subscriber and of 3 for the 1,800. Across the day's runs
the 1,800-client figure moved between 20 and 65 ms for both hrafnar and hematite, so
treat those two as level. electrs learns of blocks by polling its node every few
seconds, which is what its figure shows.

**What the benchmark does not cover.** A regtest chain of 1,500 blocks says nothing
about a chain of 900,000, and one that fits in memory says nothing about a cold disk.
One number that does reach further: on a synthetic chain with 900,000 headers, hrafnar's
catch-up cycle for one new block takes about 0.12 s, of which about 65 ms is before the
block is served. Compact indexes are not in the tables. Their transaction and merkle
requests run at the speeds above. An address's history has to be verified against the
chain the first time it is asked for, which is slow (about 10 ms for a 290-entry
history, 100 ms for the 28,745-entry one); the verified history is then remembered, and
repeat requests run at 115,000-120,000 requests/second for a small address, about
100,000 for a 290-entry history or unspent list, and 30,000 for the busy address's
balance. Every answer in the request sets was compared with the exact index's: all
identical. For
serving figures on mainnet, see [Status](#status).

## Configuration

`hrafnar.config` (INI style) is searched at `--config PATH`, then `./hrafnar.config`,
then `~/.hrafnar/hrafnar.config`; command-line flags override the file. Annotated
example: [`hrafnar.config.example`](hrafnar.config.example).

```ini
[hugin]
datadir = /home/you/.bitcoin/blocks   ; where to find nodes .dat files
index   = /home/you/.hrafnar/mainnet  ; where to store hrafnars index files
network = mainnet                     ; mainnet|testnet3|signet|regtest|ecash|ecash-signet|ecash-regtest
;work = /mnt/scratch/work             ; build scratch on another disk (see Disk space)
;workers = 12                         ; build threads (default: core count)
;bucket_bits = 12                     ; keyspace partitions (default: by chain size, at most 4096)
;horizon = 100                        ; reorg horizon in blocks
;promote_batch = 150                  ; blocks past the horizon before they are moved to the main index
;memory_budget = 16000                ; MB the bulk build may use (default: 2/3 of available memory)
;magic = eca5b114                     ; network magic override, for eCash test networks only
;compact = on                         ; ~3x smaller index, slow first query per address
;txids = off                          ; do not store transaction ids (saves 32 bytes per transaction)
;rpc = 127.0.0.1:8332                 ; bitcoind RPC for mempool tracking
;rpc_cookie = ~/.bitcoin/.cookie      ; default: derived from datadir
;rpc_user = u                         ; alternative to the cookie
;rpc_pass = p
;mempool = on                         ; off to disable unconfirmed tracking
;electrum = off                       ; Electrum serving is ON by default; off disables
;electrum_bind = 127.0.0.1:50001
;electrum_banner = my hrafnar server
;electrum_max_history = 5000          ; refuse listings for scripts with more rows (on a compact
                                     ; index: balances and paged listings too); 0 = no limit
;esplora = on                         ; esplora-compatible HTTP API (default off)
;esplora_bind = 127.0.0.1:3000
;query_workers = 8                    ; query threads (default: half the cores, min 4)
;io_threads = 4                       ; threads reading requests and writing responses (default: half the cores less one, 1..4)
;max_connections = 5000               ; Electrum and Esplora clients together
;cache_mb = 256                       ; block cache per database handle, MiB (see hrafnar.config.example)
```

**Memory:** the build sizes its thread pools from available memory, not the core count.
A phase-3 worker holds one bucket plus an equal-sized sort buffer, so peak use is
`workers x 2 x bucket size` — hrafnar knows the bucket sizes before the phase starts and
caps concurrency to fit, logging what it chose and why. The estimate only ever lowers
the worker count — at worst it runs single-threaded and warns; it never refuses to
build. `memory_budget` (MB) overrides the default of two thirds of `MemAvailable`;
cgroup limits are honoured.
Worth knowing: a large `dbcache` in bitcoind is memory the build cannot have.

**Stored transaction ids** (on by default; `txids = off` to leave them out): every
block's txids are kept in `txids.dat`, 32 bytes per transaction — about 15% on top of
an exact index in the regtest benchmark, and by arithmetic around 40 GB for Bitcoin
mainnet's 1.2 billion transactions (not yet measured there). With them, a merkle proof
or a history lookup for a block that is not in memory costs tens of microseconds and
reads no block; without them it reads the block and, for a proof, hashes all of it.
An index built before this existed keeps working as it is: blocks indexed from then on
are stored and older ones are read as before, until `hrafnar backfill-txids` stores
them (below). Every
record is checksummed and tied to its block's hash, and a proof built from it is
compared with the header's merkle root, so a damaged store is noticed, reported, and
bypassed rather than believed.

**Disk space:** the initial build spills sort scratch — up to ~0.75x the datadir size at
peak, freed as the build progresses — and the final index is ~0.7x the datadir. Budget
**~1.5x your datadir** free on one volume, or point `work` at a second disk to split it.
The build logs an estimate up front. Bitcoin Core v28+ XOR-obfuscated datadirs are
handled transparently.

**Compact mode** (`compact = on`, chosen at build time): stores 8-byte key prefixes and
verifies every query against the actual chain data, electrs-style. The index shrinks to
roughly 0.3x the datadir (~210 GB for mainnet, vs ~495 exact); build scratch is
unchanged. The first query for an address pays for reading its transactions out of the
blocks — milliseconds for a few hundred history entries, longer for deep addresses —
after which the daemon remembers the verified history (up to 128 MB of them) and only
verifies what new blocks add. On a full chain that first query is slow for a busy
address: measured on eCash mainnet, 14 to 45 seconds for addresses with a few thousand
rows. It occupies one query worker for that long; the verification is done without the
lock other requests need. Addresses
past `electrum_max_history` rows are refused on a compact index for every kind of
address query, balances included, because each would cost the whole history. The
default exact index answers a balance for any address and is the right choice unless
disk is tight.

**One-shot commands:** `hrafnar index` runs just the bulk build (no serving);
`hrafnar catchup` runs one catch-up cycle — useful from cron instead of a daemon.

`hrafnar backfill-txids` stores the transaction ids of every block that has none on
disk yet: an index built before they were stored, or while `txids = off`. It reads and
hashes each such block once, checks it against its header's merkle root, and writes
its record. It takes no writer lock and can run while the daemon serves — `--workers N`
limits how many cores it takes from it. It can be interrupted and run again; it only
does what is missing. A daemon that was started when the index had no stored ids at
all begins using them at the next block.

## Running against eCash

[`ecash-com/bitcoin`](https://github.com/ecash-com/bitcoin) is a Bitcoin Core fork
(the ECX full node). eCash shares Bitcoin's chain up to height **973,728** and forks
there. It keeps Bitcoin's address formats and script rules, so hrafnar indexes it with
no special handling — but the node writes its own network magic (`eca5dcb7`) and
**every port is shifted +200 from Bitcoin's** (RPC 8532, P2P 8533), so `network` has
to be set. The node's data directory is `~/.ecash` (`~/Library/Application
Support/eCash` on macOS) and its config file is `ecash.conf`.

```ini
[hugin]
datadir  = /home/you/.ecash/blocks       ; the node's blocks/ directory
index    = /home/you/.hrafnar/ecash
network  = ecash                         ; magic ec a5 dc b7, ECX units

; Mempool: the RPC port defaults to 8532 for this network, and the auth cookie is
; found automatically at <datadir>/../.cookie — so neither usually needs setting.
;rpc        = 127.0.0.1:8532
;rpc_cookie = /home/you/.ecash/.cookie   ; the .cookie FILE, not its directory

; Serve wallets and apps
electrum      = on
electrum_bind = 0.0.0.0:50001
esplora       = on
esplora_bind  = 0.0.0.0:3000
```

Bind to `127.0.0.1` instead if you are not exposing the ports, and put stunnel or nginx
in front if you are — there is no TLS in-process (see [Electrum server](#electrum-server)).

**Index from a complete chain.** The bulk build walks headers back to genesis, so a
node that is still backfilling history — ECX ships an assumeutxo snapshot at height
965,000, and a node started from it downloads the blocks below that in the background —
has an unconnectable tip and hrafnar will index only what is contiguous from genesis.
Wait for `getchainstates` to report a single fully validated chainstate before running
`hrafnar index`.

**What the fork changes, and why none of it reaches the index.** The difficulty resets
at the fork block, retargets every 288 blocks, and from height **987,840** adjusts on
every block (ASERT, aserti3-2d); hrafnar selects the chain by cumulative work, summed
from each header's own nBits, and never checks nBits against a schedule. Coinbases from
that same height need 4,032 confirmations to spend instead of 100; hrafnar reports
balances and UTXOs without a maturity check, so wallets must apply that rule themselves.
Replay protection makes
`nLockTime = 499999998` always-final; it is just a field to hrafnar. A fixed set of
"repurpose" transactions skip script checks in the node; they are ordinary transactions
in ordinary blocks and index like any other. `OP_DRIVECHAIN` is covered below.

**Run node 1.4.0 or newer before height 987,840.** ASERT shipped in 1.3.0 and the longer
coinbase maturity in 1.4.0; an older node can follow a chain the network rejects.
hrafnar does not validate blocks and does not ask the node which ones it rejected: it
follows the most-work chain in the `blk*.dat` files, and those can include a block the
node stored and then found invalid. If that branch has the most work, hrafnar shows it
until the valid chain overtakes it.

**The fork's other networks.** `ecash-signet` (default challenge, magic `b39e0026`,
RPC 38532) and `ecash-regtest` (`eca5b134`, RPC 18643) are built in. The fork also has
testnet3 (`eca5b114`, RPC 18532) and testnet4 (`eca5b124`, RPC 48532); run those as
`network = ecash-signet` with `magic` and `rpc` set — signet shares their `tb` address
formats, and only the magic and port differ:

```ini
network = ecash-signet
magic   = eca5b114        ; ecash testnet3
rpc     = 127.0.0.1:18532
```

A wrong magic surfaces immediately as `Bad_Magic` on the first blk file rather than as
bad data.

**Upgrading from the pre-launch networks.** `network = ecash` used to carry drynet4's
magic (`eca5d404`); drynet, alphanet and betanet are retired. An index built from one of
them records that magic and now refuses to open under `network = ecash` with a chain
mismatch error. Add `magic = eca5d404` to keep serving it, or point `index` at a fresh
directory for mainnet.

Two things that bite:

- **Wrong RPC port** shows up as a repeating `mempool sync failing (is bitcoind's RPC
  reachable?): Rpc_Unavailable`. That reads like an auth problem and sends you off
  checking cookies, but it usually means something is pointing at 8332. Confirm with
  `bitcoin-cli -rpcport=8532 getmempoolinfo`.
- **The node must be built with ZMQ** (`-DWITH_ZMQ=ON`) if you also intend to run the
  BIP300/301 enforcer alongside it. hrafnar itself does not need ZMQ.

**You do not need the enforcer to run hrafnar.** `bip300301_enforcer` holds the
BIP300/301 sidechain rules and is what a sidechain talks to; indexing, wallets and
explorers only need the node. Note that `OP_DRIVECHAIN` outputs (a repurposed
`OP_NOP5`) have no address representation, so they index by scripthash like any other
output but report no address — which is correct, not a gap.

## How it works

The bulk build is a three-phase, merge-free parallel pipeline: workers parse blocks
zero-copy from mmapped `blk*.dat` files and scatter fixed-width rows into 4096 keyspace
buckets; spends are resolved with a per-bucket sort-merge join (no UTXO set in memory);
each bucket is radix-sorted and ingested into Munin as one immutable run — a globally
sorted index with no merge pass over the full dataset. Live operation keeps the last
`horizon` blocks in a per-block-framed recent tier, so a reorg is a cheap
truncate-and-reindex.

The daemon separates work that must never block serving. Chain indexing and mempool
syncing each run on their own thread; queries execute on a worker pool (`query_workers`,
default half the cores) — including the status recomputed for each subscribed address
when a block arrives. Requests are read and responses written by a few I/O threads
(`io_threads`), each with its own share of the connections; a request that turns out to
be cheap is answered right there, and anything that exceeds a small work budget is
handed to the pool, so one slow request never holds up an I/O thread's other clients.
A thread with nothing else waiting, while no worker is busy, allows a request more —
up to a page of transactions — since handing over a lone request only adds two thread
wake-ups. Index generations are reference-counted, so a request
that started before a new block finishes against the index it began with, and the swap is
atomic. A fault inside a request handler aborts *that request* — the client gets an
error and the daemon keeps serving.

A new block is served as soon as it is in the recent tier and its log; the chain state
(`headers.dat`, `CHECKPOINT`) is synced to disk after that, in the same order as
always. The daemon's indexing thread keeps the recent tier and the header DAG in memory
between blocks, so a block costs the work for that block and not a re-read of the chain.

Every block's transaction ids are stored on disk beside the index (`txids.dat`), with
one merkle node per 64 of them, so naming the transactions of an old block or proving
one of them does not mean reading and hashing the block.

Serving leans on a handful of caches, all shared from one index generation to the next
and none able to serve a stale answer: per-block transaction ids, offsets and merkle
levels, keyed by block hash (up to 256 MB); per-address confirmed totals, checked
against the chain on every use; transaction locations, checked the same way; previous
outputs by outpoint, which a txid fixes for good (6 MB each for the last two); the
last few addresses each thread encoded; and, on a compact index, each address's
verified history (up to 128 MB). On a full chain the header DAG adds about
220 MB to the daemon.

### Hot paths

Three inner loops run over every byte the engine touches, so each uses the widest
instruction the CPU actually has, chosen at runtime — one binary still serves every CPU,
falling back to portable code where an instruction is missing:

| | how | measured |
|---|---|---|
| blk-file de-obfuscation | 32-byte SIMD vectors (`core:simd`) | 1.4 → **50 GB/s** (36x) |
| CRC32C | SSE4.2 / ARMv8 CRC instruction | 1.8 → **7.9 GB/s** (4.4x) |
| SHA-256 | SHA extensions (`core:crypto`) | hardware where present |

Bitcoin Core v28+ XORs every byte of its blk files, so **every** block read pays
de-obfuscation — and a decoded transaction pays it again per input while resolving
prevouts. That is why this shows up in *serving*: on the same machine, making it 36x
cheaper took esplora wallet syncs from 193 ms to 61 ms, Electrum syncs from 39 ms to
13 ms, and throughput from 1,350 to 3,400 requests/second.

It does **not** speed up the bulk build, which is I/O-bound end to end (707 GB read,
~510 GB of scratch spilled, ~494 GB written) and already parallel across every core —
cheaper CPU work only makes the threads wait on disk sooner. Measured build time is
unchanged. (Plain, unobfuscated datadirs skip the copy entirely and read zero-copy from
the mmap, so none of this applies to them.)

Responses are mostly hex — transaction ids, scripts, raw transactions — and that is
encoded sixteen bytes at a time with vector operations every supported CPU has, so it
needs no runtime choice. It takes 6-7% off a transaction-heavy request.

The startup log names the path taken for each of the three, so a slow machine is never a mystery:
`sha256 path: hardware (SHA extensions); crc32c path: hardware (CRC32C instruction)`.

Full design documentation: [`munin/DEVELOPMENT.md`](munin/DEVELOPMENT.md),
[`hugin/DEVELOPMENT.md`](hugin/DEVELOPMENT.md), [`CLAUDE.md`](CLAUDE.md).
Security reports: [`SECURITY.md`](SECURITY.md).

## Status

**On mainnet.** Run against Bitcoin mainnet and eCash mainnet, and checked end to end
with real wallets over both protocols. These figures were measured on a 12-core EPYC with NVMe, before
the serving work described under [Benchmarks](#benchmarks); they have not been taken
again since, so the serving numbers are a floor rather than the current state:

- full-chain build in ~1h08m
- balances and histories byte-exact against public explorers, including a
  95,000-BTC-throughput address, and merkle proofs identical to mempool.space's
- BDK wallets sync, show balances and history, and broadcast over **both** the Electrum
  server and the esplora API; unconfirmed transactions appear within seconds on both
- under load: 3,400 esplora requests/second at a 1.6 ms median while rejecting 1,850
  malformed requests/second, a full Electrum wallet sync in 13 ms and an esplora one in
  61 ms, every request answered

**On regtest.** The comparison with hematite and Blockstream's electrs under
[Benchmarks](#benchmarks): level or ahead on nearly every request type, on index build
time and on new-block latency. Measured on one macOS laptop.

**eCash.** Mainnet, signet and regtest are supported alongside Bitcoin: the network
magic and ports, Bitcoin's address formats, and per-block ASERT difficulty — see
[Running against eCash](#running-against-ecash).

**Not yet done.** The serving changes benchmarked above have not yet been run against
a full mainnet chain; the mainnet figures here predate them.

Deliberately not included: TLS (front with stunnel/nginx), Electrum peer federation, and
any second consumer for Munin — the storage engine generalises when something real needs
it to.

---

## License

MIT. Copyright (c) 2026 LayerTwo Labs. See [LICENSE](LICENSE).
