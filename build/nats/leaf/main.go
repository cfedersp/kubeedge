/*
Copyright 2026 The KubeEdge Authors.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

// nats-leaf is a NATS server for edge nodes. It is nats-server with one difference: the leaf's link to
// the cloud brokers logs in with the node's SPIFFE certificate instead of a credentials file.
package main

import (
	"context"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"syscall"

	"github.com/spiffe/go-spiffe/v2/spiffeid"
)

func main() {
	config := flag.String("c", "/etc/nats/leaf.conf", "nats-server configuration file")
	brokerID := flag.String("broker-id", os.Getenv("BROKER_SPIFFE_ID"), "exact SPIFFE ID of the cloud brokers")
	serverName := flag.String("server-name", os.Getenv("BROKER_SERVER_NAME"), "TLS server name that selects the brokers' SPIFFE certificate")
	flag.Parse()
	if err := run(*config, *brokerID, *serverName); err != nil {
		fmt.Fprintln(os.Stderr, "nats-leaf:", err)
		os.Exit(1)
	}
}

func run(config, brokerID, serverName string) error {
	id, err := spiffeid.FromString(brokerID)
	if err != nil {
		return fmt.Errorf("broker SPIFFE ID %q: %w", brokerID, err)
	}

	// Listen for signals before the server writes its pid file, which is when the reloader starts to send them.
	signals := make(chan os.Signal, 4)
	signal.Notify(signals, syscall.SIGHUP, syscall.SIGINT, syscall.SIGTERM)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	source := &lazySource{}
	leaf := &leaf{config: config, tls: clientTLS(source, id, serverName)}
	if err := leaf.start(); err != nil {
		return err
	}
	// The agent's socket comes from SPIFFE_ENDPOINT_SOCKET. Local MQTT does not wait for it.
	go source.open(ctx, leaf.server.Noticef, leaf.server.Warnf)

	go func() {
		for sig := range signals {
			if sig != syscall.SIGHUP {
				leaf.server.Noticef("Stopping on signal %s", sig)
				leaf.server.Shutdown()
				return
			}
			if err := leaf.reload(); err != nil {
				leaf.server.Errorf("Failed to reload %s: %v", config, err)
			}
		}
	}()
	leaf.server.WaitForShutdown()
	return nil
}
