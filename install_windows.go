package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
	"golang.org/x/sys/windows/svc"
	"golang.org/x/sys/windows/svc/mgr"
)

const (
	appKey       = `SOFTWARE\FreedomBlocker`
	uninstallKey = `SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\FreedomBlocker`
	appName      = "Freedom Blocker"
)

func programDir() string { return filepath.Join(os.Getenv("ProgramFiles"), "FreedomBlocker") }
func programExe() string { return filepath.Join(programDir(), "FreedomBlocker.exe") }
func shortcuts() []string {
	return []string{
		filepath.Join(os.Getenv("ProgramData"), `Microsoft\Windows\Start Menu\Programs`, appName+".url"),
		filepath.Join(os.Getenv("PUBLIC"), "Desktop", appName+".url"),
	}
}

// installedAt reports the port and version of an existing install.
func installedAt() (port int, ver string) {
	k, err := registry.OpenKey(registry.LOCAL_MACHINE, appKey, registry.QUERY_VALUE)
	if err != nil {
		return 0, ""
	}
	defer k.Close()
	p, _, _ := k.GetIntegerValue("Port")
	ver, _, _ = k.GetStringValue("Version")
	return int(p), ver
}

func dashboardURL(port int) string { return fmt.Sprintf("http://localhost:%d/", port) }

type liveState struct {
	Active  bool   `json:"active"`
	Locked  bool   `json:"locked"`
	Version string `json:"version"`
}

func ask(port int) (s liveState, err error) {
	c := http.Client{Timeout: 3 * time.Second, Transport: &http.Transport{Proxy: nil}}
	res, err := c.Get(fmt.Sprintf("http://127.0.0.1:%d/api/state", port))
	if err != nil {
		return s, err
	}
	defer res.Body.Close()
	return s, json.NewDecoder(res.Body).Decode(&s)
}

func freePort() int {
	for p := defaultPort; p < defaultPort+50; p++ {
		if l, err := net.Listen("tcp", fmt.Sprintf("127.0.0.1:%d", p)); err == nil {
			l.Close()
			return p
		}
	}
	return defaultPort
}

// savedState reads the saved settings, which only administrators can open.
func savedState() (State, bool) {
	var s State
	data, err := os.ReadFile(filepath.Join(dataDir(), "state.json"))
	return s, err == nil && json.Unmarshal(data, &s) == nil && s.Port != 0
}

func lockedNow() bool {
	port, _ := installedAt()
	if port == 0 {
		return false
	}
	if s, err := ask(port); err == nil {
		return s.Locked
	}
	s, ok := savedState()
	return ok && s.Block != nil && s.Block.Locked
}

func install() error {
	if lockedNow() {
		return errors.New("a locked block is running. Update once it has finished")
	}
	if err := stopService(false); err != nil {
		return fmt.Errorf("stopping the running version: %w", err)
	}
	if err := removeOldVersion(); err != nil {
		return fmt.Errorf("removing the older Freedom Blocker: %w", err)
	}

	// Settings folder: readable and writable by Windows and administrators only.
	if err := os.MkdirAll(dataDir(), 0o700); err != nil {
		return err
	}
	if err := adminsOnly(dataDir()); err != nil {
		return fmt.Errorf("protecting the settings folder: %w", err)
	}
	st, ok := savedState()
	if !ok {
		st = newState(freePort())
		data, _ := json.MarshalIndent(st, "", "  ")
		if err := os.WriteFile(filepath.Join(dataDir(), "state.json"), data, 0o600); err != nil {
			return err
		}
	}
	if backup := filepath.Join(dataDir(), "hosts.before-install"); !exists(backup) {
		if data, err := os.ReadFile(hostsFile()); err == nil {
			os.WriteFile(backup, data, 0o600)
		}
	}

	if err := copySelf(); err != nil {
		return fmt.Errorf("copying the program: %w", err)
	}
	if err := createService(); err != nil {
		return fmt.Errorf("setting up the background service: %w", err)
	}
	if err := register(st.Port); err != nil {
		return err
	}
	for i := 0; i < 60; i++ {
		if s, err := ask(st.Port); err == nil && s.Version == version {
			return nil
		}
		time.Sleep(250 * time.Millisecond)
	}
	return fmt.Errorf("everything is in place but the service didn't answer. Its log is %s", filepath.Join(dataDir(), "log.txt"))
}

