#!/usr/bin/env bash
# Revoke a node's logins. Run "keadm reset edge" on the node first.
# Usage: remove-node.sh <tenant> <node> [suffix]
#   REJOIN=true  keep the node in the cloud stream, because it will join again

source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
need nsc kubectl
usage="usage: remove-node.sh <tenant> <node> [suffix]"
TENANT=${1:?$usage}
NODE=${2:?$usage}
SUFFIX=${3:+-$3}
LEAF_NAMESPACE=${LEAF_NAMESPACE:-kubeedge}

for c in leaf leafstreams edgecore mapper; do
    nsc_ revocations add-user -a "$TENANT" -n "$c-$NODE$SUFFIX"
done
push_account "$TENANT"
write_auth_config
# the leaves reload this without a restart, usually in about a minute
kubectl create configmap edge-nats-leaf --from-file=auth.conf="$NATS_HOME/auth.conf" --dry-run=client -o json |
    kubectl -n "$LEAF_NAMESPACE" patch configmap edge-nats-leaf --type merge --patch-file /dev/stdin

kubectl delete node "$NODE" --ignore-not-found
# a leftover pod record would stop KubeEdge from starting a new leaf when the node joins again
kubectl -n "$LEAF_NAMESPACE" delete pod -l k8s-app=nats-leaf --field-selector "spec.nodeName=$NODE" \
    --force --grace-period=0 --ignore-not-found

if [ "${REJOIN:-false}" != true ]; then
    grep -vE "^[^ ]+ ${NODE//./\\.}\$" "$NATS_HOME/$TENANT/nodes" > "$NATS_HOME/$TENANT/nodes.new" || true
    mv "$NATS_HOME/$TENANT/nodes.new" "$NATS_HOME/$TENANT/nodes"
    if [ -s "$NATS_HOME/$TENANT/nodes" ]; then
        "$HERE/cloud-streams.sh" "$TENANT" | kubectl apply -f -
    fi
fi
echo "$NODE is removed. When upgrading the CloudCore chart, pass the new $NATS_HOME/auth.conf."
