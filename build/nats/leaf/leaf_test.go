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
	"crypto"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"errors"
	"fmt"
	"maps"
	"math/big"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"sync/atomic"
	"testing"
	"time"

	"github.com/nats-io/jwt/v2"
	"github.com/nats-io/nats-server/v2/server"
	"github.com/nats-io/nats.go"
	"github.com/nats-io/nkeys"
	"github.com/spiffe/go-spiffe/v2/bundle/x509bundle"
	"github.com/spiffe/go-spiffe/v2/spiffeid"
	"github.com/spiffe/go-spiffe/v2/svid/x509svid"

	"github.com/kubeedge/kubeedge/build/nats/leaf/testcallout"
)

const (
	brokerID   = "spiffe://edge.test/nats-broker"
	brokerName = "nats-leaf.spiffe.internal"
)

func must[T any](v T, err error) T {
	if err != nil {
		panic(err)
	}
	return v
}

func freePort() int {
	l := must(net.Listen("tcp", "127.0.0.1:0"))
	defer l.Close()
	return l.Addr().(*net.TCPAddr).Port
}

// ca is a certificate authority: SPIRE's, or the one that signs the brokers' ordinary certificate.
type ca struct {
	cert *x509.Certificate
	key  crypto.Signer
}

func newCA() *ca {
	key := must(ecdsa.GenerateKey(elliptic.P256(), rand.Reader))
	template := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "ca"}, NotBefore: time.Now().Add(-time.Minute),
		NotAfter: time.Now().Add(time.Hour), IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign}
	der := must(x509.CreateCertificate(rand.Reader, template, template, key.Public(), key))
	return &ca{must(x509.ParseCertificate(der)), key}
}

func (a *ca) issue(id string, life time.Duration, dns ...string) (*x509.Certificate, crypto.Signer) {
	key := must(ecdsa.GenerateKey(elliptic.P256(), rand.Reader))
	template := &x509.Certificate{SerialNumber: big.NewInt(time.Now().UnixNano()), NotBefore: time.Now().Add(-time.Minute), NotAfter: time.Now().Add(life),
		KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth, x509.ExtKeyUsageClientAuth}, DNSNames: dns}
	if id != "" {
		template.URIs = []*url.URL{must(url.Parse(id))}
	} else {
		template.IPAddresses = []net.IP{net.IPv4(127, 0, 0, 1)}
	}
	der := must(x509.CreateCertificate(rand.Reader, template, a.cert, key.Public(), a.key))
	return must(x509.ParseCertificate(der)), key
}

func writePEM(file, kind string, der []byte) string {
	if err := os.WriteFile(file, pem.EncodeToMemory(&pem.Block{Type: kind, Bytes: der}), 0o600); err != nil {
		panic(err)
	}
	return file
}

// agent stands in for the SPIRE agent. Without an ID it has no certificate to give.
type agent struct {
	signer *ca // signs the leaf's certificate
	trust  *ca // the leaf's trust bundle
	id     atomic.Pointer[string]
	life   time.Duration
}

func (a *agent) set(id string) { a.id.Store(&id) }

func (a *agent) GetX509SVID() (*x509svid.SVID, error) {
	id := a.id.Load()
	if id == nil {
		return nil, errNoCertificate
	}
	cert, key := a.signer.issue(*id, a.life)
	return &x509svid.SVID{ID: must(spiffeid.FromString(*id)), Certificates: []*x509.Certificate{cert}, PrivateKey: key}, nil
}

func (a *agent) GetX509BundleForTrustDomain(td spiffeid.TrustDomain) (*x509bundle.Bundle, error) {
	if a.id.Load() == nil {
		return nil, errNoCertificate
	}
	return x509bundle.FromX509Authorities(td, []*x509.Certificate{a.trust.cert}), nil
}

type account struct {
	name, public string
	key, leafKey nkeys.KeyPair
	jwt          string
}

// cloud is one broker that accepts both kinds of leaf on one port, and the stand-in callout.
type cloud struct {
	t               *testing.T
	dir             string
	broker          *server.Server
	spire, ordinary *ca
	tenants         map[string]*account
	operator        string
	auth, system    *account
	leafPort        int
	refused         atomic.Pointer[[]string]
}