func exists(p string) bool { _, err := os.Stat(p); return err == nil }

func adminsOnly(dir string) error {
	sd, err := windows.SecurityDescriptorFromString("O:BAD:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)")
	if err != nil {
		return err
	}
	owner, _, err := sd.Owner()
	if err != nil {
		return err
	}
	dacl, _, err := sd.DACL()
	if err != nil {
		return err
	}
	return windows.SetNamedSecurityInfo(dir, windows.SE_FILE_OBJECT,
		windows.OWNER_SECURITY_INFORMATION|windows.DACL_SECURITY_INFORMATION|windows.PROTECTED_DACL_SECURITY_INFORMATION,
		owner, nil, dacl, nil)
}

func copySelf() error {
	self, err := os.Executable()
	if err != nil {
		return err
	}
	if strings.EqualFold(self, programExe()) {
		return nil
	}
	if err := os.MkdirAll(programDir(), 0o755); err != nil {
		return err
	}
	in, err := os.Open(self)
	if err != nil {
		return err
	}
	defer in.Close()
	tmp := programExe() + ".new"
	out, err := os.Create(tmp)
	if err != nil {
		return err
	}
	if _, err = io.Copy(out, in); err == nil {
		err = out.Close()
	} else {
		out.Close()
	}
	if err != nil {
		return err
	}
	for i := 0; ; i++ { // the old copy can stay open for a moment after the service stops
		if err = os.Rename(tmp, programExe()); err == nil || i == 20 {
			return err
		}
		time.Sleep(250 * time.Millisecond)
	}
}

func createService() error {
	m, err := mgr.Connect()
	if err != nil {
		return err
	}
	defer m.Disconnect()
	cfg := mgr.Config{StartType: mgr.StartAutomatic, DisplayName: appName,
		Description: "Blocks the websites you choose for as long as you choose, and serves the Freedom Blocker page on this PC."}
	s, err := m.OpenService(serviceName)
	if err != nil {
		if s, err = m.CreateService(serviceName, programExe(), cfg, "service"); err != nil {
			return err
		}
	}
	defer s.Close()
	again := mgr.RecoveryAction{Type: mgr.ServiceRestart, Delay: time.Second}
	if err := s.SetRecoveryActions([]mgr.RecoveryAction{again, again, again}, 60); err != nil {
		return err
	}
	if err := s.SetRecoveryActionsOnNonCrashFailures(true); err != nil {
		return err
	}
	return s.Start()
}

// stopService stops the service if it exists. force also gets past a locked block.
func stopService(force bool) error {
	m, err := mgr.Connect()
	if err != nil {
		return err
	}
	defer m.Disconnect()
	s, err := m.OpenService(serviceName)
	if err != nil {
		return nil // not installed
	}
	defer s.Close()
	st, err := s.Query()
	if err != nil || st.State == svc.Stopped {
		return err
	}
	if _, err := s.Control(svc.Stop); err != nil {
		if !force {
			return err
		}
		s.ResetRecoveryActions()
		p, err := windows.OpenProcess(windows.PROCESS_TERMINATE, false, st.ProcessId)
		if err != nil {
			return err
		}
		defer windows.CloseHandle(p)
		if err := windows.TerminateProcess(p, 1); err != nil {
			return err
		}
	}
	for i := 0; i < 60; i++ {
		if st, err = s.Query(); err != nil || st.State == svc.Stopped {
			return err
		}
		time.Sleep(250 * time.Millisecond)
	}
	return errors.New("the service took too long to stop")
}

func register(port int) error {
	k, _, err := registry.CreateKey(registry.LOCAL_MACHINE, appKey, registry.SET_VALUE)
	if err != nil {
		return err
	}
	defer k.Close()
	k.SetDWordValue("Port", uint32(port))
	k.SetStringValue("Version", version)

	u, _, err := registry.CreateKey(registry.LOCAL_MACHINE, uninstallKey, registry.SET_VALUE)
	if err != nil {
		return err
	}
	defer u.Close()
	u.SetStringValue("DisplayName", appName)
	u.SetStringValue("DisplayVersion", version)
	u.SetStringValue("Publisher", appName)
	u.SetStringValue("DisplayIcon", programExe())
	u.SetStringValue("InstallLocation", programDir())
	u.SetStringValue("UninstallString", `"`+programExe()+`" uninstall`)
	u.SetDWordValue("NoModify", 1)
	u.SetDWordValue("NoRepair", 1)

	link := fmt.Sprintf("[InternetShortcut]\r\nURL=%s\r\nIconFile=%s\r\nIconIndex=0\r\n", dashboardURL(port), programExe())
	for _, path := range shortcuts() {
		if err := os.WriteFile(path, []byte(link), 0o644); err != nil {
			return fmt.Errorf("adding a shortcut: %w", err)
		}
	}
	return nil
}

