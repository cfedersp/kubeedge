#!/usr/bin/env bash
# Shared settings for the scripts in this directory. Source it, do not run it.

set -o errexit
set -o nounset
set -o pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# Keys, JWTs and certificates are written here. Keep it private, backed up, and out of git.
export NATS_HOME=${NATS_HOME:-$HOME/.kubeedge-nats}
export NATS_NAMESPACE=${NATS_NAMESPACE:-nats}

umask 077
mkdir -p "$NATS_HOME"

nsc_() { command nsc -H "$NATS_HOME/nsc" "$@"; }

# Newer nsc versions make ML-DSA keys by default, which NACK cannot read yet. Older ones have no --alg.
alg() { if [[ "$(nsc_ add account --help 2>&1)" == *--alg* ]]; then echo "--alg ed25519"; fi; }

need() {
    local c
    for c in "$@"; do
        command -v "$c" >/dev/null || { echo "$c is required" >&2; exit 1; }
    done
}

valid_name() {
    [[ "$2" =~ ^[a-z0-9-]+$ ]] || { echo "$1 may contain only lowercase letters, digits and -" >&2; exit 1; }
}

# Load accounts on the cloud brokers.
push_account() {
    local port=${NATS_LOCAL_PORT:-14222} pid ok=0 account
    kubectl -n "$NATS_NAMESPACE" port-forward svc/nats "$port:4222" >/dev/null &
    pid=$!
    for account in "$@"; do
        ok=1
        for _ in $(seq 20); do
            sleep 1
            if nsc_ push -a "$account" -u "nats://127.0.0.1:$port"; then ok=0; break; fi
        done
        [ "$ok" = 0 ] || break
    done
    kill "$pid" 2>/dev/null || true
    return $ok
}

# Settings of SPIFFE login, saved by setup-cluster.sh: SPIFFE_TRUST_DOMAIN and BROKER_SPIFFE_ID.
SPIFFE_ENV="$NATS_HOME/spiffe.env"
# What the callout service needs. Its files are the only keys that it gets.
CALLOUT_DIR="$NATS_HOME/callout"

# Load the saved settings, or fail when setup-cluster.sh ran without SPIFFE_TRUST_DOMAIN.
load_spiffe() {
    [ -f "$SPIFFE_ENV" ] || { echo "run setup-cluster.sh with SPIFFE_TRUST_DOMAIN first" >&2; exit 1; }
    source "$SPIFFE_ENV"
}

# Run a spire-server command through $SPIRE_SERVER, such as
#   SPIRE_SERVER="kubectl -n spire exec spire-server-0 -- spire-server"
# Without it, print the command for someone who can.
spire() {
    if [ -n "${SPIRE_SERVER:-}" ]; then
        $SPIRE_SERVER "$@"
    else
        echo "Run this on the SPIRE server:"
        printf '  spire-server'; printf ' %q' "$@"; echo
    fi
}

# Copy the private key of public key $1 from the nsc key store to file $2.
export_key() {
    local file
    file=$(find "$NATS_HOME/nsc/keys" -name "$1.nk" | head -n 1)
    [ -n "$file" ] || { echo "no private key for $1 in $NATS_HOME/nsc/keys" >&2; exit 1; }
    install -m 0600 "$file" "$2"
}

# Write the file that the leaves use to check logins. It holds no private keys.
write_auth_config() {
    nsc_ generate config --mem-resolver --config-file "$NATS_HOME/auth.conf" --force
}