func (c *cloud) userOf(a *account, change func(*jwt.UserClaims)) (string, nkeys.KeyPair) {
	key := must(nkeys.CreateUser())
	user := jwt.NewUserClaims(must(key.PublicKey()))
	signer := a.key
	if change != nil {
		change(user)
		if user.IssuerAccount != "" {
			signer = a.leafKey
		}
	}
	return must(user.Encode(signer)), key
}

func (c *cloud) credentials(a *account, change func(*jwt.UserClaims)) string {
	token, key := c.userOf(a, change)
	file := filepath.Join(c.dir, must(key.PublicKey())+".creds")
	if err := os.WriteFile(file, must(jwt.FormatUserConfig(token, must(key.Seed()))), 0o600); err != nil {
		c.t.Fatal(err)
	}
	return file
}

func startCloud(t *testing.T) *cloud {
	c := &cloud{t: t, dir: t.TempDir(), leafPort: freePort(), spire: newCA(), ordinary: newCA(), tenants: map[string]*account{}}
	c.refused.Store(&[]string{})
	operatorKey := must(nkeys.CreateOperator())
	newAccount := func(name string, change func(*account, *jwt.AccountClaims)) *account {
		a := &account{name: name, key: must(nkeys.CreateAccount())}
		a.public = must(a.key.PublicKey())
		claims := jwt.NewAccountClaims(a.public)
		claims.Name = name
		if change != nil {
			change(a, claims)
		}
		a.jwt = must(claims.Encode(operatorKey))
		return a
	}
	c.system = newAccount("SYS", nil)
	for _, name := range []string{"tenant-1", "tenant-2"} {
		c.tenants[name] = newAccount(name, func(a *account, claims *jwt.AccountClaims) {
			a.leafKey = must(nkeys.CreateAccount())
			// the same shape as the "leaf" role in setup-tenant.sh
			role := jwt.NewUserScope()
			role.Key, role.Role = must(a.leafKey.PublicKey()), "leaf"
			role.Template.AllowedConnectionTypes.Add(jwt.ConnectionTypeLeafnode)
			role.Template.Pub.Allow.Add("$hw.{{tag(site)}}.{{tag(node)}}.>", "_INBOX.>")
			role.Template.Sub.Allow.Add("$hw.{{tag(site)}}.{{tag(node)}}.>", "$JS.{{tag(domain)}}.API.>", "_INBOX.>")
			claims.SigningKeys.AddScopedSigner(role)
			claims.Limits.JetStreamLimits = jwt.JetStreamLimits{MemoryStorage: -1, DiskStorage: -1, Streams: -1, Consumer: -1}
		})
	}
	operator := jwt.NewOperatorClaims(must(operatorKey.PublicKey()))
	operator.SystemAccount = c.system.public
	c.operator = must(operator.Encode(operatorKey))

	xkey, calloutKey := must(nkeys.CreateCurveKeys()), must(nkeys.CreateUser())
	c.auth = newAccount("AUTH", func(_ *account, claims *jwt.AccountClaims) {
		claims.Authorization.AuthUsers.Add(must(calloutKey.PublicKey()))
		claims.Authorization.AllowedAccounts.Add(c.tenants["tenant-1"].public, c.tenants["tenant-2"].public)
		claims.Authorization.XKey = must(xkey.PublicKey())
	})
	calloutJWT := must(jwt.NewUserClaims(must(calloutKey.PublicKey())).Encode(c.auth.key))
	sentinel, _ := c.userOf(c.auth, func(u *jwt.UserClaims) {
		u.BearerToken = true
		u.AllowedConnectionTypes.Add(jwt.ConnectionTypeLeafnode)
		u.Pub.Deny.Add(">")
		u.Sub.Deny.Add(">")
	})

	pair := func(name string, cert *x509.Certificate, key crypto.Signer) string {
		return fmt.Sprintf("{cert_file: %q, key_file: %q}", writePEM(filepath.Join(c.dir, name+".crt"), "CERTIFICATE", cert.Raw),
			writePEM(filepath.Join(c.dir, name+".key"), "PRIVATE KEY", must(x509.MarshalPKCS8PrivateKey(key))))
	}
	ordinaryCert, ordinaryKey := c.ordinary.issue("", time.Hour)
	spiffeCert, spiffeKey := c.spire.issue(brokerID, time.Hour, brokerName)
	config := filepath.Join(c.dir, "broker.conf")
	preload := ""
	for _, a := range []*account{c.system, c.auth, c.tenants["tenant-1"], c.tenants["tenant-2"]} {
		preload += a.public + ": " + a.jwt + "\n"
	}
	if err := os.WriteFile(config, []byte(fmt.Sprintf(`
		server_name: hub
		listen: "127.0.0.1:-1"
		operator: %s
		system_account: %s
		resolver: MEMORY
		resolver_preload: { %s }
		default_sentinel: %s
		leafnodes {
			listen: "127.0.0.1:%d"
			tls { certs: [%s, %s], ca_file: %q, verify: "optional" }
		}`, c.operator, c.system.public, preload, sentinel, c.leafPort, pair("ordinary", ordinaryCert, ordinaryKey), pair("spiffe", spiffeCert, spiffeKey),
		writePEM(filepath.Join(c.dir, "spire-ca.crt"), "CERTIFICATE", c.spire.cert.Raw))), 0o600); err != nil {
		t.Fatal(err)
	}
	opts := must(server.ProcessConfigFile(config))
	opts.NoSigs = true
	c.broker = must(server.NewServer(opts))
	c.broker.Start()
	t.Cleanup(c.broker.Shutdown)
	if !c.broker.ReadyForConnections(5 * time.Second) {
		t.Fatal("broker did not start")
	}

	nc := must(nats.Connect(c.broker.ClientURL(), nats.UserJWTAndSeed(calloutJWT, string(must(calloutKey.Seed())))))
	t.Cleanup(nc.Close)
	service := &testcallout.Callout{TrustDomain: "edge.test", Account: c.auth.public, Signer: c.auth.key, XKey: xkey, Log: t.Logf,
		Refused: func() []string { return *c.refused.Load() },
		Tenant: func(name string) (testcallout.Tenant, error) {
			if a := c.tenants[name]; a != nil {
				return testcallout.Tenant{Account: a.public, LeafKey: a.leafKey}, nil
			}
			return testcallout.Tenant{}, errors.New(name)
		}}
	must(service.Serve(nc))
	if err := nc.Flush(); err != nil {
		t.Fatal(err)
	}
	return c
}

