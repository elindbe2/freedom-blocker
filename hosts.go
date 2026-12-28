package main

import (
	"os"
	"strings"
)

const (
	hostsBegin = "# >>> Freedom Blocker: blocked right now, removed when the block ends"
	hostsEnd   = "# <<< Freedom Blocker"
	// Markers used by the earlier PowerShell version, cleaned up on install.
	oldHostsBegin = "# >>> FreedomBlocker BEGIN"
	oldHostsEnd   = "# <<< FreedomBlocker END"
)

// stripSection removes our marked lines and leaves every other byte alone.
// If the end marker was deleted, only lines that look like ours go.
func stripSection(text, begin, end string) string {
	lines := strings.SplitAfter(text, "\n")
	hasEnd := func(from int) bool {
		for _, l := range lines[from:] {
			if strings.HasPrefix(strings.TrimSpace(l), end) {
				return true
			}
		}
		return false
	}
	var out strings.Builder
	for i := 0; i < len(lines); i++ {
		if !strings.HasPrefix(strings.TrimSpace(lines[i]), begin) {
			out.WriteString(lines[i])
			continue
		}
		complete := hasEnd(i + 1)
		for i++; i < len(lines); i++ {
			t := strings.TrimSpace(lines[i])
			if strings.HasPrefix(t, end) {
				break
			}
			if !complete && !strings.HasPrefix(t, "0.0.0.0 ") && !strings.HasPrefix(t, sinkIP+" ") {
				i--
				break
			}
		}
	}
	return out.String()
}

// renderHosts returns the hosts file with our section replaced. No names means no section.
func renderHosts(text string, names []string, ip string) string {
	text = stripSection(text, hostsBegin, hostsEnd)
	if len(names) == 0 {
		return text
	}
	var b strings.Builder
	b.WriteString(text)
	if text != "" && !strings.HasSuffix(text, "\n") {
		b.WriteString("\r\n")
	}
	b.WriteString(hostsBegin + "\r\n")
	for _, n := range names {
		b.WriteString(ip + " " + n + "\r\n")
	}
	b.WriteString(hostsEnd + "\r\n")
	return b.String()
}

// syncHosts makes the file match, and says whether it had to change anything.
func syncHosts(path string, names []string, ip string) (bool, error) {
	old, err := os.ReadFile(path)
	if err != nil && !os.IsNotExist(err) {
		return false, err
	}
	want := renderHosts(string(old), names, ip)
	if want == string(old) {
		return false, nil
	}
	if err == nil {
		_ = os.Chmod(path, 0o666) // clears the read-only flag some tools set
	}
	return true, os.WriteFile(path, []byte(want), 0o644)
}
