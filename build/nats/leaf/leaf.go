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

package main

import (
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"sync/atomic"
	"time"

	"github.com/nats-io/nats-server/v2/server"
	"github.com/spiffe/go-spiffe/v2/bundle/x509bundle"
	"github.com/spiffe/go-spiffe/v2/spiffeid"
	"github.com/spiffe/go-spiffe/v2/spiffetls/tlsconfig"
	"github.com/spiffe/go-spiffe/v2/svid/x509svid"
	"github.com/spiffe/go-spiffe/v2/workloadapi"
)

// leaf is the running NATS server and what is needed to reload it.
type leaf struct {
	config string
	tls    *tls.Config
	server *server.Server
}

// options reads the configuration file and gives every leaf remote the SPIFFE TLS settings.
func (l *leaf) options() (*server.Options, error) {
	opts, err := server.ProcessConfigFile(l.config)
	if err != nil {
		return nil, err
	}
	// nats-server would handle SIGHUP by reading the file again without our TLS settings.
	opts.NoSigs = true
	if len(opts.LeafNode.Remotes) == 0 {
		return nil, fmt.Errorf("%s has no leafnodes remote", l.config)
	}
	for _, remote := range opts.LeafNode.Remotes {
		if remote.Credentials != "" || remote.Nkey != "" {
			return nil, fmt.Errorf("%s: a leafnodes remote has NATS credentials, but logs in with SPIFFE", l.config)
		}
		remote.TLS = true
		remote.TLSConfig = l.tls.Clone()
	}
	return opts, nil
}

func (l *leaf) start() error {
	opts, err := l.options()
	if err != nil {
		return err
	}
	if l.server, err = server.NewServer(opts); err != nil {
		return err
	}
	l.server.ConfigureLogger()
	l.server.Start()
	if !l.server.Running() {
		return errors.New("the NATS server did not start")
	}
	return nil
}

func (l *leaf) reload() error {
	opts, err := l.options()
	if err != nil {
		return err
	}
	return l.server.ReloadOptions(opts)
}

// clientTLS presents the leaf's own certificate and accepts only the broker's exact SPIFFE ID.
func clientTLS(source x509Source, broker spiffeid.ID, serverName string) *tls.Config {
	config := tlsconfig.MTLSClientConfig(source, source, tlsconfig.AuthorizeID(broker))
	config.ServerName = serverName
	return config
}

type x509Source interface {
	x509svid.Source
	x509bundle.Source
}

var errNoCertificate = errors.New("no SPIFFE certificate yet: waiting for the SPIRE agent")

// lazySource is an x509Source that returns an error until the SPIRE agent has issued the first
// certificate. workloadapi.NewX509Source blocks until then, which would delay local MQTT. The leaf
// keeps trying to connect to the cloud, so it logs in as soon as the certificate is there.
// The private key stays in memory.
type lazySource struct {
	source atomic.Pointer[workloadapi.X509Source]
}

// open waits for the first certificate. After that, the X509Source follows renewals by itself.
func (s *lazySource) open(ctx context.Context, info, warn func(string, ...any)) {
	for {
		source, err := workloadapi.NewX509Source(ctx)
		if err == nil {
			s.source.Store(source)
			if svid, err := source.GetX509SVID(); err == nil {
				info("Got SPIFFE certificate for %s", svid.ID)
			}
			return
		}
		warn("Cannot get a SPIFFE certificate, trying again: %v", err)
		select {
		case <-ctx.Done():
			return
		case <-time.After(5 * time.Second):
		}
	}
}

func (s *lazySource) GetX509SVID() (*x509svid.SVID, error) {
	source := s.source.Load()
	if source == nil {
		return nil, errNoCertificate
	}
	svid, err := source.GetX509SVID()
	if err != nil {
		return nil, fmt.Errorf("SPIFFE certificate: %w", err)
	}
	return svid, nil
}

func (s *lazySource) GetX509BundleForTrustDomain(td spiffeid.TrustDomain) (*x509bundle.Bundle, error) {
	source := s.source.Load()
	if source == nil {
		return nil, errNoCertificate
	}
	return source.GetX509BundleForTrustDomain(td)
}