// leafConfig writes the same settings as the chart's leaf.conf.
func (c *cloud) leafConfig(node, tenant, remote string) string {
	mqttPort := freePort()
	dir := c.t.TempDir()
	c.writeAuth(dir, "")
	config := filepath.Join(dir, "leaf.conf")
	leafURL := fmt.Sprintf("tls://127.0.0.1:%d", c.leafPort)
	if err := os.WriteFile(config, []byte(fmt.Sprintf(`
		include auth.conf
		server_name: %s
		listen: "127.0.0.1:-1"
		mqtt { listen: "127.0.0.1:%d", js_domain: %s }
		jetstream { store_dir: %q, domain: %s }
		leafnodes { reconnect: "100ms", remotes: [ { url: %q, account: %s, %s } ] }`,
		node, mqttPort, node, filepath.Join(dir, "data"), node, leafURL, c.tenants[tenant].public, remote)), 0o600); err != nil {
		c.t.Fatal(err)
	}
	return config
}

func (c *cloud) writeAuth(dir, extra string) {
	preload := ""
	for _, a := range append(slices.Collect(maps.Values(c.tenants)), c.system) {
		preload += a.public + ": " + a.jwt + "\n"
	}
	if err := os.WriteFile(filepath.Join(dir, "auth.conf"), []byte(fmt.Sprintf("operator: %s\nsystem_account: %s\nresolver: MEMORY\nresolver_preload: { %s }\n%s",
		c.operator, c.system.public, preload, extra)), 0o600); err != nil {
		c.t.Fatal(err)
	}
}

