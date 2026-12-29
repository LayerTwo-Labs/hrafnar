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
if [ ! -e "$CONFIG" ]; then
    cp "$DEFAULT_CONFIG" "$CONFIG"
    if [ "${COMPACT:-0}" = "1" ]; then
        # A compact index is chosen before the index is built, so it goes
        # into the config as it is first written.
        printf '\n; From COMPACT=1 in .env, when this file was first written.\ncompact = on\n' >> "$CONFIG"
        echo "hrafnar: wrote the default $CONFIG, with compact = on"
    else
        echo "hrafnar: wrote the default $CONFIG"
    fi
elif [ "${COMPACT:-0}" = "1" ] && ! grep -Eq '^[[:space:]]*compact[[:space:]]*=[[:space:]]*on' "$CONFIG"; then
    # An existing config is the operator's; it is not edited here.
    echo "hrafnar: COMPACT=1 is set, but $CONFIG exists and does not say compact = on."
    echo "hrafnar: COMPACT only applies when the config is first written. To build a"
    echo "hrafnar: compact index, add 'compact = on' to it before the index is built."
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
