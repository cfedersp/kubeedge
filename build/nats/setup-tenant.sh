#!/usr/bin/env bash
# Once per tenant: create the account and its keys, and install NACK and the cloud streams.
# Usage: setup-tenant.sh <tenant> [subject...]
#   [subject...]  the tenant's own NATS subjects that nodes may use, such as "plant.>"
#   ALLOW_COMMANDS=true  also let cloud applications send device messages to nodes

source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
need nsc kubectl helm
TENANT=${1:?usage: setup-tenant.sh <tenant> [subject...]}
shift
valid_name tenant "$TENANT"
NS="nats-$TENANT"
DIR="$NATS_HOME/$TENANT"

role() { nsc_ edit signing-key --account "$TENANT" --sk generate "$@"; }

if [ ! -d "$DIR" ]; then
    own="" app=""
    if [ "${ALLOW_COMMANDS:-false}" = true ]; then app=',$hw.*.*.events.>'; fi
    for s in "$@"; do
        own="$own,$s,\$MQTT.msgs.$s"
        app="$app,$s"
    done
    node='$hw.{{tag(site)}}.{{tag(node)}}'

    nsc_ add account --name "$TENANT" $(alg)
    nsc_ edit account --name "$TENANT" --js-mem-storage -1 --js-disk-storage -1 --js-streams -1 --js-consumer -1

    # EdgeCore and mappers, over MQTT on the node
    role --role kubeedge --bearer --conn-type MQTT \
        --allow-pubsub '$hw.events.>,*.user,*.user.>,SYS.dis.upload_records'
    # each leaf's link to the cloud, limited to its own site and node
    role --role leaf --conn-type LEAFNODE \
        --allow-pub "$node.>,_INBOX.>,\$JSC.R.>,\$JS.S.>,\$JS.M.>,_R_.>,_GR_.>,\$JS.FC.>,\$JS.hub.API.CONSUMER.CREATE.CMD.*.$node.events.>$own" \
        --allow-sub "$node.>,_INBOX.>,\$JS.{{tag(domain)}}.API.>,\$JS.FC.>,\$JS.S.>,\$JSC.R.>$own"
    # the leaf pod creates only its own two streams
    streams='$JS.API.INFO,$JS.API.STREAM.NAMES'
    for s in KE_UP KE_DOWN; do
        streams="$streams,\$JS.API.STREAM.CREATE.$s,\$JS.API.STREAM.UPDATE.$s,\$JS.API.STREAM.INFO.$s"
    done
    role --role leafstreams --conn-type STANDARD --allow-pub "$streams" --allow-sub '_INBOX.>'
    # NACK manages the cloud streams
    role --role nack --conn-type STANDARD --allow-pub '$JS.API.>,$JS.*.API.>' --allow-sub '_INBOX.>'
    # cloud applications read the copied device messages
    role --role app --allow-pub "\$JS.API.>,\$JS.ACK.>$app" --allow-sub "_INBOX.>,\$hw.>$app"

    mkdir -p "$DIR"
    nsc_ add user -a "$TENANT" -n nack -K nack
    nsc_ generate creds -a "$TENANT" -n nack > "$DIR/nack.creds"
    : > "$DIR/nodes"
fi

account=$(nsc_ describe account "$TENANT" --field sub | tr -d '"')

# let the callout place leaves in this account, and give it the "leaf" role's key and no other
accounts=("$TENANT")
if [ -f "$SPIFFE_ENV" ]; then
    need jq
    load_spiffe
    nsc_ edit authcallout -a AUTH --allowed-account "$account"
    mkdir -p "$CALLOUT_DIR/tenants/$TENANT"
    echo "$account" > "$CALLOUT_DIR/tenants/$TENANT/account"
    leaf_key=$(nsc_ describe account "$TENANT" --json | jq -r '.nats.signing_keys[] | objects | select(.role == "leaf") | .key')
    export_key "$leaf_key" "$CALLOUT_DIR/tenants/$TENANT/leaf.nk"
    accounts+=(AUTH)
fi

push_account "${accounts[@]}"
write_auth_config

kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f -
kubectl -n "$NS" create secret generic nack-creds --from-file=nack.creds="$DIR/nack.creds" \
    --dry-run=client -o yaml | kubectl apply -f -
helm upgrade --install "nack-$TENANT" "${NACK_CHART:-nack}" ${NATS_CHART_REPO---repo https://nats-io.github.io/k8s/helm/charts/} \
    -n "$NS" -f "$HERE/nack-values.yaml" --set "jetstream.nats.url=nats://nats.$NATS_NAMESPACE:4222" --wait --timeout 5m
"$HERE/cloud-streams.sh" "$TENANT" | kubectl apply -f -

cat <<TEXT

Tenant $TENANT is ready. Enable the leaf in the CloudCore chart with:

  --set mosquitto.enable=false \\
  --set natsLeaf.enable=true \\
  --set natsLeaf.cloudURL=tls://<address>:<leaf port> \\
  --set natsLeaf.account=$account \\
  --set-file natsLeaf.authConfig=$NATS_HOME/auth.conf \\
  --set-file natsLeaf.caCert=$NATS_HOME/tls/ca.crt
TEXT
if [ -f "$SPIFFE_ENV" ]; then
    cat <<TEXT

For SPIFFE login, replace the last line with:

  --set natsLeaf.auth=spiffe \\
  --set natsLeaf.spiffe.brokerID=$BROKER_SPIFFE_ID

Give the callout service these two files:

  $CALLOUT_DIR/tenants/$TENANT/account
  $CALLOUT_DIR/tenants/$TENANT/leaf.nk   (private key)
TEXT
fi
