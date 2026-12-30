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

// Package testcallout is a small NATS auth callout service, for tests only. It shows what the leaf's
// SPIFFE login expects from the real service; build/nats/README.md describes that contract.
package testcallout

import (
	"crypto/x509"
	"encoding/pem"
	"errors"
	"fmt"
	"regexp"
	"slices"
	"time"

	"github.com/nats-io/jwt/v2"
	"github.com/nats-io/nats.go"
	"github.com/nats-io/nkeys"
)

// Tenant is what the callout needs to place a leaf in one tenant's account.
type Tenant struct {
	Account string        // public key of the account
	LeafKey nkeys.KeyPair // signing key of the account's "leaf" role
}

// Callout answers the brokers' login requests.
type Callout struct {
	TrustDomain string
	Account     string                                // public key of the AUTH account
	Signer      nkeys.KeyPair                         // the AUTH account's key, or one of its unscoped signing keys
	XKey        nkeys.KeyPair                         // decrypts requests
	Tenant      func(name string) (Tenant, error)     // looks up a tenant by account name
	Refused     func() []string                       // SPIFFE IDs that may not log in
	Log         func(format string, arguments ...any) // never gets keys or JWTs
}

// Serve subscribes the callout. The connection must use the callout's own user in the AUTH account.
func (c *Callout) Serve(nc *nats.Conn) (*nats.Subscription, error) {
	return nc.QueueSubscribe("$SYS.REQ.USER.AUTH", "callout", c.handle)
}

func (c *Callout) handle(m *nats.Msg) {
	serverXKey := m.Header.Get("Nats-Server-Xkey")
	data, err := c.XKey.Open(m.Data, serverXKey)
	if err != nil {
		c.Log("cannot decrypt a request: %v", err)
		return
	}
	request, err := jwt.DecodeAuthorizationRequestClaims(string(data))
	if err != nil {
		c.Log("cannot decode a request: %v", err)
		return
	}
	response := jwt.NewAuthorizationResponseClaims(request.UserNkey)
	response.Audience = request.Server.ID
	response.IssuerAccount = c.Account
	id, user, err := c.login(request)
	if err != nil {
		c.Log("refused %q: %v", id, err)
		response.Error = err.Error()
	} else {
		c.Log("accepted %q", id)
		response.Jwt = user
	}
	token, err := response.Encode(c.Signer)
	if err != nil {
		c.Log("cannot sign a response: %v", err)
		return
	}
	sealed, err := c.XKey.Seal([]byte(token), serverXKey)
	if err != nil {
		c.Log("cannot encrypt a response: %v", err)
		return
	}
	if err := m.Respond(sealed); err != nil {
		c.Log("cannot respond: %v", err)
	}
}

func (c *Callout) login(request *jwt.AuthorizationRequestClaims) (id, token string, err error) {
	// Only chains that the broker verified count. An unverified certificate proves nothing.
	if request.TLS == nil || len(request.TLS.VerifiedChains) == 0 || len(request.TLS.VerifiedChains[0]) == 0 {
		return "", "", errors.New("no verified certificate")
	}
	block, _ := pem.Decode([]byte(request.TLS.VerifiedChains[0][0]))
	if block == nil {
		return "", "", errors.New("the certificate is not PEM")
	}
	cert, err := x509.ParseCertificate(block.Bytes)
	if err != nil {
		return "", "", err
	}
	if len(cert.URIs) != 1 {
		return "", "", errors.New("the certificate must have one URI")
	}
	id = cert.URIs[0].String()
	parts := regexp.MustCompile(`^spiffe://` + regexp.QuoteMeta(c.TrustDomain) + `/edge/([a-z0-9-]+)/([a-z0-9-]+)/([a-z0-9-]+)$`).FindStringSubmatch(id)
	if parts == nil {
		return id, "", errors.New("not the ID of an edge node")
	}
	if slices.Contains(c.Refused(), id) {
		return id, "", errors.New("the ID is on the refuse list")
	}
	tenant, err := c.Tenant(parts[1])
	if err != nil {
		return id, "", fmt.Errorf("unknown tenant: %w", err)
	}
	user := jwt.NewUserClaims(request.UserNkey)
	user.Name = id
	user.IssuerAccount = tenant.Account
	user.Tags.Add("site:"+parts[2], "node:"+parts[3], "domain:"+parts[3])
	user.UserPermissionLimits = jwt.UserPermissionLimits{} // the "leaf" role sets the permissions
	user.Expires = cert.NotAfter.Truncate(time.Second).Unix()
	token, err = user.Encode(tenant.LeafKey)
	return id, token, err
}
