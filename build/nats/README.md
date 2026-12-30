# NATS on the edge

By default the CloudCore chart runs a Mosquitto broker on each edge node. This directory sets up an
optional alternative: a [NATS](https://nats.io) leaf node on each edge node. It speaks MQTT 3.1.1, so
EdgeCore, mappers and devices keep their topics and the address `127.0.0.1:1883`.

| | Mosquitto (default) | NATS leaf |
| --- | --- | --- |
| Device messages | Stay on the node | Saved on the node, then copied to the cloud |
| While offline | The node keeps working | The node keeps working; messages are sent when the link returns |
| Logins | None | One JWT for each component on each node. The link to the cloud can use SPIFFE instead |
| Also needs | Nothing | A NATS cluster in the cloud, and keys to look after |
| MQTT versions | 3.1, 3.1.1 and 5 | 3.1.1 only |

In the cloud, messages from a node appear under `$hw.<site>.<node>.events...` in the stream `KE_ALL`.
A message sent to `$hw.<site>.<node>.events...` reaches that node as `$hw/events/...`.

## Two ways to log in to the cloud

The chart value `natsLeaf.auth` sets how the leaves of a CloudCore release log in to the cloud brokers.

| | `jwt` (default) | `spiffe` |
| --- | --- | --- |
| Login | A JWT file on the node, `leaf.creds`, that does not expire | A short-lived certificate from the node's SPIRE agent |
| Also needs | Nothing | A SPIRE server, a SPIRE agent on each node and broker, and an auth callout service |
| To remove a node | Revoke its JWTs | Remove its SPIRE entry, and have the callout refuse its ID |

EdgeCore, mappers and the container that creates the streams use JWT files in both modes. They log in only
inside the node, so they must work offline.

Both kinds of leaf use the same port. The brokers check a certificate when a leaf sends one
(`verify: "optional"`), because a leaf in jwt mode has none. A leaf with neither a certificate nor a JWT is
refused by the callout. When no leaf uses a JWT any more, run `setup-cluster.sh` again with
`REQUIRE_LEAF_CERTIFICATE=true` to refuse it earlier.

## Before you start

- You need `nsc`, `kubectl`, `helm` and `openssl` on the machine that will hold the keys.
- EdgeCore must include the MQTT 3.1.1 setting in `edge/pkg/eventbus/common/util/common.go`. Without it,
  EdgeCore may not reconnect after its leaf restarts. `keadm join` copies EdgeCore from the
  installation image, so build and push one from this repository.
- The scripts write keys to `~/.kubeedge-nats`, or to `$NATS_HOME`. Back this directory up, keep it
  private, and never commit it.

For SPIFFE login you also need:

- `jq` and `nats` on the machine that holds the keys.
- A SPIRE server that the nodes can reach, and a SPIRE agent with the `k8s` workload attestor on the
  brokers' nodes.
- The leaf image, built from this repository:

  ```bash
  docker buildx build --platform linux/amd64,linux/arm64 -t <registry>/nats-leaf:<tag> --push build/nats/leaf
  ```

- An auth callout service that follows [this contract](#what-the-auth-callout-must-do).

## Once per cluster

```bash
build/nats/setup-cluster.sh <address>
```

`<address>` is the IP or DNS name that edge nodes will use. The leaf port is NodePort 30742. Change it,
and the storage size, in `nats-values.yaml`.

For SPIFFE login, use this instead. You can also run it later, on a cluster that is already set up. Then run
`setup-tenant.sh` again for each tenant.

```bash
export SPIRE_SERVER="kubectl -n spire exec spire-server-0 -- spire-server"
SPIFFE_TRUST_DOMAIN=example.org SPIRE_CLOUD_PARENT_ID=<SPIFFE ID of the brokers' SPIRE agents> \
  build/nats/setup-cluster.sh <address>
```

`SPIRE_SERVER` is the command that runs `spire-server` for you. Without it, the scripts print the commands
for you to run. Set `SPIRE_AGENT_SOCKET` if the agents' socket is not
`/run/spire/agent-sockets/spire-agent.sock`.

The script gives the brokers a SPIRE certificate, which they renew without dropping connections. It also
creates the `AUTH` account and writes the callout's files to `~/.kubeedge-nats/callout`:

| File | What it is |
| --- | --- |
| `account` | Public key of the `AUTH` account |
| `callout.creds` | The callout's own login to the brokers |
| `signer.nk` | Key that signs the callout's answers |
| `xkey.nk` | Key that decrypts the brokers' requests |
| `tenants/<tenant>/account` | Public key of the tenant's account, written by `setup-tenant.sh` |
| `tenants/<tenant>/leaf.nk` | Key of the tenant's `leaf` role, written by `setup-tenant.sh` |

Give the callout these files and no others. Start it before the first leaf joins.

## Once per tenant

```bash
build/nats/setup-tenant.sh tenant-1 "plant.>"
```

The subjects after the tenant name are the tenant's own, if its applications use NATS or MQTT through the
leaves. Cloud applications can read device messages. To let them send device messages to nodes too, put
`ALLOW_COMMANDS=true` in front of the command. The script ends by printing the settings for the CloudCore chart. Use them to turn on the leaf:

```bash
helm upgrade --install cloudcore manifests/charts/cloudcore -n kubeedge --create-namespace \
  --set cloudCore.modules.cloudHub.advertiseAddress[0]=<cloudcore address> \
  --set mosquitto.enable=false \
  --set natsLeaf.enable=true \
  ...
```

One CloudCore release runs leaves for one tenant, all with the same `natsLeaf.auth`.

For SPIFFE login, the script also prints `natsLeaf.auth=spiffe` and the brokers' SPIFFE ID, which replace
`natsLeaf.caCert`. Set `natsLeaf.spiffe.image.repository` and `natsLeaf.spiffe.image.tag` to the leaf image that
you built, and `natsLeaf.spiffe.agentSocket` if the agent's socket on the nodes is not `/run/spire/agent.sock`.

To move one site at a time, keep `mosquitto.enable=true` and give `mosquitto.affinity` and
`natsLeaf.affinity` different nodes. Both use port 1883, so they cannot share a node.

## Once per node

For SPIFFE login, put `LEAF_AUTH=spiffe` in front of `setup-node.sh` in step 1, and start the node's SPIRE agent
before step 2. See [the SPIRE agent on a node](#the-spire-agent-on-a-node).

1. Issue the node's files, then copy the directory it prints to `/root/nats-files` on the node.

   ```bash
   build/nats/setup-node.sh tenant-1 plant-a edge-1
   ```

2. Copy `place-node-files.sh` to the node, and join:

   ```bash
   keadm join -e <cloudcore address>:<port> -i edge-1 -t <token> \
     --image-repository <registry> --kubeedge-version <version> \
     --set modules.eventBus.mqttUsername=jwt \
     --set modules.eventBus.mqttPassword="$(cat /root/nats-files/edgecore.jwt)" \
     --post-run=/root/place-node-files.sh
   ```

3. Check that `/etc/kubeedge/pki/nats` holds five files, or four with SPIFFE login, which has no `leaf.creds`.
   `keadm` reports success even if the post-run script fails. Then delete `/root/nats-files`.

MQTT mappers log in with any user name and the contents of `/etc/kubeedge/pki/nats/mapper.jwt` as the
password.

### The SPIRE agent on a node

Run the agent as a service on the host, not as a pod. `setup-node.sh` writes a join token for it to the file
`join-token`. The token works once, within an hour. To use an agent that has already joined, pass its ID as
`AGENT_ID`. The agent needs these settings:

```hcl
agent {
  socket_path = "/run/spire/agent.sock"
  join_token  = "<contents of join-token>"
  # and the usual server_address, server_port, trust_domain, trust_bundle_path and data_dir
}
plugins {
  NodeAttestor "join_token" { plugin_data {} }
  KeyManager "disk" { plugin_data { directory = "<data_dir>" } }
  # EdgeCore takes the kubelet's place and answers on this port, on 127.0.0.1 only
  WorkloadAttestor "k8s" { plugin_data { kubelet_read_only_port = 10350 } }
}
```

The node's SPIRE entry matches the namespace, the label `k8s-app: nats-leaf` and the container name `nats`.
Another container in the same pod does not get the leaf's certificate, and neither does a pod in another
namespace. Anyone who can create pods in the `kubeedge` namespace, or who is root on the node, can get it.

An agent that joined with a token cannot join again by itself. If the node is offline for longer than the
SPIRE server's `agent_ttl`, the agent needs a new token. Set `agent_ttl` longer than the longest outage that
you expect. Until then the node keeps working and keeps its messages, but does not send them.

## Once per cloud application

```bash
nsc -H ~/.kubeedge-nats/nsc add user -a tenant-1 -n app-1 -K app
nsc -H ~/.kubeedge-nats/nsc generate creds -a tenant-1 -n app-1 > app-1.creds
```

The application connects to `nats://nats.nats:4222` in the cluster with this file.

## Remove a node, or join it again

1. On the node, run `keadm reset edge`. **Do not run it on a machine that also runs ordinary Kubernetes
   pods**, because it clears `/var/lib/kubelet`. Unsent messages stay in `/var/lib/nats-leaf`; delete that
   directory if the node is leaving for good.
2. Revoke its logins:

   ```bash
   build/nats/remove-node.sh tenant-1 edge-1               # leaving for good
   REJOIN=true build/nats/remove-node.sh tenant-1 edge-1   # joining again
   ```

   With SPIFFE login, the script removes the node's SPIRE entry and bans its agent. It prints the node's ID and
   waits until you have added the ID to the callout's refuse list. Then it disconnects the leaf, and checks
   that the leaf stays away. The order matters: the leaf still holds a certificate until it expires, so
   without the refuse list it would connect again within a second. Keep the ID on the list for at least the
   lifetime of a certificate.

   The script finds the leaf by its node name, which the leaf itself reports. If the node may be in the wrong
   hands, use `KICK_ALL=true` to disconnect all leaves of the tenant. The others connect again at once.

3. To join again, issue new files with a suffix, `setup-node.sh tenant-1 plant-a edge-1 v2`, and repeat the
   join. Then recreate the node's Device resources, because KubeEdge may not resend them.

After an outage longer than about a minute, the copy to the cloud can take up to two minutes to resume,
because the cloud stream waits longer between retries. Messages are kept on the node until then.

An offline node accepts a revoked login until it is back online and has loaded the change.

## How SPIFFE login works

1. The leaf gets its certificate from the SPIRE agent, over the agent's socket. The key stays in memory.
2. It connects to the brokers' leaf port with mutual TLS and sends no JWT. It accepts only the exact SPIFFE ID
   in `natsLeaf.spiffe.brokerID`. The brokers check its certificate against SPIRE's CA.
3. The brokers' `default_sentinel` hands a login without a JWT to the auth callout. It works for leaves only.
4. The callout answers with a user JWT for the tenant's `leaf` role. The JWT expires with the certificate, so
   the leaf connects again each time a certificate expires. That takes about a second, and no message is lost.

Without a certificate, for example after a power cut with the internet down, the leaf starts and serves
local MQTT. It connects when the agent has a certificate.

The leaf port has two server certificates. A leaf in spiffe mode asks for the name
`nats-leaf.spiffe.internal` and gets the SPIRE one. Other leaves get the one that `setup-cluster.sh` made.

### What the auth callout must do

- Connect with `callout.creds`, answer requests on `$SYS.REQ.USER.AUTH`, and use `xkey.nk` to decrypt requests and
  encrypt answers. Sign answers with `signer.nk`, with `account` as the issuer account.
- Read the SPIFFE ID from the first certificate of a chain in `client_tls.verified_chains`. Refuse a request that
  has no verified chain, because the brokers also pass on logins without a certificate.
- Accept only `spiffe://<trust domain>/edge/<tenant>/<site>/<node>`. Each part uses only a-z, 0-9 and `-`. The node
  is the node name with dots changed to `-`, and the tenant is the NATS account's name.
- Sign the user JWT with `tenants/<tenant>/leaf.nk` and set `tenants/<tenant>/account` as its issuer account. Give
  it the tags `site:<site>`, `node:<node>` and `domain:<node>`, no permissions of its own, and an expiry no later
  than the certificate's.
- Refuse the IDs on its refuse list.

`leaf/testcallout` is a small example of this for tests. Do not run it in production.

### Tests

```bash
cd build/nats/leaf && GOWORK=off go test ./...
```
