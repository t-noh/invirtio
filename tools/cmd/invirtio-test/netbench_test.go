package main

import (
	"os"
	"path/filepath"
	"testing"

	"invirtio/internal/harness"
)

func TestParseNetperf(t *testing.T) {
	m, err := parseNetperf("MIGRATED TCP REQUEST/RESPONSE TEST\n41234.56,23.95,22,31\n", "")
	if err != nil || m["tps"] != 41234.56 || m["mean_us"] != 23.95 || m["p50_us"] != 22 || m["p99_us"] != 31 {
		t.Errorf("parseNetperf = %v, %v", m, err)
	}
	if _, err := parseNetperf("netperf: cannot connect\n", ""); err == nil {
		t.Error("parseNetperf accepts an error")
	}
}

func TestAppendRaw(t *testing.T) {
	path := filepath.Join(t.TempDir(), "raw", "netperf:TCP_RR-guest-1-1.txt")
	appendRaw(path, []string{"netperf", "-l", "2"}, harness.Result{Stdout: "warm\n"})
	appendRaw(path, []string{"netperf", "-l", "10"}, harness.Result{Code: 1, Stdout: "out\n", Stderr: "err\n"})
	b, err := os.ReadFile(path)
	want := "$ netperf -l 2\n# exit 0\nwarm\n\n$ netperf -l 10\n# exit 1\nout\n# stderr\nerr\n\n"
	if err != nil || string(b) != want {
		t.Errorf("raw file = %q, %v, want %q", b, err, want)
	}
}
