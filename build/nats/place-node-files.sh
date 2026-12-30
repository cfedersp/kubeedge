#!/usr/bin/env bash
# Runs on the edge node, as the --post-run script of "keadm join": put the node's NATS files where
# the leaf pod expects them. They cannot be there earlier, because join needs an empty /etc/kubeedge.

set -o errexit
set -o nounset

SRC=${NATS_FILES:-/root/nats-files}
DST=${NATS_CREDENTIALS_PATH:-/etc/kubeedge/pki/nats}

umask 077
install -d -m 0700 "$DST"
files="leafstreams.creds edgecore.jwt mapper.jwt site"
# with SPIFFE login the leaf has no credentials file for the cloud
[ -e "$SRC/spiffe-id" ] || files="leaf.creds $files"
for f in $files; do
    install -m 0600 "$SRC/$f" "$DST/$f"
done
echo "NATS files are in $DST. You can delete $SRC."