func (c *cloud) startLeaf(node, tenant string, source x509Source) *leaf {
	l := &leaf{config: c.leafConfig(node, tenant, ""), tls: clientTLS(source, spiffeid.RequireFromString(brokerID), brokerName)}
	if err := l.start(); err != nil {
		c.t.Fatal(err)
	}
	c.t.Cleanup(l.server.Shutdown)
	return l
}

func (c *cloud) agent(id string) *agent {
	a := &agent{signer: c.spire, trust: c.spire, life: time.Hour}
	if id != "" {
		a.set(id)
	}
	return a
}

func (c *cloud) client(url string, tenant string) *nats.Conn {
	nc, err := nats.Connect(url, nats.UserCredentials(c.credentials(c.tenants[tenant], nil)))
	if err != nil {
		c.t.Fatal(err)
	}
	c.t.Cleanup(nc.Close)
	return nc
}

func connected(l *leaf, want bool, wait time.Duration) bool {
	for end := time.Now().Add(wait); time.Now().Before(end); time.Sleep(20 * time.Millisecond) {
		if (l.server.NumLeafNodes() == 1) == want {
			return true
		}
	}
	return false
}

func receives(sub *nats.Subscription, wait time.Duration) string {
	m, err := sub.NextMsg(wait)
	if err != nil {
		return ""
	}
	return m.Subject
}

func TestLoginAndPermissions(t *testing.T) {
	c := startCloud(t)
	one := c.startLeaf("node-1", "tenant-1", c.agent("spiffe://edge.test/edge/tenant-1/site-a/node-1"))
	two := c.startLeaf("node-1", "tenant-2", c.agent("spiffe://edge.test/edge/tenant-2/site-a/node-1"))
	if !connected(one, true, 5*time.Second) || !connected(two, true, 5*time.Second) {
		t.Fatal("a leaf with a valid certificate did not connect")
	}
	cloudOne := must(c.client(c.broker.ClientURL(), "tenant-1").SubscribeSync("$hw.>"))
	cloudTwo := must(c.client(c.broker.ClientURL(), "tenant-2").SubscribeSync("$hw.>"))
	edge := c.client(one.server.ClientURL(), "tenant-1")
	time.Sleep(300 * time.Millisecond)
	for _, subject := range []string{"$hw.site-a.node-2.x", "$hw.site-b.node-1.x", "$hw.site-a.node-1.x"} {
		if err := edge.Publish(subject, nil); err != nil {
			t.Fatal(err)
		}
	}
	if got := receives(cloudOne, 2*time.Second); got != "$hw.site-a.node-1.x" {
		t.Errorf("the cloud got %q first, not the node's own subject", got)
	}
	if got := receives(cloudOne, 300*time.Millisecond); got != "" {
		t.Errorf("the leaf reached %q", got)
	}
	if got := receives(cloudTwo, 300*time.Millisecond); got != "" {
		t.Errorf("tenant-2 saw %q", got)
	}
}

func TestRejected(t *testing.T) {
	c := startCloud(t)
	c.refused.Store(&[]string{"spiffe://edge.test/edge/tenant-1/site-a/refused"})
	stranger := c.agent("spiffe://edge.test/edge/tenant-1/site-a/node-1")
	stranger.signer = newCA()
	impostor := c.agent("spiffe://edge.test/edge/tenant-1/site-a/node-1")
	impostor.trust = newCA() // the leaf does not trust the broker
	for name, source := range map[string]x509Source{
		"no certificate": c.agent(""),
		"unknown CA":     stranger,
		"unknown broker": impostor,
		"unknown tenant": c.agent("spiffe://edge.test/edge/tenant-9/site-a/node-1"),
		"refused ID":     c.agent("spiffe://edge.test/edge/tenant-1/site-a/refused"),
		"not a node ID":  c.agent("spiffe://edge.test/other"),
	} {
		if connected(c.startLeaf("node-1", "tenant-1", source), true, 1500*time.Millisecond) {
			t.Errorf("%s: the leaf connected", name)
		}
	}
	if n := c.broker.NumLeafNodes(); n != 0 {
		t.Errorf("the broker has %d leaves", n)
	}
}

