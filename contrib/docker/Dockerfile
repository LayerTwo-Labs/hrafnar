# One image holding the eCash node and hrafnar; the compose file runs it
# twice, once as each. Both are downloaded as released binaries.
#
# ubuntu:24.04 because the node's binaries need glibc 2.38 or newer.
FROM ubuntu:24.04

ARG ECASH_RELEASE_URL=https://releases.ecash.com/L1-ecash-bitcoin/mainnet/latest
ARG ECASH_ZIP=L1-ecash-bitcoin-latest-x86_64-unknown-linux-gnu.zip
# A release tag such as v0.26.0, or "latest".
ARG HRAFNAR_VERSION=latest
ARG HRAFNAR_REPO=LayerTwo-Labs/hrafnar

RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends ca-certificates curl unzip; \
    work="$(mktemp -d)"; cd "$work"; \
    \
    # The node, checked against the published SHA256SUMS. That file names
    # the versioned archive; "latest" is a copy of it.
    curl -fsSL -o node.zip "$ECASH_RELEASE_URL/$ECASH_ZIP"; \
    curl -fsSL -o SHA256SUMS "$ECASH_RELEASE_URL/SHA256SUMS"; \
    got="$(sha256sum node.zip | awk '{print $1}')"; \
    want="$(awk '$2 ~ /x86_64-unknown-linux-gnu\.zip$/ {print $1}' SHA256SUMS)"; \
    test -n "$want"; \
    echo "$want" | grep -qx -- "$got"; \
    unzip -q node.zip -d node; \
    dir="$(dirname "$(find node -type f -name bitcoind | head -n 1)")"; \
    install -m 755 "$dir/bitcoind" "$dir/bitcoin-cli" /usr/local/bin/; \
    \
    # hrafnar, from its GitHub release.
    if [ "$HRAFNAR_VERSION" = latest ]; then \
        api="https://api.github.com/repos/$HRAFNAR_REPO/releases/latest"; \
    else \
        api="https://api.github.com/repos/$HRAFNAR_REPO/releases/tags/$HRAFNAR_VERSION"; \
    fi; \
    url="$(curl -fsSL "$api" | grep -o '"browser_download_url": *"[^"]*linux-amd64\.tar\.gz"' | head -n 1 | sed 's/.*"\(https[^"]*\)"/\1/')"; \
    test -n "$url"; \
    curl -fsSL -o hrafnar.tar.gz "$url"; \
    mkdir hrafnar; tar -xzf hrafnar.tar.gz -C hrafnar; \
    install -m 755 "$(find hrafnar -type f -name hrafnar | head -n 1)" /usr/local/bin/hrafnar; \
    \
    cd /; rm -rf "$work"; \
    apt-get purge -y unzip; apt-get autoremove -y; rm -rf /var/lib/apt/lists/*; \
    bitcoind --version | head -n 1; hrafnar version | head -n 1

# Inside the containers things are where they are on any machine:
# ~/.ecash for the node and ~/.hrafnar for hrafnar, so both programs and
# their command-line tools work with no flags. The containers run as
# whatever user the compose file names, so home is set here rather than
# looked up.
ENV HOME=/home/hrafnar
RUN mkdir -p /home/hrafnar/.ecash /home/hrafnar/.hrafnar && chmod 755 /home/hrafnar
WORKDIR /home/hrafnar

# The default configs, copied into the data directories on first start.
# (Named hrafnar.docker.config here because the repository ignores files
# called hrafnar.config, which usually hold someone's real settings.)
COPY ecash.conf /usr/local/share/hrafnar-docker/ecash.conf
COPY hrafnar.docker.config /usr/local/share/hrafnar-docker/hrafnar.config
COPY node-entrypoint.sh hrafnar-entrypoint.sh /usr/local/bin/
RUN chmod 755 /usr/local/bin/node-entrypoint.sh /usr/local/bin/hrafnar-entrypoint.sh
