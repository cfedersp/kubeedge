# NATS on the edge

By default the CloudCore chart runs a Mosquitto broker on each edge node. This directory sets up an
optional alternative: a [NATS](https://nats.io) leaf node on each edge node. It speaks MQTT 3.1.1, so
EdgeCore, mappers and devices keep their topics and the address `127.0.0.1:1883`.

| | Mosquitto (default) | NATS leaf |
| --- | --- | --- |
| Device messages | Stay on the node | Saved on the node, then copied to the cloud |
| While offline | The node keeps working | The node keeps working; messages are sent when the link returns |
| Logins | None | One JWT for each component on each node |
| Also needs | Nothing | A NATS cluster in the cloud, and keys to look after |
| MQTT versions | 3.1, 3.1.1 and 5 | 3.1.1 only |

In the cloud, messages from a node appear under `$hw.<site>.<node>.events...` in the stream `KE_ALL`.
A message sent to `$hw.<site>.<node>.events...` reaches that node as `$hw/events/...`.

## Before you start

- You need `nsc`, `kubectl`, `helm` and `openssl` on the machine that will hold the keys.
- EdgeCore must include the MQTT 3.1.1 setting in `edge/pkg/eventbus/common/util/common.go`. Without it,
  EdgeCore may not reconnect after its leaf restarts. `keadm join` copies EdgeCore from the
  installation image, so build and push one from this repository.
- The scripts write keys to `~/.kubeedge-nats`, or to `$NATS_HOME`. Back this directory up, keep it
  private, and never commit it.

## Once per cluster

```bash
build/nats/setup-cluster.sh <address>
```

`<address>` is the IP or DNS name that edge nodes will use. The leaf port is NodePort 30742. Change it,
and the storage size, in `nats-values.yaml`.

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

One CloudCore release runs leaves for one tenant.

To move one site at a time, keep `mosquitto.enable=true` and give `mosquitto.affinity` and
`natsLeaf.affinity` different nodes. Both use port 1883, so they cannot share a node.

## Once per node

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

3. Check that `/etc/kubeedge/pki/nats` holds five files, because `keadm` reports success even if the
   post-run script fails. Then delete `/root/nats-files`.

MQTT mappers log in with any user name and the contents of `/etc/kubeedge/pki/nats/mapper.jwt` as the
password.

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

3. To join again, issue new files with a suffix, `setup-node.sh tenant-1 plant-a edge-1 v2`, and repeat the
   join. Then recreate the node's Device resources, because KubeEdge may not resend them.

After an outage longer than about a minute, the copy to the cloud can take up to two minutes to resume,
because the cloud stream waits longer between retries. Messages are kept on the node until then.

An offline node accepts a revoked login until it is back online and has loaded the change.
