package main

import (
	"log"
	"os"
	"path/filepath"

	"golang.org/x/sys/windows/svc"
)

const serviceName = "FreedomBlocker"

func dataDir() string { return filepath.Join(os.Getenv("ProgramData"), "FreedomBlocker") }
func hostsFile() string {
	return filepath.Join(os.Getenv("SystemRoot"), `System32\drivers\etc\hosts`)
}

type service struct{}

func (service) Execute(_ []string, requests <-chan svc.ChangeRequest, status chan<- svc.Status) (bool, uint32) {
	status <- svc.Status{State: svc.StartPending}
	e, err := newEngine(dataDir(), hostsFile(), winPlatform{})
	if err != nil {
		log.Printf("could not start: %v", err)
		return true, 1
	}
	// While a locked block runs, Windows is told this service can't be stopped.
	accepts := func() svc.Accepted {
		e.mu.Lock()
		defer e.mu.Unlock()
		if e.st.Block != nil && e.st.Block.Locked {
			return svc.AcceptShutdown
		}
		return svc.AcceptShutdown | svc.AcceptStop
	}
	changed := make(chan struct{}, 1)
	e.onChange = func() {
		select {
		case changed <- struct{}{}:
		default:
		}
	}
	stop, done := make(chan struct{}), make(chan error, 1)
	go func() { done <- e.run(stop) }()
	now := svc.Status{State: svc.Running, Accepts: accepts()}
	status <- now
	for {
		select {
		case err := <-done:
			log.Printf("stopped: %v", err)
			return true, 2 // Windows restarts us
		case <-changed:
			if a := accepts(); a != now.Accepts {
				now.Accepts = a
				status <- now
			}
		case r := <-requests:
			switch r.Cmd {
			case svc.Interrogate:
				status <- now
			case svc.Stop, svc.Shutdown:
				status <- svc.Status{State: svc.StopPending}
				close(stop)
				<-done
				return false, 0
			}
		}
	}
}

func runService() {
	path := filepath.Join(dataDir(), "log.txt")
	if i, err := os.Stat(path); err == nil && i.Size() > 1<<20 {
		os.Rename(path, path+".old")
	}
	if f, err := os.OpenFile(path, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600); err == nil {
		log.SetOutput(f)
	}
	if err := svc.Run(serviceName, service{}); err != nil {
		log.Printf("service: %v", err)
	}
}
