# eCash mainnet node + hrafnar with Docker Compose

Runs the eCash node and hrafnar as two containers from one image, on a Linux x86_64 host.
The node downloads and validates the chain; hrafnar reads the node's block files and serves
Electrum (port 50001) and the Esplora REST API (port 3000).

The node and hrafnar services have been run this way on one mainnet host: sync, index
build, serving and upgrades. The optional TLS front (below) has been tested outside Docker
only; its image has not been built by us.

## Run

```sh
cd contrib/docker
cp .env.example .env
# edit .env: ECASH_DATA and HRAFNAR_DATA (two directories on fast storage),
# PUID/PGID (the user that owns them: `id -u`, `id -g`), and COMPACT —
# set COMPACT=1 now if the disk is under 2 TB (see "Disk space" below)

mkdir -p ~/.ecash ~/.hrafnar        # or wherever .env points

docker compose up -d --build
docker compose logs -f hrafnar
```

hrafnar's first log lines say which index it will build (`index mode: FULL` or `COMPACT`);
check that it is the one you meant, since it cannot be changed once built. Its messages name
files as the containers see them, under `~`: `~/.hrafnar` is `$HRAFNAR_DATA` on the host and
`~/.ecash` is `$ECASH_DATA`. There is no `/home/hrafnar` on the host.

hrafnar waits until the node reports its initial sync finished, then builds its index — a
one-time job that takes a while — and starts serving. The node's own log is
`$ECASH_DATA/debug.log`.

```sh
docker compose exec node bitcoin-cli getblockchaininfo
docker compose exec hrafnar hrafnar tip
docker compose exec hrafnar hrafnar balance <address>
```

## What is where

Inside both containers, things are where they would be on any machine: the node's directory
is `~/.ecash` and hrafnar's is `~/.hrafnar`, with home being `/home/hrafnar`. That is why the
commands above need no flags.

| | in the containers | on the host |
|---|---|---|
| chain, node state, RPC cookie, `debug.log` | `~/.ecash` | `$ECASH_DATA` |
| node settings | `~/.ecash/ecash.conf` | `$ECASH_DATA/ecash.conf` |
| hrafnar's index and log | `~/.hrafnar/index` | `$HRAFNAR_DATA/index` |
| hrafnar settings | `~/.hrafnar/hrafnar.config` | `$HRAFNAR_DATA/hrafnar.config` |

Both are bind mounts, so reads and writes go straight to the host's filesystem. hrafnar has
the node's directory read-only.

The two config files are written on the first start, from the defaults in this directory,
and are yours to edit after that; restart the service to apply a change
(`docker compose restart node`). An existing file is never overwritten. Paths inside
`hrafnar.config` are the container's (`/home/hrafnar/...`), not the host's.

## Disk space, and the compact index

Rough figures for mainnet, from the ratios in the top-level README (not measured on this
setup): the node's directory is about 720 GB; a full index about 0.7x the block files plus
32 bytes per transaction, some 535 GB; and the first build needs up to 0.75x the block files
again in scratch, freed as it goes. That is about 1.25 TB once running and about 1.8 TB at
the peak of the build.

`COMPACT=1` in `.env` builds a compact index instead: about 250 GB in place of 535 GB. The
first query for an address is slower, because its history is checked against the block
files; later ones are answered from memory. On a disk under 2 TB, use it.

It has to be chosen before the index is built. `COMPACT=1` takes effect when
`hrafnar.config` is first written. If the file already exists it is left alone, and
hrafnar's log says so; turn it on yourself:

```sh
echo 'compact = on' >> "$HRAFNAR_DATA/hrafnar.config"    # the directory from .env
docker compose restart hrafnar
```
 Since hrafnar waits for the node to sync before building, there is time to do
either. Changing it afterwards means deleting `$HRAFNAR_DATA/index` and building again.

## Network and firewall

Both containers use **host networking**: they listen on the host's own interfaces, with no
port publishing and no proxy in between. Two consequences:

- The host's firewall decides what is reachable, exactly as for a program run without
  Docker. Open what you want public:

  ```sh
  sudo ufw allow 8533/tcp    # eCash P2P
  sudo ufw allow 50001/tcp   # hrafnar Electrum (plaintext)
  sudo ufw allow 3000/tcp    # hrafnar Esplora (plaintext)
  ```

- The node's RPC (8532) and ZMQ (29000) are bound to 127.0.0.1 and must stay that way.
  Never open them in the firewall.

hrafnar itself has no TLS. The next section adds it in front.

## TLS (optional)

A third container, Caddy, gives one hostname both of these with a Let's Encrypt
certificate it obtains and renews by itself:

| | |
|---|---|
| `https://your.host/` | the Esplora REST API (hrafnar's port 3000) |
| `your.host:50002`, SSL | Electrum (hrafnar's port 50001) |

What it needs:

- A DNS record for the hostname that points **straight at this machine**. Behind
  Cloudflare, set the record to "DNS only": its proxy carries web traffic on a fixed set
  of ports and would not pass 50002 at all.
- Ports 80, 443 and 50002 open. Let's Encrypt checks the hostname over 80 or 443, and 80
  redirects to HTTPS afterwards.

  ```sh
  sudo ufw allow 80/tcp
  sudo ufw allow 443/tcp
  sudo ufw allow 50002/tcp
  ```

Then, in `.env`:

```sh
TLS_DOMAIN=your.host
COMPOSE_PROFILES=tls
```

and start it:

```sh
docker compose up -d --build tls
docker compose logs -f tls       # "certificate obtained successfully" within a minute
```

Check both from another machine:

```sh
curl https://your.host/blocks/tip/height
printf '{"id":1,"method":"server.version","params":["check","1.4"]}\n' |
  openssl s_client -quiet -connect your.host:50002 -servername your.host
```

Once that works, the plaintext ports no longer need to be public. Caddy reaches hrafnar on
127.0.0.1, so they can be closed in the firewall with nothing else changed:

```sh
sudo ufw delete allow 3000/tcp
sudo ufw delete allow 50001/tcp
```

Notes:

- The certificate lives in the Docker volume `tls-data`. Keep it across upgrades: Let's
  Encrypt limits how many certificates a hostname may be issued per week.
- hrafnar sees every proxied client as 127.0.0.1.
- Caddy is built with the third-party `caddy-l4` module, which is what lets it terminate
  TLS for a plain TCP service. Both versions are pinned in `tls/Dockerfile`.
- Without `COMPOSE_PROFILES=tls` the container is not started and nothing here applies.

## No passwords

Nothing in this directory is a secret and nothing needs to be. hrafnar authenticates to
the node with the cookie file the node writes into its data directory at each start; both
containers run as the same user so hrafnar can read it. `.env` holds paths and a user id.

## Upgrading

```sh
docker compose build --pull --no-cache    # fetches the latest node and hrafnar releases
docker compose up -d
```

The node archive is checked against the `SHA256SUMS` published beside it, and the build
fails on a mismatch. To pin hrafnar: `docker compose build --build-arg HRAFNAR_VERSION=v0.26.0`.

## Notes

- **Linux only.** Host networking and direct file access are what make this cost nothing;
  on macOS or Windows Docker runs inside a virtual machine and neither holds.
- **x86_64 only**, because the node is published for that architecture.
- To start hrafnar without waiting for the sync, set `WAIT_FOR_SYNC=0` in `.env`.
