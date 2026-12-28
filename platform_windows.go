package main

import (
	"bytes"
	"errors"
	"fmt"
	"net"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"time"
	"unsafe"

	"crypto/x509"

	"golang.org/x/sys/windows"
)

type winPlatform struct{}

func (winPlatform) uptime() time.Duration { return windows.DurationSinceBoot() }

func (winPlatform) flushDNS() { _ = hidden("ipconfig", "/flushdns").Run() }

// hidden runs one of Windows' own tools without flashing a console window.
func hidden(tool string, args ...string) *exec.Cmd {
	sys, _ := windows.GetSystemDirectory()
	c := exec.Command(filepath.Join(sys, tool+".exe"), args...)
	c.SysProcAttr = &syscall.SysProcAttr{HideWindow: true, CreationFlags: windows.CREATE_NO_WINDOW}
	return c
}

func openRoots() (windows.Handle, error) {
	name, _ := windows.UTF16PtrFromString("ROOT")
	return windows.CertOpenStore(windows.CERT_STORE_PROV_SYSTEM_W, 0, 0,
		windows.CERT_SYSTEM_STORE_LOCAL_MACHINE, uintptr(unsafe.Pointer(name)))
}

// eachOfOurs calls f for every certificate of ours that Windows trusts. f says whether to remove it.
func eachOfOurs(f func(der []byte) (remove bool)) error {
	store, err := openRoots()
	if err != nil {
		return err
	}
	defer windows.CertCloseStore(store, 0)
	var doomed []*windows.CertContext
	var c *windows.CertContext
	for {
		if c, err = windows.CertEnumCertificatesInStore(store, c); err != nil || c == nil {
			break // the end of the list also comes back as an error
		}
		der := bytes.Clone(unsafe.Slice(c.EncodedCert, c.Length))
		cert, err := x509.ParseCertificate(der)
		if err == nil && cert.Subject.CommonName == caName && f(der) {
			doomed = append(doomed, windows.CertDuplicateCertificateContext(c))
		}
	}
	for _, d := range doomed {
		if err := windows.CertDeleteCertificateFromStore(d); err != nil {
			return fmt.Errorf("removing an old certificate: %w", err)
		}
	}
	return nil
}

func (winPlatform) trusted(ca []byte) bool {
	found := false
	eachOfOurs(func(der []byte) bool { found = found || bytes.Equal(der, ca); return false })
	return found
}

func (p winPlatform) trust(ca []byte) error {
	if ca != nil && !p.trusted(ca) {
		store, err := openRoots()
		if err != nil {
			return err
		}
		defer windows.CertCloseStore(store, 0)
		ctx, err := windows.CertCreateCertificateContext(windows.X509_ASN_ENCODING, &ca[0], uint32(len(ca)))
		if err != nil {
			return err
		}
		defer windows.CertFreeCertificateContext(ctx)
		if err := windows.CertAddCertificateContextToStore(store, ctx, windows.CERT_STORE_ADD_REPLACE_EXISTING, nil); err != nil {
			return fmt.Errorf("adding the certificate: %w", err)
		}
	}
	return eachOfOurs(func(der []byte) bool { return !bytes.Equal(der, ca) })
}

// sinkAddress adds or removes sinkIP on the loopback interface. "active" means it's never saved, so a
// restart clears it, and skipassource keeps programs from picking it for their own connections.
func (winPlatform) sinkAddress(add bool) error {
	if !add {
		return hidden("netsh", "interface", "ipv4", "delete", "address", "name=1", "address="+sinkIP, "store=active").Run()
	}
	has := func() bool {
		addrs, _ := net.InterfaceAddrs()
		return slices.ContainsFunc(addrs, func(a net.Addr) bool { return strings.HasPrefix(a.String(), sinkIP+"/") })
	}
	if has() {
		return nil
	}
	out, err := hidden("netsh", "interface", "ipv4", "add", "address", "name=1", "address="+sinkIP,
		"mask=255.255.255.255", "store=active", "skipassource=true").CombinedOutput()
	if err != nil {
		return fmt.Errorf("adding the address: %s", strings.TrimSpace(string(out)))
	}
	for i := 0; i < 40; i++ {
		if l, err := net.Listen("tcp", sinkIP+":0"); err == nil {
			l.Close()
			return nil
		}
		time.Sleep(50 * time.Millisecond)
	}
	return errors.New("the address never became ready")
}
