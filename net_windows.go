package main

import (
	"encoding/binary"
	"fmt"
	"net/netip"
	"strings"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	iphlpapi                  = windows.NewLazySystemDLL("iphlpapi.dll")
	getTCPTable               = iphlpapi.NewProc("GetExtendedTcpTable")
	setTCPEntry               = iphlpapi.NewProc("SetTcpEntry")
	nsiSetParameters          = windows.NewLazySystemDLL("nsi.dll").NewProc("NsiSetAllParameters")
	tcpModule                 = moduleID{Length: 24, Type: 1, GUID: windows.GUID{Data1: 0xeb004a03, Data2: 0x9b1a, Data3: 0x11d4, Data4: [8]byte{0x91, 0x23, 0x00, 0x50, 0x04, 0x77, 0x59, 0xbc}}}
	quicRule                  = "name=Freedom Blocker: pause QUIC (first minute of a block)"
	portOf                    = func(b []byte) uint16 { return binary.BigEndian.Uint16(b) }
	_                platform = winPlatform{}
)

const (
	stateEstablished = 5
	stateDelete      = 12
)

type moduleID struct {
	Length uint16
	Type   uint32
	GUID   windows.GUID
}

func tcpTable(family uint32) []byte {
	const ownerPIDAll = 5
	size := uint32(1 << 16)
	for i := 0; i < 5; i++ {
		buf := make([]byte, size)
		r, _, _ := getTCPTable.Call(uintptr(unsafe.Pointer(&buf[0])), uintptr(unsafe.Pointer(&size)), 0, uintptr(family), ownerPIDAll, 0)
		if r == 0 {
			return buf
		}
		if windows.Errno(r) != windows.ERROR_INSUFFICIENT_BUFFER {
			break
		}
		size += 1 << 12
	}
	return nil
}

func (winPlatform) connections() (out []conn) {
	if t := tcpTable(windows.AF_INET); t != nil {
		for i, n := 0, int(binary.LittleEndian.Uint32(t)); i < n; i++ {
			r := t[4+i*24:] // state, local address, local port, peer address, peer port, process
			if binary.LittleEndian.Uint32(r) == stateEstablished {
				out = append(out, conn{
					netip.AddrPortFrom(netip.AddrFrom4([4]byte(r[4:8])), portOf(r[8:])),
					netip.AddrPortFrom(netip.AddrFrom4([4]byte(r[12:16])), portOf(r[16:]))})
			}
		}
	}
	if t := tcpTable(windows.AF_INET6); t != nil {
		for i, n := 0, int(binary.LittleEndian.Uint32(t)); i < n; i++ {
			r := t[4+i*56:] // local address, scope, port, peer address, scope, port, state, process
			if binary.LittleEndian.Uint32(r[48:]) == stateEstablished {
				out = append(out, conn{
					netip.AddrPortFrom(netip.AddrFrom16([16]byte(r[0:16])), portOf(r[20:])),
					netip.AddrPortFrom(netip.AddrFrom16([16]byte(r[24:40])), portOf(r[44:]))})
			}
		}
	}
	return
}

// closeConn drops one TCP connection. Windows documents SetTcpEntry for this, but only for IPv4. For
// IPv6 this makes the same request SetTcpEntry makes underneath.
func (winPlatform) closeConn(c conn) error {
	local, peer := c.local.Addr(), c.peer.Addr()
	if local.Is4() {
		row := make([]byte, 20)
		l, p := local.As4(), peer.As4()
		binary.LittleEndian.PutUint32(row, stateDelete)
		copy(row[4:], l[:])
		binary.BigEndian.PutUint16(row[8:], c.local.Port())
		copy(row[12:], p[:])
		binary.BigEndian.PutUint16(row[16:], c.peer.Port())
		if r, _, _ := setTCPEntry.Call(uintptr(unsafe.Pointer(&row[0]))); r != 0 {
			return windows.Errno(r)
		}
		return nil
	}
	if err := nsiSetParameters.Find(); err != nil {
		return err
	}
	key := make([]byte, 56) // two SOCKADDR_IN6: family, port, flow, address, scope
	for i, a := range []netip.AddrPort{c.local, c.peer} {
		s, ip := key[i*28:], a.Addr().As16()
		binary.LittleEndian.PutUint16(s, windows.AF_INET6)
		binary.BigEndian.PutUint16(s[2:], a.Port())
		copy(s[8:], ip[:])
	}
	state := uint32(stateDelete)
	r, _, _ := nsiSetParameters.Call(1, 2, uintptr(unsafe.Pointer(&tcpModule)), 16,
		uintptr(unsafe.Pointer(&key[0])), uintptr(len(key)), uintptr(unsafe.Pointer(&state)), 4)
	if uint32(r) != 0 {
		return windows.Errno(r)
	}
	return nil
}

// firewall replaces one of our outgoing block rules; no conditions means just remove it.
func firewall(rule string, conditions ...string) error {
	hidden("netsh", "advfirewall", "firewall", "delete", "rule", rule).Run()
	if len(conditions) == 0 {
		return nil
	}
	args := append([]string{"advfirewall", "firewall", "add", "rule", rule, "dir=out", "action=block"}, conditions...)
	if out, err := hidden("netsh", args...).CombinedOutput(); err != nil {
		return fmt.Errorf("%s", strings.TrimSpace(string(out)))
	}
	return nil
}

// pauseQUIC makes browsers fall back to ordinary connections, which they do at once.
func (winPlatform) pauseQUIC(on bool) error {
	if !on {
		return firewall(quicRule)
	}
	return firewall(quicRule, "protocol=UDP", "remoteport=443")
}
