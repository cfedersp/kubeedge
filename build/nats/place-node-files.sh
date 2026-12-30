#!/usr/bin/env bash
# Runs on the edge node, as the --post-run script of "keadm join": put the node's NATS files where
# the leaf pod expects them. They cannot be there earlier, because join needs an empty /etc/kubeedge.

set -o errexit
set -o nounset

SRC=${NATS_FILES:-/root/nats-files}
DST=${NATS_CREDENTIALS_PATH:-/etc/kubeedge/pki/nats}

umask 077
install -d -m 0700 "$DST"
for f in leaf.creds leafstreams.creds edgecore.jwt mapper.jwt site; do
    install -m 0600 "$SRC/$f" "$DST/$f"
done
echo "NATS files are in $DST. You can delete $SRC."
