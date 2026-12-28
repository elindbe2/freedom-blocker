package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"math/big"
	"net"
	"os"
	"path/filepath"
	"slices"
	"time"
)

const caName = "Freedom Blocker (this PC only)"

// makeCerts creates what a browser needs to accept our page at https://www.youtube.com.
//
// The signing key is never saved: it exists only inside this function. The certificate Windows
// is told to trust is also limited to the listed names, so it can't vouch for any other site.
func makeCerts(names []string, now time.Time) (leafPEM, keyPEM, caDER []byte, err error) {
	caKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return
	}
	serial := func() *big.Int { n, _ := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 120)); return n }
	everyIP := []*net.IPNet{
		{IP: net.IPv4zero.To4(), Mask: net.CIDRMask(0, 32)},
		{IP: net.IPv6zero, Mask: net.CIDRMask(0, 128)},
	}
	ca := &x509.Certificate{
		SerialNumber: serial(), Subject: pkix.Name{CommonName: caName},
		NotBefore: now.Add(-24 * time.Hour), NotAfter: now.AddDate(2, 0, 0),
		IsCA: true, BasicConstraintsValid: true, MaxPathLenZero: true,
		KeyUsage: x509.KeyUsageCertSign, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		PermittedDNSDomainsCritical: true, PermittedDNSDomains: names, ExcludedIPRanges: everyIP,
	}
	if caDER, err = x509.CreateCertificate(rand.Reader, ca, ca, &caKey.PublicKey, caKey); err != nil {
		return
	}
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return
	}
	leaf := &x509.Certificate{
		SerialNumber: serial(), Subject: pkix.Name{CommonName: "Freedom Blocker page"},
		NotBefore: ca.NotBefore, NotAfter: ca.NotAfter, DNSNames: names, BasicConstraintsValid: true,
		KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	parent, err := x509.ParseCertificate(caDER)
	if err != nil {
		return
	}
	leafDER, err := x509.CreateCertificate(rand.Reader, leaf, parent, &key.PublicKey, caKey)
	if err != nil {
		return
	}
	keyDER, err := x509.MarshalPKCS8PrivateKey(key)
	if err != nil {
		return
	}
	leafPEM = append(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: leafDER}),
		pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: caDER})...)
	keyPEM = pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: keyDER})
	return
}

// ensureCert reuses the saved certificate while it covers every name, and otherwise makes a new one.
func ensureCert(dir string, names []string, p platform, now time.Time) (*tls.Certificate, error) {
	certFile, keyFile := filepath.Join(dir, "page-cert.pem"), filepath.Join(dir, "page-key.pem")
	if c, err := tls.LoadX509KeyPair(certFile, keyFile); err == nil && len(c.Certificate) == 2 {
		leaf, err := x509.ParseCertificate(c.Certificate[0])
		covers := func(n string) bool { return slices.Contains(leaf.DNSNames, n) }
		if err == nil && now.Before(leaf.NotAfter.AddDate(0, -2, 0)) && now.After(leaf.NotBefore) &&
			!slices.ContainsFunc(names, func(n string) bool { return !covers(n) }) && p.trusted(c.Certificate[1]) {
			return &c, nil
		}
	}
	leafPEM, keyPEM, caDER, err := makeCerts(names, now)
	if err != nil {
		return nil, err
	}
	if err := os.WriteFile(certFile, leafPEM, 0o600); err != nil {
		return nil, err
	}
	if err := os.WriteFile(keyFile, keyPEM, 0o600); err != nil {
		return nil, err
	}
	if err := p.trust(caDER); err != nil { // replaces any earlier one of ours
		return nil, err
	}
	c, err := tls.X509KeyPair(leafPEM, keyPEM)
	return &c, err
}

func dropCert(dir string, p platform) error {
	_ = os.Remove(filepath.Join(dir, "page-cert.pem"))
	_ = os.Remove(filepath.Join(dir, "page-key.pem"))
	return p.trust(nil)
}
