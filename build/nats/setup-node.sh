#!/usr/bin/env bash
# Once per node: issue the node's logins and add it to the cloud stream.
# Usage: setup-node.sh <tenant> <site> <node> [suffix]
#   [suffix]  needed when a node joins again, such as v2, because names cannot be reused
#
# With LEAF_AUTH=spiffe, the leaf gets no NATS login for the cloud. The script creates its SPIRE entry instead:
#   SPIRE_SERVER  how to run spire-server; without it, the script prints the commands
#   AGENT_ID      SPIFFE ID of the node's SPIRE agent; without it, the script makes a join token for the agent
#   SVID_TTL      lifetime of the leaf's certificate in seconds; the default is the SPIRE server's
#
# Copy the resulting directory to /root/nats-files on the node over a secure channel.

source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
need nsc kubectl
usage="usage: setup-node.sh <tenant> <site> <node> [suffix]"
TENANT=${1:?$usage}
SITE=${2:?$usage}
NODE=${3:?$usage}
SUFFIX=${4:+-$4}
valid_name site "$SITE"
[ "$SITE" != events ] || { echo "no site may be called events" >&2; exit 1; }
# NATS names cannot contain dots, so edge-1.example.com becomes edge-1-example-com
NAME=${NODE//./-}
valid_name node "$NAME"
LEAF_AUTH=${LEAF_AUTH:-jwt}
case "$LEAF_AUTH" in
    jwt) ;;
    spiffe) load_spiffe ;;
    *) echo "LEAF_AUTH must be jwt or spiffe" >&2; exit 1 ;;
esac
DIR="$NATS_HOME/$TENANT/$NODE$SUFFIX"
[ ! -e "$DIR" ] || { echo "$DIR exists; give a new suffix" >&2; exit 1; }
mkdir -p "$DIR"

add() { nsc_ add user -a "$TENANT" -n "$1-$NODE$SUFFIX" -K "$2" "${@:3}"; }
creds=(leafstreams)
if [ "$LEAF_AUTH" = jwt ]; then
    add leaf leaf --tag "site:$SITE" --tag "node:$NAME" --tag "domain:$NAME"
    creds+=(leaf)
fi
add leafstreams leafstreams
add edgecore kubeedge
add mapper kubeedge
for c in "${creds[@]}"; do
    nsc_ generate creds -a "$TENANT" -n "$c-$NODE$SUFFIX" > "$DIR/$c.creds"
done
for c in edgecore mapper; do
    nsc_ describe user -a "$TENANT" -n "$c-$NODE$SUFFIX" --raw | grep -v -- '---' | tr -d '\n ' > "$DIR/$c.jwt"
done
echo "$SITE" > "$DIR/site"

grep -qx "$SITE $NODE" "$NATS_HOME/$TENANT/nodes" || echo "$SITE $NODE" >> "$NATS_HOME/$TENANT/nodes"
"$HERE/cloud-streams.sh" "$TENANT" | kubectl apply -f -

if [ "$LEAF_AUTH" = spiffe ]; then
    if [ -z "${AGENT_ID:-}" ]; then
        AGENT_ID="spiffe://$SPIFFE_TRUST_DOMAIN/edge-agent/$TENANT/$NAME$SUFFIX"
        token=(token generate -spiffeID "$AGENT_ID" -ttl "${JOIN_TOKEN_TTL:-3600}")
        if [ -n "${SPIRE_SERVER:-}" ]; then
            spire "${token[@]}" | awk '/^Token:/ {print $2}' > "$DIR/join-token"
            [ -s "$DIR/join-token" ] || { echo "the SPIRE server gave no join token" >&2; exit 1; }
        else
            spire "${token[@]}"
        fi
    fi
    ID="spiffe://$SPIFFE_TRUST_DOMAIN/edge/$TENANT/$SITE/$NAME"
    # the selectors match only the leaf's own container
    spire entry create -entryID "edge-$TENANT-$NAME$SUFFIX" -parentID "$AGENT_ID" -spiffeID "$ID" \
        -selector "k8s:ns:${LEAF_NAMESPACE:-kubeedge}" -selector k8s:pod-label:k8s-app:nats-leaf \
        -selector k8s:container-name:nats ${SVID_TTL:+-x509SVIDTTL "$SVID_TTL"}
    echo "$AGENT_ID" > "$DIR/agent-id"
    # tells place-node-files.sh and remove-node.sh how this node logs in
    echo "$ID" > "$DIR/spiffe-id"
fi
echo "Files for $NODE are in $DIR"
