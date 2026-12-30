#!/usr/bin/env bash
# Print the NACK resources for a tenant's two cloud streams. The other scripts call this.
# Usage: cloud-streams.sh <tenant>
# Reads $NATS_HOME/<tenant>/nodes, one "<site> <node>" per line.

source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
TENANT=${1:?usage: cloud-streams.sh <tenant>}

cat <<YAML
# messages waiting for nodes
apiVersion: jetstream.nats.io/v1beta2
kind: Stream
metadata:
  name: cmd
  namespace: nats-$TENANT
spec:
  name: CMD
  subjects: ["\$hw.*.*.events.>"]
  maxAge: ${CMD_MAX_AGE:-24h}
  replicas: ${STREAM_REPLICAS:-3}
  storage: file
YAML
[ -s "$NATS_HOME/$TENANT/nodes" ] || exit 0
cat <<YAML
---
# copies of the messages from every node
apiVersion: jetstream.nats.io/v1beta2
kind: Stream
metadata:
  name: ke-all
  namespace: nats-$TENANT
spec:
  name: KE_ALL
  maxAge: ${KE_ALL_MAX_AGE:-168h}
  replicas: ${STREAM_REPLICAS:-3}
  storage: file
  sources:
YAML
while read -r site node; do
    cat <<YAML
  - name: KE_UP
    externalApiPrefix: \$JS.${node//./-}.API
    subjectTransforms:
    - {source: "\$hw.events.>", dest: "\$hw.$site.${node//./-}.events.>"}
    - {source: "*.user.>", dest: "\$hw.$site.${node//./-}.user.{{wildcard(1)}}.>"}
    - {source: "SYS.dis.upload_records", dest: "\$hw.$site.${node//./-}.upload_records"}
YAML
done < "$NATS_HOME/$TENANT/nodes"