func uninstall(force bool) error {
	if lockedNow() && !force {
		return errors.New("a locked block is running. You can uninstall once it has finished")
	}
	if err := stopService(force); err != nil {
		return fmt.Errorf("stopping the service: %w", err)
	}
	if m, err := mgr.Connect(); err == nil {
		if s, err := m.OpenService(serviceName); err == nil {
			s.Delete()
			s.Close()
		}
		m.Disconnect()
	}
	var problems []error
	if _, err := syncHosts(hostsFile(), nil, ""); err != nil {
		problems = append(problems, fmt.Errorf("cleaning the hosts file: %w", err))
	}
	winPlatform{}.flushDNS()
	winPlatform{}.pauseQUIC(false)
	winPlatform{}.fence(nil)
	winPlatform{}.sinkAddress(false)
	if st, ok := savedState(); ok {
		if err := (winPlatform{}).excludeFromDoH(st.Excluded, nil); err != nil {
			problems = append(problems, fmt.Errorf("clearing Firefox's setting: %w", err))
		}
	}
	if err := (winPlatform{}).trust(nil); err != nil {
		problems = append(problems, err)
	}
	for _, s := range shortcuts() {
		os.Remove(s)
	}
	registry.DeleteKey(registry.LOCAL_MACHINE, uninstallKey)
	registry.DeleteKey(registry.LOCAL_MACHINE, appKey)
	if err := os.RemoveAll(dataDir()); err != nil {
		problems = append(problems, err)
	}
	// A running program can't delete itself, so Windows removes this last piece at the next restart.
	// The new name means reinstalling before then is safe.
	if exists(programExe()) {
		gone := filepath.Join(programDir(), fmt.Sprintf("removed-%d.tmp", time.Now().UnixNano()))
		if err := os.Rename(programExe(), gone); err == nil && os.Remove(gone) != nil {
			later(gone)
			later(programDir())
		}
		os.Remove(programDir())
	}
	return errors.Join(problems...)
}

func later(path string) {
	if p, err := windows.UTF16PtrFromString(path); err == nil {
		windows.MoveFileEx(p, nil, windows.MOVEFILE_DELAY_UNTIL_REBOOT)
	}
}

// removeOldVersion clears out the PowerShell version this app replaces.
func removeOldVersion() error {
	const task = "FreedomBlockerEnforcer"
	if hidden("schtasks", "/Query", "/TN", task).Run() == nil {
		hidden("schtasks", "/End", "/TN", task).Run()
		if out, err := hidden("schtasks", "/Delete", "/TN", task, "/F").CombinedOutput(); err != nil {
			return fmt.Errorf("its scheduled task: %s", strings.TrimSpace(string(out)))
		}
	}
	const proto = `SOFTWARE\Classes\freedomblocker`
	for _, sub := range []string{`\shell\open\command`, `\shell\open`, `\shell`, `\DefaultIcon`, ``} {
		registry.DeleteKey(registry.LOCAL_MACHINE, proto+sub)
	}
	for _, name := range []string{"config.json", "sessions.json", "clock.json", "session.json", "link.json", "synced.json",
		"FreedomBlocker.ps1", "enforcer.log", "FreedomBlocker-error.log"} {
		os.Remove(filepath.Join(dataDir(), name))
	}
	data, err := os.ReadFile(hostsFile())
	if err != nil {
		return nil // no hosts file, nothing to clean
	}
	if clean := stripSection(string(data), oldHostsBegin, oldHostsEnd); clean != string(data) {
		os.Chmod(hostsFile(), 0o666)
		if err := os.WriteFile(hostsFile(), []byte(clean), 0o644); err != nil {
			return err
		}
		winPlatform{}.flushDNS()
	}
	return nil
}
