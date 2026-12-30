#!/usr/bin/env bash
# Once per cluster: create the NATS operator, a TLS certificate and three cloud brokers.
# Usage: setup-cluster.sh <address>
#   <address>  IP or DNS name that edge nodes use to reach the leaf port
# To use your own certificate, put ca.crt, tls.crt and tls.key in $NATS_HOME/tls first.
#
# For leaves that log in with SPIFFE, also set:
#   SPIFFE_TRUST_DOMAIN     trust domain of your SPIRE server
#   SPIRE_CLOUD_PARENT_ID   SPIFFE ID of the SPIRE agents, or their shared alias, on the brokers' nodes
#   SPIRE_SERVER            how to run spire-server; without it, the script prints the commands
#   SPIRE_AGENT_SOCKET      the agents' socket on the brokers' nodes
#   REQUIRE_LEAF_CERTIFICATE=true  refuse leaves that log in with a JWT

source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
need nsc kubectl helm openssl
ADDRESS=${1:?usage: setup-cluster.sh <address>}
OPERATOR=${OPERATOR:-kubeedge}

if [ ! -d "$NATS_HOME/nsc" ]; then
    nsc_ add operator --name "$OPERATOR" --sys $(alg) --generate-signing-key
    nsc_ edit operator --require-signing-keys
fi

TLS="$NATS_HOME/tls"
mkdir -p "$TLS"
if [ ! -f "$TLS/tls.crt" ]; then
    if [[ "$ADDRESS" =~ ^[0-9.]+$|: ]]; then san="IP:$ADDRESS"; else san="DNS:$ADDRESS"; fi
    openssl req -newkey rsa:2048 -nodes -subj "/CN=kubeedge-nats-ca" -keyout "$TLS/ca.key" -out "$TLS/ca.csr"
    openssl x509 -req -in "$TLS/ca.csr" -signkey "$TLS/ca.key" -days 3650 \
        -extfile <(echo "basicConstraints=critical,CA:TRUE") -out "$TLS/ca.crt"
    openssl req -newkey rsa:2048 -nodes -subj "/CN=kubeedge-nats" -keyout "$TLS/tls.key" -out "$TLS/tls.csr"
    openssl x509 -req -in "$TLS/tls.csr" -CA "$TLS/ca.crt" -CAkey "$TLS/ca.key" -CAcreateserial -days 825 \
        -extfile <(echo "subjectAltName=$san") -out "$TLS/tls.crt"
fi

# SPIFFE login for leaves: the AUTH account, its callout user, and the sentinel that sends logins to it
values=()
if [ -n "${SPIFFE_TRUST_DOMAIN:-}" ] && [ ! -f "$SPIFFE_ENV" ]; then
    {
        printf 'SPIFFE_TRUST_DOMAIN=%q\n' "$SPIFFE_TRUST_DOMAIN"
        printf 'BROKER_SPIFFE_ID=%q\n' "${BROKER_SPIFFE_ID:-spiffe://$SPIFFE_TRUST_DOMAIN/nats-broker}"
    } > "$SPIFFE_ENV"
fi
if [ -f "$SPIFFE_ENV" ]; then
    load_spiffe
    if [ ! -d "$CALLOUT_DIR" ]; then
        nsc_ add account --name AUTH $(alg)
        nsc_ edit account --name AUTH --sk generate
        signer=$(nsc_ describe account AUTH --field 'nats.signing_keys[0]' | tr -d '"')
        nsc_ add user -a AUTH -n callout -K "$signer" \
            --allow-sub '$SYS.REQ.USER.AUTH' --allow-pub '$SYS._INBOX.>'
        # every login without a JWT gets this user's JWT, so it may do nothing and works only for leaves
        nsc_ add user -a AUTH -n sentinel -K "$signer" --bearer --deny-pubsub '>'
        nsc_ edit user -a AUTH -n sentinel -K "$signer" --conn-type LEAFNODE
        nsc_ edit authcallout -a AUTH --curve generate \
            --auth-user "$(nsc_ describe user -a AUTH -n callout --field sub | tr -d '"')"
        mkdir -p "$CALLOUT_DIR.new/tenants"
        nsc_ describe account AUTH --field sub | tr -d '"' > "$CALLOUT_DIR.new/account"
        nsc_ generate creds -a AUTH -n callout > "$CALLOUT_DIR.new/callout.creds"
        export_key "$signer" "$CALLOUT_DIR.new/signer.nk"
        export_key "$(nsc_ describe account AUTH --field nats.authorization.xkey | tr -d '"')" "$CALLOUT_DIR.new/xkey.nk"
        mv "$CALLOUT_DIR.new" "$CALLOUT_DIR"
    fi
    sentinel=$(nsc_ describe user -a AUTH -n sentinel --raw | grep -v -- '---' | tr -d '\n ')
    socket=${SPIRE_AGENT_SOCKET:-/run/spire/agent-sockets/spire-agent.sock}
    verify='"optional"'
    if [ "${REQUIRE_LEAF_CERTIFICATE:-false}" = true ]; then verify=true; fi
    sed -e "s|@SENTINEL@|$sentinel|" -e "s|@SOCKET_DIR@|$(dirname "$socket")|" -e "s|@SOCKET@|$(basename "$socket")|g" \
        -e "s|@VERIFY@|$verify|" "$HERE/nats-spiffe-values.yaml" > "$NATS_HOME/spiffe-values.yaml"
    values=(-f "$NATS_HOME/spiffe-values.yaml")

    if [ ! -f "$NATS_HOME/broker-entry" ]; then
        : "${SPIRE_CLOUD_PARENT_ID:?set it to the SPIFFE ID of the SPIRE agents on the brokers nodes}"
        spire entry create -entryID nats-broker -parentID "$SPIRE_CLOUD_PARENT_ID" -spiffeID "$BROKER_SPIFFE_ID" \
            -dns nats-leaf.spiffe.internal -selector "k8s:ns:$NATS_NAMESPACE" \
            -selector k8s:pod-label:app.kubernetes.io/name:nats -selector k8s:pod-label:app.kubernetes.io/component:nats
        : > "$NATS_HOME/broker-entry"
        [ -n "${SPIRE_SERVER:-}" ] || echo "The brokers start only after that. This script waits for them."
    fi
fi

# operator part of the broker settings
config=$(nsc_ generate config --mem-resolver)
operator=$(awk '/^operator:/ {print $2}' <<<"$config")
system=$(awk '/^system_account:/ {print $2}' <<<"$config")
system_jwt=$(awk -v id="$system:" '$1 == id {print $2}' <<<"$config")
cat > "$NATS_HOME/operator-values.yaml" <<YAML
config:
  merge:
    operator: $operator
    system_account: $system
    resolver_preload:
      $system: $system_jwt
YAML

kubectl create namespace "$NATS_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f -
kubectl -n "$NATS_NAMESPACE" create secret tls nats-leaf-tls --cert "$TLS/tls.crt" --key "$TLS/tls.key" \
    --dry-run=client -o yaml | kubectl apply -f -
helm upgrade --install nats "${NATS_CHART:-nats}" ${NATS_CHART_REPO---repo https://nats-io.github.io/k8s/helm/charts/} \
    -n "$NATS_NAMESPACE" -f "$HERE/nats-values.yaml" -f "$NATS_HOME/operator-values.yaml" ${values[@]+"${values[@]}"} --wait --timeout 5m
if [ -f "$SPIFFE_ENV" ]; then
    push_account AUTH
    echo "Files for the auth callout service are in $CALLOUT_DIR"
fi
echo "Cloud brokers are ready. Next: setup-tenant.sh"