// A leaf that skips TLS client authentication reaches the callout with no certificate.
func TestNoClientCertificate(t *testing.T) {
	c := startCloud(t)
	config := c.leafConfig("node-1", "tenant-1", fmt.Sprintf("tls { ca_file: %q }", writePEM(filepath.Join(c.dir, "ca.crt"), "CERTIFICATE", c.ordinary.cert.Raw)))
	opts := must(server.ProcessConfigFile(config))
	opts.NoSigs = true
	l := &leaf{server: must(server.NewServer(opts))}
	l.server.Start()
	t.Cleanup(l.server.Shutdown)
	if connected(l, true, 1500*time.Millisecond) {
		t.Error("a leaf with neither a certificate nor a JWT connected")
	}
}

// Ordinary clients must not reach the callout through the sentinel.
func TestSentinelIsForLeavesOnly(t *testing.T) {
	c := startCloud(t)
	if nc, err := nats.Connect(c.broker.ClientURL()); err == nil {
		nc.Close()
		t.Error("a client without a login connected")
	}
}

func TestJWTLeafOnTheSamePort(t *testing.T) {
	c := startCloud(t)
	creds := c.credentials(c.tenants["tenant-1"], func(u *jwt.UserClaims) {
		u.IssuerAccount = c.tenants["tenant-1"].public
		u.Tags.Add("site:site-a", "node:node-1", "domain:node-1")
		u.UserPermissionLimits = jwt.UserPermissionLimits{}
	})
	config := c.leafConfig("node-1", "tenant-1", fmt.Sprintf("credentials: %q, tls { ca_file: %q }", creds,
		writePEM(filepath.Join(c.dir, "ca.crt"), "CERTIFICATE", c.ordinary.cert.Raw)))
	opts := must(server.ProcessConfigFile(config))
	opts.NoSigs = true
	l := &leaf{server: must(server.NewServer(opts))}
	l.server.Start()
	t.Cleanup(l.server.Shutdown)
	if !connected(l, true, 5*time.Second) {
		t.Error("a leaf with a JWT did not connect")
	}
}

func TestServesLocallyBeforeTheFirstCertificate(t *testing.T) {
	c := startCloud(t)
	source := c.agent("")
	l := c.startLeaf("node-1", "tenant-1", source)
	conn, err := net.Dial("tcp", fmt.Sprintf("127.0.0.1:%d", must(l.options()).MQTT.Port))
	if err != nil {
		t.Fatal(err)
	}
	conn.Close()
	c.client(l.server.ClientURL(), "tenant-1")
	if connected(l, true, 500*time.Millisecond) {
		t.Fatal("connected without a certificate")
	}
	source.set("spiffe://edge.test/edge/tenant-1/site-a/node-1")
	if !connected(l, true, 5*time.Second) {
		t.Error("did not connect once the certificate was there")
	}
}

func TestReloadKeepsSPIFFE(t *testing.T) {
	c := startCloud(t)
	l := c.startLeaf("node-1", "tenant-1", c.agent("spiffe://edge.test/edge/tenant-1/site-a/node-1"))
	if !connected(l, true, 5*time.Second) {
		t.Fatal("did not connect")
	}
	c.writeAuth(filepath.Dir(l.config), "max_payload: 500000")
	if err := l.reload(); err != nil {
		t.Fatal(err)
	}
	for _, connection := range must(c.broker.Leafz(nil)).Leafs {
		if err := c.broker.DisconnectClientByID(connection.ID); err != nil {
			t.Fatal(err)
		}
	}
	if !connected(l, false, 5*time.Second) || !connected(l, true, 5*time.Second) {
		t.Error("did not connect again after the reload")
	}
}

func TestReconnectsWhenTheCertificateExpires(t *testing.T) {
	c := startCloud(t)
	source := c.agent("spiffe://edge.test/edge/tenant-1/site-a/node-1")
	source.life = 3 * time.Second
	l := c.startLeaf("node-1", "tenant-1", source)
	if !connected(l, true, 5*time.Second) || !connected(l, false, 5*time.Second) || !connected(l, true, 5*time.Second) {
		t.Error("the broker did not end the login with the certificate, or the leaf did not return")
	}
}
