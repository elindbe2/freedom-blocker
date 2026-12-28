#!/usr/bin/env bash
# Builds dist/FreedomBlocker.exe. Works from Linux, a Mac or Git Bash on Windows; needs only Go.
set -euo pipefail
cd "$(dirname "$0")"
go run github.com/tc-hib/go-winres@v0.3.3 make --in winres/winres.json --arch amd64 --out rsrc
GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go build -trimpath -ldflags "-H windowsgui" -o dist/FreedomBlocker.exe .
ls -l dist/FreedomBlocker.exe
