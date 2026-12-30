#!/usr/bin/env bash
# Once per cluster: create the NATS operator, a TLS certificate and three cloud brokers.
# Usage: setup-cluster.sh <address>
#   <address>  IP or DNS name that edge nodes use to reach the leaf port
# To use your own certificate, put ca.crt, tls.crt and tls.key in $NATS_HOME/tls first.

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
    -n "$NATS_NAMESPACE" -f "$HERE/nats-values.yaml" -f "$NATS_HOME/operator-values.yaml" --wait --timeout 5m
echo "Cloud brokers are ready. Next: setup-tenant.sh"
