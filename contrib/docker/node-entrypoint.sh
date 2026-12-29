#!/bin/sh
# Starts the node. On the first start ~/.ecash has no ecash.conf yet; the
# default one from the image is put there, and it is yours to edit after.
set -eu

CONF="$HOME/.ecash/ecash.conf"
if [ ! -e "$CONF" ]; then
    cp /usr/local/share/hrafnar-docker/ecash.conf "$CONF"
    echo "node: wrote the default ~/.ecash/ecash.conf (ECASH_DATA on the host)"
fi

# The log is ~/.ecash/debug.log; the console would only repeat it.
exec bitcoind -printtoconsole=0 "$@"
