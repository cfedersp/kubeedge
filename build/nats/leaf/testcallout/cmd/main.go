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

// testcallout runs the stand-in callout against real brokers, for tests only. It reads the directory
// that setup-cluster.sh and setup-tenant.sh write, and a refuse list with one SPIFFE ID per line.
package main

import (
	"flag"
	"log"
	"os"
	"path/filepath"
	"strings"

	"github.com/nats-io/nats.go"
	"github.com/nats-io/nkeys"

	"github.com/kubeedge/kubeedge/build/nats/leaf/testcallout"
)

func main() {
	url := flag.String("url", "nats://127.0.0.1:4222", "client port of the brokers")
	dir := flag.String("dir", "", "directory written by setup-cluster.sh")
	trustDomain := flag.String("trust-domain", "", "SPIFFE trust domain")
	refuse := flag.String("refuse", "", "file with refused SPIFFE IDs")
	flag.Parse()

	read := func(parts ...string) (string, error) {
		data, err := os.ReadFile(filepath.Join(append([]string{*dir}, parts...)...))
		return strings.TrimSpace(string(data)), err
	}
	account, err := read("account")
	check(err)
	signer, err := read("signer.nk")
	check(err)
	xkey, err := read("xkey.nk")
	check(err)
	signerKey, err := nkeys.FromSeed([]byte(signer))
	check(err)
	xkeyPair, err := nkeys.FromCurveSeed([]byte(xkey))
	check(err)

	service := &testcallout.Callout{
		TrustDomain: *trustDomain, Account: account, Signer: signerKey, XKey: xkeyPair, Log: log.Printf,
		Refused: func() []string {
			data, _ := os.ReadFile(*refuse)
			return strings.Fields(string(data))
		},
		Tenant: func(name string) (testcallout.Tenant, error) {
			account, err := read("tenants", name, "account")
			if err != nil {
				return testcallout.Tenant{}, err
			}
			seed, err := read("tenants", name, "leaf.nk")
			if err != nil {
				return testcallout.Tenant{}, err
			}
			key, err := nkeys.FromSeed([]byte(seed))
			return testcallout.Tenant{Account: account, LeafKey: key}, err
		},
	}
	nc, err := nats.Connect(*url, nats.UserCredentials(filepath.Join(*dir, "callout.creds")), nats.MaxReconnects(-1))
	check(err)
	_, err = service.Serve(nc)
	check(err)
	log.Printf("serving")
	select {}
}

func check(err error) {
	if err != nil {
		log.Fatal(err)
	}
}
