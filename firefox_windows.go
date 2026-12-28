package main

import (
	"fmt"
	"net/netip"
	"slices"
	"strconv"
	"strings"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
)

const fenceRule = "name=Freedom Blocker: Firefox %d (start of a block)"

// Chrome, Edge and their relatives look addresses up again when the hosts file changes. These don't.
var firefoxes = []string{"firefox.exe", "librewolf.exe", "waterfox.exe", "zen.exe", "floorp.exe", "palemoon.exe"}

func (winPlatform) fence(addrs []netip.Addr) error {
	for i := range firefoxes {
		firewall(fmt.Sprintf(fenceRule, i))
	}
	if len(addrs) == 0 {
		return nil
	}
	list := make([]string, len(addrs))
	for i, a := range addrs {
		list[i] = a.String()
	}
	var paths []string
	for _, p := range running(firefoxes...) {
		if !slices.Contains(paths, p.path) {
			paths = append(paths, p.path)
		}
	}
	for i, path := range paths {
		if i == len(firefoxes) {
			break
		}
		if err := firewall(fmt.Sprintf(fenceRule, i), "program="+path, "remoteip="+strings.Join(list, ",")); err != nil {
			return err
		}
	}
	return nil
}

type process struct {
	path    string
	started time.Time
}

func running(names ...string) (out []process) {
	snap, err := windows.CreateToolhelp32Snapshot(windows.TH32CS_SNAPPROCESS, 0)
	if err != nil {
		return nil
	}
	defer windows.CloseHandle(snap)
	p := windows.ProcessEntry32{}
	p.Size = uint32(unsafe.Sizeof(p))
	for err = windows.Process32First(snap, &p); err == nil; err = windows.Process32Next(snap, &p) {
		if !slices.Contains(names, strings.ToLower(windows.UTF16ToString(p.ExeFile[:]))) {
			continue
		}
		h, err := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION, false, p.ProcessID)
		if err != nil {
			continue
		}
		buf := make([]uint16, 1024)
		n := uint32(len(buf))
		var created, x windows.Filetime
		if windows.QueryFullProcessImageName(h, 0, &buf[0], &n) == nil && windows.GetProcessTimes(h, &created, &x, &x, &x) == nil {
			out = append(out, process{windows.UTF16ToString(buf[:n]), time.Unix(0, created.Nanoseconds())})
		}
		windows.CloseHandle(h)
	}
	return out
}

const (
	policyRoot = `SOFTWARE\Policies\Mozilla`
	policyKey  = policyRoot + `\Firefox\DNSOverHTTPS\ExcludedDomains`
)

// excludeFromDoH uses Firefox's own policy for this, which it reads when it starts. Entries that someone
// else put there are kept.
func (winPlatform) excludeFromDoH(old, names []string) error {
	k, _, err := registry.CreateKey(registry.LOCAL_MACHINE, policyKey, registry.QUERY_VALUE|registry.SET_VALUE)
	if err != nil {
		return err
	}
	defer k.Close()
	values, err := k.ReadValueNames(0)
	if err != nil {
		return err
	}
	have := map[string]bool{}
	for _, v := range values {
		d, _, err := k.GetStringValue(v)
		if err != nil {
			continue
		}
		if slices.Contains(old, d) && !slices.Contains(names, d) {
			if err := k.DeleteValue(v); err != nil {
				return err
			}
			continue
		}
		have[d] = true
	}
	next := 1
	for _, d := range names {
		if have[d] {
			continue
		}
		for ; ; next++ {
			if _, _, err := k.GetValue(strconv.Itoa(next), nil); err == registry.ErrNotExist {
				break
			}
		}
		if err := k.SetStringValue(strconv.Itoa(next), d); err != nil {
			return err
		}
	}
	if len(names) == 0 {
		for _, path := range []string{policyKey, policyRoot + `\Firefox\DNSOverHTTPS`, policyRoot + `\Firefox`, policyRoot} {
			if !deleteEmptyKey(path) {
				break
			}
		}
	}
	return nil
}

func deleteEmptyKey(path string) bool {
	k, err := registry.OpenKey(registry.LOCAL_MACHINE, path, registry.QUERY_VALUE|registry.ENUMERATE_SUB_KEYS)
	if err != nil {
		return false
	}
	info, err := k.Stat()
	k.Close()
	return err == nil && info.ValueCount == 0 && info.SubKeyCount == 0 && registry.DeleteKey(registry.LOCAL_MACHINE, path) == nil
}

func (winPlatform) firefoxOpenSince(t time.Time) bool {
	return slices.ContainsFunc(running("firefox.exe"), func(p process) bool { return p.started.Before(t) })
}
