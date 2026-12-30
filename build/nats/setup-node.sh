#!/usr/bin/env bash
# Once per node: issue the node's logins and add it to the cloud stream.
# Usage: setup-node.sh <tenant> <site> <node> [suffix]
#   [suffix]  needed when a node joins again, such as v2, because names cannot be reused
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
DIR="$NATS_HOME/$TENANT/$NODE$SUFFIX"
[ ! -e "$DIR" ] || { echo "$DIR exists; give a new suffix" >&2; exit 1; }
mkdir -p "$DIR"

add() { nsc_ add user -a "$TENANT" -n "$1-$NODE$SUFFIX" -K "$2" "${@:3}"; }
add leaf leaf --tag "site:$SITE" --tag "node:$NAME" --tag "domain:$NAME"
add leafstreams leafstreams
add edgecore kubeedge
add mapper kubeedge
for c in leaf leafstreams; do
    nsc_ generate creds -a "$TENANT" -n "$c-$NODE$SUFFIX" > "$DIR/$c.creds"
done
for c in edgecore mapper; do
    nsc_ describe user -a "$TENANT" -n "$c-$NODE$SUFFIX" --raw | grep -v -- '---' | tr -d '\n ' > "$DIR/$c.jwt"
done
echo "$SITE" > "$DIR/site"

grep -qx "$SITE $NODE" "$NATS_HOME/$TENANT/nodes" || echo "$SITE $NODE" >> "$NATS_HOME/$TENANT/nodes"
"$HERE/cloud-streams.sh" "$TENANT" | kubectl apply -f -
echo "Files for $NODE are in $DIR"
