#!/usr/bin/env bash
# Revoke a node's logins. Run "keadm reset edge" on the node first, if you still can.
# Usage: remove-node.sh <tenant> <node> [suffix]
#   REJOIN=true  keep the node in the cloud stream, because it will join again
# For a node with SPIFFE login:
#   SPIRE_SERVER          how to run spire-server; without it, the script prints the commands
#   CALLOUT_REFUSES=true  the callout already refuses the node's ID, so do not ask
#   KICK_ALL=true         disconnect all leaves of the tenant, in case this one changed its name

source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
need nsc kubectl
usage="usage: remove-node.sh <tenant> <node> [suffix]"
TENANT=${1:?$usage}
NODE=${2:?$usage}
SUFFIX=${3:+-$3}
LEAF_NAMESPACE=${LEAF_NAMESPACE:-kubeedge}

DIR="$NATS_HOME/$TENANT/$NODE$SUFFIX"
SPIFFE=false logins="leafstreams edgecore mapper"
if [ -f "$DIR/spiffe-id" ]; then
    SPIFFE=true
    need jq nats
    load_spiffe
else
    logins="leaf $logins"
fi

for c in $logins; do
    nsc_ revocations add-user -a "$TENANT" -n "$c-$NODE$SUFFIX"
done
push_account "$TENANT"
write_auth_config
# the leaves reload this without a restart, usually in about a minute
kubectl create configmap edge-nats-leaf --from-file=auth.conf="$NATS_HOME/auth.conf" --dry-run=client -o json |
    kubectl -n "$LEAF_NAMESPACE" patch configmap edge-nats-leaf --type merge --patch-file /dev/stdin

# A SPIFFE login has no NATS user to revoke. Stop new certificates, have the callout refuse the ID until the
# current certificate expires, and close the connection that is open now.
system_request() { nats --server "nats://127.0.0.1:$port" --creds "$WORK/sys.creds" server request "$@"; }
leaves() {
    system_request leafnodes | jq -r --arg account "$account" --arg node "$NODE" --arg all "${KICK_ALL:-false}" \
        '.server.id as $server | .data.leafs[]? | select(.account == $account and ($all == "true" or .name == $node)) | "\(.id) \($server)"'
}
if [ "$SPIFFE" = true ]; then
    WORK=$(mktemp -d)
    trap 'rm -r "$WORK"' EXIT
    ID=$(cat "$DIR/spiffe-id") AGENT_ID=$(cat "$DIR/agent-id")
    spire entry delete -entryID "edge-$TENANT-${NODE//./-}$SUFFIX" || echo "The entry may be gone already." >&2
    if [[ "$AGENT_ID" != */edge-agent/* ]]; then
        spire agent ban -spiffeID "$AGENT_ID"
    elif [ -n "${SPIRE_SERVER:-}" ]; then
        # setup-node.sh made a join token: the agent's own ID is the parent of the alias
        spire entry show -spiffeID "$AGENT_ID" -output json |
            jq -r '.entries[]? | "\(.id) spiffe://\(.parent_id.trust_domain)\(.parent_id.path)"' > "$WORK/agents"
        while read -r entry agent; do
            spire agent ban -spiffeID "$agent" </dev/null || echo "This agent may never have joined." >&2
            spire entry delete -entryID "$entry" </dev/null
        done < "$WORK/agents"
    else
        spire entry show -spiffeID "$AGENT_ID"
        echo "Then ban the agent that it shows as Parent ID, and delete the entry:"
        echo "  spire-server agent ban -spiffeID <Parent ID>"
        echo "  spire-server entry delete -entryID <Entry ID>"
    fi

    if [ "${REJOIN:-false}" != true ]; then
        echo
        echo "Add this ID to the callout's refuse list:"
        echo "  $ID"
        if [ "${CALLOUT_REFUSES:-false}" != true ]; then
            # disconnecting before that is useless: the leaf would log in again within a second
            read -r -p "Press Enter when the callout refuses it. " </dev/tty
        fi
    fi

    port=${NATS_LOCAL_PORT:-14222}
    account=$(nsc_ describe account "$TENANT" --field sub | tr -d '"')
    nsc_ generate creds -a SYS -n sys > "$WORK/sys.creds"
    kubectl -n "$NATS_NAMESPACE" port-forward svc/nats "$port:4222" >/dev/null &
    forward=$!
    trap 'kill $forward 2>/dev/null || true; rm -r "$WORK"' EXIT
    sleep 2
    leaves > "$WORK/leaves"
    [ -s "$WORK/leaves" ] || echo "No connected leaf is called $NODE."
    while read -r connection server; do
        system_request kick "$connection" "$server" </dev/null >/dev/null
        echo "Disconnected leaf connection $connection."
    done < "$WORK/leaves"
    if [ -s "$WORK/leaves" ] && [ "${REJOIN:-false}" != true ] && [ "${KICK_ALL:-false}" != true ]; then
        sleep 10
        if [ -n "$(leaves)" ]; then
            echo "$NODE connected again. Check the callout's refuse list, then run this script again." >&2
            exit 1
        fi
    fi
fi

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
