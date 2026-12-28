package main

import (
	"bytes"
	"fmt"
	"os/exec"
	"path/filepath"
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
