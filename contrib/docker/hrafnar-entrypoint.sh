#!/bin/sh
# Starts hrafnar once the node has finished its initial sync. Indexing a
# chain the node is still downloading means indexing it again and again.
#
# WAIT_FOR_SYNC=0 skips the wait.
#
# On the first start ~/.hrafnar has no hrafnar.config yet; the default one
# from the image is put there, and it is yours to edit after. COMPACT=1
# makes that first config ask for a compact index.
set -eu

CONFIG="$HOME/.hrafnar/hrafnar.config"
DEFAULT_CONFIG="/usr/local/share/hrafnar-docker/hrafnar.config"
# Messages name the file as ~/.hrafnar/hrafnar.config: that is right both in
# here and on the host, where the directory is the one HRAFNAR_DATA names.
SHOWN="~/.hrafnar/hrafnar.config (HRAFNAR_DATA on the host)"

compact_is_on() {
    grep -Eq '^[[:space:]]*compact[[:space:]]*=[[:space:]]*on' "$CONFIG"
}

if [ ! -e "$CONFIG" ]; then
    if [ "${COMPACT:-0}" = "1" ]; then
        # A compact index is chosen before the index is built, so it goes
        # into the config as it is first written.
        sed 's/^;compact = on$/compact = on/' "$DEFAULT_CONFIG" > "$CONFIG"
        if ! compact_is_on; then
            echo "hrafnar: could not turn compact on in the default config" >&2
            exit 1
        fi
    else
        cp "$DEFAULT_CONFIG" "$CONFIG"
    fi
    echo "hrafnar: wrote the default $SHOWN"
fi

# Say which index this will be, every start: it cannot be changed once the
# index is built, and the build is hours away while the node syncs.
if compact_is_on; then
    echo "hrafnar: index mode: COMPACT"
else
    echo "hrafnar: index mode: FULL (about 0.7x the block files on disk)"
    if [ "${COMPACT:-0}" = "1" ]; then
        # An existing config is the operator's; it is not edited here.
        echo "hrafnar: COMPACT=1 is set in .env, but the config already existed and is not"
        echo "hrafnar: changed. For a compact index, before the index is built, run on the host:"
        echo "hrafnar:   echo 'compact = on' >> \"\$HRAFNAR_DATA/hrafnar.config\" && docker compose restart hrafnar"
    else
        echo "hrafnar: for a compact index instead, add 'compact = on' to $SHOWN"
        echo "hrafnar: before the index is built, then: docker compose restart hrafnar"
    fi
fi

if [ "${WAIT_FOR_SYNC:-1}" != "0" ]; then
    echo "hrafnar: waiting for the node to finish its initial sync"
    last=""
    while :; do
        # No flags: bitcoin-cli reads ~/.ecash/ecash.conf and the cookie
        # beside it, as it would on any machine.
        info="$(bitcoin-cli getblockchaininfo 2>/dev/null || true)"
        if echo "$info" | grep -q '"initialblockdownload": *false'; then
            break
        fi
        blocks="$(echo "$info" | sed -n 's/.*"blocks": *\([0-9]*\).*/\1/p')"
        headers="$(echo "$info" | sed -n 's/.*"headers": *\([0-9]*\).*/\1/p')"
        now="${blocks:-?}/${headers:-?}"
        if [ "$now" != "$last" ]; then
            if [ -z "$info" ]; then
                echo "hrafnar: the node is not answering yet"
            else
                echo "hrafnar: node at block $now"
            fi
            last="$now"
        fi
        sleep 30
    done
    echo "hrafnar: the node is synced"
fi

exec hrafnar daemon --foreground --config "$CONFIG"
