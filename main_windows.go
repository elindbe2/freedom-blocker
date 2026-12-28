package main

import (
	"errors"
	"fmt"
	"os"
	"slices"
	"strings"
	"syscall"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/svc"
)

const consent = `Freedom Blocker blocks the websites you choose, in every browser on this PC, for as long as you choose.

Installing it will:

•  add a small background service that starts with Windows
•  edit the Windows hosts file while a block is running
•  close connections a blocked site already has open, using temporary firewall rules at the start of a block
•  add a Firefox setting so its Secure DNS can't skip a block
•  add a certificate made on this PC, so your to-do list can appear in place of a blocked site. It only works for the sites on your list, and you can turn it off
•  remove the older Freedom Blocker script, if it's here

Windows will ask for permission next. Install it?`

func main() {
	if yes, _ := svc.IsWindowsService(); yes {
		runService()
		return
	}
	args := os.Args[1:]
	quiet, force := slices.Contains(args, "--yes"), slices.Contains(args, "--force")
	cmd := ""
	if len(args) > 0 && !strings.HasPrefix(args[0], "-") {
		cmd = args[0]
	}
	var err error
	switch cmd {
	case "":
		err = opened()
	case "install": // runs with administrator rights
		err = install()
	case "uninstall":
		err = uninstallAsked(quiet, force)
	default:
		err = fmt.Errorf("unknown command %q. Use install, or uninstall, with --yes to skip questions", cmd)
	}
	if err == nil {
		return
	}
	fmt.Fprintln(os.Stderr, err)
	if !quiet && !errors.Is(err, errToldAlready) {
		message(sentence(err.Error()), windows.MB_ICONERROR)
	}
	os.Exit(1)
}

var errToldAlready = errors.New("the administrator step failed")

// opened is what a double-click does: install if needed, then show the page.
func opened() error {
	port, ver := installedAt()
	if port != 0 && ver == version {
		if _, err := ask(port); err == nil {
			return browse(dashboardURL(port))
		}
	}
	if port == 0 || ver != version {
		text := consent
		if port != 0 {
			text = fmt.Sprintf("Update Freedom Blocker from version %s to %s? Your lists are kept.", ver, version)
		}
		if message(text, windows.MB_OKCANCEL|windows.MB_ICONINFORMATION) != 1 {
			return nil
		}
	}
	if err := elevated("install"); err != nil {
		return err
	}
	port, _ = installedAt()
	return browse(dashboardURL(port))
}

func uninstallAsked(quiet, force bool) error {
	if !quiet {
		if message("Remove Freedom Blocker, its lists and its certificate from this PC?", windows.MB_OKCANCEL|windows.MB_ICONQUESTION) != 1 {
			return nil
		}
	}
	if !windows.GetCurrentProcessToken().IsElevated() {
		args := "uninstall --yes --tell"
		if force {
			args += " --force"
		}
		if err := elevated(args); err != nil {
			return err
		}
	} else if err := uninstall(force); err != nil {
		if slices.Contains(os.Args, "--tell") {
			message(sentence(err.Error()), windows.MB_ICONERROR)
		}
		return err
	}
	if !quiet {
		message("Freedom Blocker has been removed.", windows.MB_ICONINFORMATION)
	}
	return nil
}

func sentence(s string) string {
	if s == "" {
		return s
	}
	s = strings.ToUpper(s[:1]) + s[1:]
	if !strings.HasSuffix(s, ".") {
		s += "."
	}
	return s
}

func message(text string, flags uint32) int32 {
	t, _ := windows.UTF16PtrFromString(text)
	c, _ := windows.UTF16PtrFromString(appName)
	r, _ := windows.MessageBox(0, t, c, flags|windows.MB_SETFOREGROUND)
	return r
}

func browse(url string) error {
	verb, _ := windows.UTF16PtrFromString("open")
	u, _ := windows.UTF16PtrFromString(url)
	if err := windows.ShellExecute(0, verb, u, nil, nil, windows.SW_SHOWNORMAL); err != nil {
		return fmt.Errorf("Freedom Blocker is ready. Open %s in your browser", url)
	}
	return nil
}

type shellExecuteInfo struct {
	size       uint32
	mask       uint32
	hwnd       windows.Handle
	verb       *uint16
	file       *uint16
	parameters *uint16
	directory  *uint16
	show       int32
	instApp    windows.Handle
	idList     uintptr
	class      *uint16
	keyClass   windows.Handle
	hotKey     uint32
	icon       windows.Handle
	process    windows.Handle
}

// elevated runs this program again with administrator rights (one Windows prompt) and waits for it.
func elevated(args string) error {
	self, err := os.Executable()
	if err != nil {
		return err
	}
	const noCloseProcess = 0x40
	info := shellExecuteInfo{mask: noCloseProcess, show: windows.SW_SHOWNORMAL}
	info.size = uint32(unsafe.Sizeof(info))
	info.verb, _ = windows.UTF16PtrFromString("runas")
	info.file, _ = windows.UTF16PtrFromString(self)
	info.parameters, _ = windows.UTF16PtrFromString(args)
	proc := windows.NewLazySystemDLL("shell32.dll").NewProc("ShellExecuteExW")
	if ok, _, err := proc.Call(uintptr(unsafe.Pointer(&info))); ok == 0 {
		if errors.Is(err, syscall.Errno(windows.ERROR_CANCELLED)) {
			return errors.New("nothing was changed, because Windows wasn't given permission. Run it again and choose Yes")
		}
		return err
	}
	defer windows.CloseHandle(info.process)
	if _, err := windows.WaitForSingleObject(info.process, uint32((3 * time.Minute).Milliseconds())); err != nil {
		return err
	}
	var code uint32
	if err := windows.GetExitCodeProcess(info.process, &code); err != nil {
		return err
	}
	if code != 0 {
		return errToldAlready
	}
	return nil
}
