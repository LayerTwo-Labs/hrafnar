# Regtest benchmark kit

What produced the figures in the top-level README's Benchmarks section. It builds a
regtest chain of the shape [hematite](https://github.com/Psycarlo/hematite)'s README
describes (1,500 blocks, about 2.9 million transactions), then drives any server that
speaks the Esplora REST API and the Electrum protocol: hrafnar, hematite, electrs.

Needs [Bun](https://bun.sh), a C compiler, and a Bitcoin Core node (`bitcoind` or
Bitcoin-Qt) run in regtest mode on a datadir of its own. Nothing here touches any
other datadir. Everything runs on one machine, so the load generator competes with
the server for cores: read the results as a comparison, not as absolute figures.

## 1. A chain

```sh
bitcoind -regtest -datadir=/path/to/bench-node -server -listen=0 -disablewallet -rpcport=18443 &
RPC=http://127.0.0.1:18443/
COOKIE=/path/to/bench-node/regtest/.cookie

bun gen.ts "$RPC" "$COOKIE" manifest.json        # a few minutes; writes the chain through the node
mkdir -p reqs && bun mkreqs.ts manifest.json "$RPC" "$COOKIE" reqs
cc -O2 -o lt lt.c -lpthread
```

`gen.ts` builds blocks itself (every output is a P2WSH that needs no signature) and
hands them to the node with `generateblock`, which validates them. `manifest.json`
records a sample of the txids and addresses it made: ordinary addresses (the request
files use 2,000 of them), 200 with about 290 history entries each, and one busy
address with tens of thousands. `mkreqs.ts` turns
that into one request file per request type under `reqs/`.

## 2. A server

Start the server under test against the node's `regtest/blocks` directory. For hrafnar,
a config along these lines (`electrum_max_history = 0` lifts the limit that would
otherwise refuse the busy address's listings):

```ini
datadir = /path/to/bench-node/regtest/blocks
index = /path/to/bench-index
network = regtest
rpc = 127.0.0.1:18443
rpc_cookie = /path/to/bench-node/regtest/.cookie
electrum = on
electrum_bind = 127.0.0.1:50200
esplora = on
esplora_bind = 127.0.0.1:3200
electrum_max_history = 0
```

```sh
/usr/bin/time -l hrafnar index --config bench.config     # build time, CPU, peak memory
hrafnar daemon --config bench.config
```

## 3. Measurements

```sh
# Throughput and latency, every request type (about four minutes):
./serve.sh hrafnar 3200 50200 reqs
#   label type req/s errors bytes/req p50_us@32 p99_us@32 | p50_us@1 p99_us@1

# One request type by hand; LT_DIST=1 prints the whole latency distribution:
LT_DIST=1 ./lt electrum 50200 1 0.3 2 reqs/el_balance.txt

# A new block reaching one Electrum subscriber (mines empty blocks through the node):
bun blk.ts 50200 "$RPC" "$COOKIE" 12

# 1,800 Electrum clients, each subscribed to headers and 20 scripts; time to
# subscribe, the server's memory, and a new block reaching all of them:
ulimit -n 20000
bun clients.ts 50200 <server-pid> "$RPC" "$COOKIE" manifest.json

# The first merkle proof for each block against later ones (start the server fresh):
bun cold.ts reqs 50200
```

## 4. Checks

Speed means nothing if the answers differ. Both of these exit non-zero on a mismatch.

```sh
# Every merkle proof in the request sets, from each server, over both protocols:
# identical across servers and folding to the merkle root the node reports.
bun merkle_cmp.ts reqs "$RPC" "$COOKIE" hrafnar=3200,50200 hematite=3100,50100

# Every request in the sets, sent to two servers that should agree byte for byte
# (two hrafnar daemons: exact and compact index, or two versions). Two passes, so
# first answers and cached answers are both compared.
bun same.ts reqs 3200 50200 3300 50300 2
```

`same.ts` compares raw responses, so it suits two builds of the same server; different
servers format some responses differently, which is what `merkle_cmp.ts` allows for.

## Notes

- `lt` is a closed loop: each connection sends a request, waits for the whole
  response, and sends the next. With 32 connections on the server's own machine its
  ceiling is around 140,000 requests/second; rows near that show the tool's limit.
- Results vary by several percent from run to run, and by more when anything else is
  using the machine. Compare builds by alternating them, not from single runs.
- `blk.ts` and `clients.ts` mine blocks, so the chain grows as you measure.
