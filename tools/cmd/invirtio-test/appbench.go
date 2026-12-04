package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"

	"invirtio/internal/bench"
	"invirtio/internal/harness"
)

// The application jobs run a server on the DUT's side, in the namespace
// of the target, on the application CPUs, and its load generator on the
// far end, on the far end's CPUs. So cpu_app measures the server and
// cpu_peer the generator.

const (
	memtierKeys  = 100000
	memtierValue = 32
	// The generators run a thread on each of the far end's CPUs, with this
	// many connections each.
	connsPerThread = 16
)

// netBenchAppVersions are the versions of the servers and generators that
// the application jobs accept, as each prints them with its argument.
var netBenchAppVersions = []struct {
	tool, arg, want string
}{
	{"memcached", "-V", "memcached 1.6.38 "},
	{"memtier_benchmark", "--version", "v=2.4.4 "},
	{"nginx", "-v", "nginx/1.26.3 "},
	// Debian's wrk prints its package version, such as debian/4.1.0-4+b1.
	{"wrk", "-v", "wrk debian/4.1.0-"},
}

// netBenchAppTools are the programs that the jobs of each tool need.
var netBenchAppTools = map[string][]string{
	"memtier": {"memcached", "memtier_benchmark"},
	"wrk":     {"nginx", "wrk"},
}

var netBenchAppJobs = []netBenchJob{
	memtierJob(1),
	memtierJob(2),
}

func init() {
	for _, workers := range []int{1, 2} {
		for _, size := range []struct {
			name  string
			bytes int
		}{{"1k", 1 << 10}, {"64k", 64 << 10}, {"1m", 1 << 20}} {
			for _, close := range []bool{false, true} {
				netBenchAppJobs = append(netBenchAppJobs, wrkJob(workers, size.name, size.bytes, close))
			}
		}
	}
	netBenchJobs = append(netBenchJobs, netBenchAppJobs...)
}

// generatorThreads returns the number of the far end's CPUs, or 2 when the
// benchmark does not pin the far end.
func (s *netBenchSuite) generatorThreads() int {
	for _, set := range s.opts.Sets() {
		if set.Name == "peer" && len(set.CPUs) > 0 {
			return len(set.CPUs)
		}
	}
	return 2
}

// toolPath returns the program name, or its path in build/bench-tools/bin,
// where bench-tools-build.sh puts the generators that it builds.
func toolPath(name string) string {
	p := filepath.Join(harness.RepoRoot(), "build/bench-tools/bin", name)
	if harness.Exists(p) {
		return p
	}
	return name
}

// appTools returns the programs that the selected jobs need beyond the
// network jobs' own.
func (s *netBenchSuite) appTools() []string {
	var tools []string
	for _, j := range s.jobs {
		for _, t := range netBenchAppTools[strings.SplitN(j.Name, ":", 2)[0]] {
			if !slices.Contains(tools, t) {
				tools = append(tools, t)
			}
		}
	}
	return tools
}

// checkAppVersions checks the versions of the programs, and records each
// version line in env.
func checkAppVersions(tools []string, env map[string]string) error {
	for _, v := range netBenchAppVersions {
		if !slices.Contains(tools, v.tool) {
			continue
		}
		r := harness.Run(toolPath(v.tool), v.arg)
		line := strings.SplitN(strings.TrimSpace(r.Output()), "\n", 2)[0]
		if !strings.Contains(line+" ", v.want) {
			return fmt.Errorf("%s printed %q for %s, not %s", v.tool, line, v.arg, strings.TrimSpace(v.want))
		}
		env[v.tool] = line
	}
	return nil
}

// runPeer runs a command on the far end's CPUs in its namespace, which a
// signal stops, and appends the command and its output to the running
// job's raw output file.
func (s *netBenchSuite) runPeer(timeout time.Duration, argv ...string) harness.Result {
	argv = harness.InNS(netPeerNS, bench.Pin(s.opts.PeerCPUs, argv...)...)
	r := harness.RunContext(s.ctx, s.out, timeout, argv[0], argv[1:]...)
	if err := appendRaw(s.raw, argv, r); err != nil {
		fmt.Fprintf(os.Stderr, "invirtio-test: saving raw output: %v\n", err)
	}
	return r
}

// startServer starts a server on the application CPUs in the namespace ns
// and waits until it listens on port. The function that it returns stops
// the server and appends its output to the running job's raw output file.
func (s *netBenchSuite) startServer(ns string, port int, argv ...string) (func(), error) {
	name := argv[0]
	argv = harness.InNS(ns, bench.Pin(s.opts.AppCPUs, append([]string{toolPath(name)}, argv[1:]...)...)...)
	listening := func() bool {
		return strings.TrimSpace(harness.RunArgv(harness.InNS(ns, "ss", "-Hltn", fmt.Sprintf("sport = :%d", port))).Stdout) != ""
	}
	// A server left by an earlier run would answer in place of this one.
	if listening() {
		return nil, fmt.Errorf("port %d already has a listener in %s", port, ns)
	}
	cmd := exec.Command(argv[0], argv[1:]...)
	var stdout, stderr bytes.Buffer
	cmd.Stdout, cmd.Stderr = &stdout, &stderr
	// The server is in a process group of its own, so that a terminal's
	// signals reach only invirtio-test, and stopping it stops its workers.
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	exited := make(chan error, 1)
	go func() { exited <- cmd.Wait() }()
	save := func() {
		r := harness.Result{Code: cmd.ProcessState.ExitCode(), Stdout: stdout.String(), Stderr: stderr.String()}
		if err := appendRaw(s.raw, argv, r); err != nil {
			fmt.Fprintf(os.Stderr, "invirtio-test: saving raw output: %v\n", err)
		}
	}
	stop := func() {
		syscall.Kill(-cmd.Process.Pid, syscall.SIGTERM)
		select {
		case <-exited:
		case <-time.After(10 * time.Second):
			syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
			<-exited
		}
		save()
	}
	dead := false
	ready := func() bool {
		select {
		case <-exited:
			dead = true
			return true
		default:
			return listening()
		}
	}
	if !harness.Wait(ready, 10*time.Second, 50*time.Millisecond) {
		stop()
		return nil, fmt.Errorf("%s does not listen on port %d", name, port)
	}
	if dead {
		save()
		return nil, fmt.Errorf("%s exited: %s", name, strings.TrimSpace(stdout.String()+stderr.String()))
	}
	return stop, nil
}

// memtierJob runs memcached with threads worker threads, filled with
// memtierKeys keys first, and memtier_benchmark at its maximum rate with
// one set to ten gets of keys drawn at random.
func memtierJob(threads int) netBenchJob {
	return netBenchJob{
		Job: bench.Job{
			Name:    fmt.Sprintf("memtier:memcached:t%d-max", threads),
			About:   fmt.Sprintf("memcached -t %d, memtier at its maximum rate, 1:10 sets to gets", threads),
			Metrics: memtierKeysOut,
		},
		run:   netBenchMemtier,
		omits: true,
		setup: func(s *netBenchSuite, ns string) (func(), error) {
			stop, err := s.startServer(ns, 11211, "memcached", "-u", "nobody", "-l", netHostAddr, "-p", "11211",
				"-t", fmt.Sprint(threads), "-m", "1024", "-c", "4096")
			if err != nil {
				return nil, err
			}
			r := s.runPeer(5*time.Minute, append(memtierArgs(), "--ratio=1:0", "--key-pattern=P:P",
				"--requests=allkeys", "-t", "1", "-c", "1")...)
			if r.Code != 0 {
				stop()
				return nil, fmt.Errorf("filling memcached: memtier printed %q", strings.TrimSpace(r.Output()))
			}
			return stop, nil
		},
	}
}

var memtierKeysOut = []string{"ops_per_s", "mean_us", "p50_us", "p99_us", "p999_us", "hit_pct"}

// memtierArgs are the arguments that every memtier run against the DUT's
// memcached shares.
func memtierArgs() []string {
	return []string{toolPath("memtier_benchmark"), "-s", netHostAddr, "-p", "11211", "-P", "memcache_text",
		fmt.Sprintf("--key-maximum=%d", memtierKeys), "-d", fmt.Sprint(memtierValue), "--hide-histogram"}
}

// netBenchMemtier runs memtier for the -omit seconds of warm-up, whose
// results it drops, and then for the -time seconds that it measures, with
// its JSON summary next to the raw output file.
func netBenchMemtier(s *netBenchSuite, ns string) (map[string]float64, error) {
	run := func(seconds int, extra ...string) harness.Result {
		args := append(memtierArgs(), "--ratio=1:10", "--key-pattern=R:R", "-t", fmt.Sprint(s.generatorThreads()),
			"-c", fmt.Sprint(connsPerThread), fmt.Sprintf("--test-time=%d", seconds))
		return s.runPeer(time.Duration(seconds+60)*time.Second, append(args, extra...)...)
	}
	if s.omit > 0 {
		if r := run(s.omit); r.Code != 0 {
			return nil, fmt.Errorf("warm-up: memtier printed %q", strings.TrimSpace(r.Output()))
		}
	}
	out := strings.TrimSuffix(s.raw, ".txt") + ".json"
	os.Remove(out)
	if r := run(s.seconds, "--json-out-file="+out); r.Code != 0 {
		return nil, fmt.Errorf("memtier printed %q", strings.TrimSpace(r.Output()))
	}
	data, err := os.ReadFile(out)
	if err != nil {
		return nil, err
	}
	return parseMemtier(data)
}

// parseMemtier reads the totals of memtier's JSON summary, whose latencies
// are in milliseconds.
func parseMemtier(data []byte) (map[string]float64, error) {
	type stats struct {
		Ops     float64                    `json:"Ops/sec"`
		Hits    float64                    `json:"Hits/sec"`
		Misses  float64                    `json:"Misses/sec"`
		Latency float64                    `json:"Average Latency"`
		Pct     map[string]json.RawMessage `json:"Percentile Latencies"`
	}
	var doc struct {
		All struct {
			Gets   stats
			Totals stats
		} `json:"ALL STATS"`
	}
	if err := json.Unmarshal(data, &doc); err != nil {
		return nil, fmt.Errorf("memtier's JSON summary: %v", err)
	}
	t := doc.All.Totals
	if t.Ops <= 0 {
		return nil, errors.New("memtier's JSON summary has no operations")
	}
	m := map[string]float64{"ops_per_s": t.Ops, "mean_us": t.Latency * 1000}
	// memtier formats the keys as p%.3f but cuts them to six characters,
	// such as p50.00.
	for key, name := range map[string]string{"p50.00": "p50_us", "p99.00": "p99_us", "p99.90": "p999_us"} {
		var v float64
		if err := json.Unmarshal(t.Pct[key], &v); err != nil {
			return nil, fmt.Errorf("memtier's JSON summary has no %s latency", key)
		}
		m[name] = v * 1000
	}
	if g := doc.All.Gets; g.Hits+g.Misses > 0 {
		m["hit_pct"] = 100 * g.Hits / (g.Hits + g.Misses)
	} else {
		return nil, errors.New("memtier's JSON summary has no gets")
	}
	return m, nil
}

var wrkKeysOut = []string{"rps", "gbps", "mean_us", "p50_us", "p99_us", "errors"}

// wrkJob runs nginx with workers worker processes, serving a file of size
// bytes, and wrk at its maximum rate, over connections that stay open or,
// with close, a new connection for every request.
func wrkJob(workers int, sizeName string, size int, close bool) netBenchJob {
	name := fmt.Sprintf("wrk:http:w%d-%s", workers, sizeName)
	about := fmt.Sprintf("nginx with %d workers, wrk at its maximum rate for a %s file", workers, sizeName)
	if workers == 1 {
		about = strings.Replace(about, "1 workers", "1 worker", 1)
	}
	var extra []string
	if close {
		name += "-close"
		about += ", a new connection for each request"
		extra = []string{"-H", "Connection: close"}
	}
	return netBenchJob{
		Job: bench.Job{Name: name, About: about, Metrics: wrkKeysOut},
		run: func(s *netBenchSuite, ns string) (map[string]float64, error) {
			return s.wrk(sizeName, extra)
		},
		omits: true,
		setup: func(s *netBenchSuite, ns string) (func(), error) {
			return s.startNginx(ns, workers, sizeName, size)
		},
	}
}

// startNginx writes nginx's configuration and the file that it serves to a
// new directory in memory, and starts nginx with workers worker processes.
func (s *netBenchSuite) startNginx(ns string, workers int, name string, size int) (func(), error) {
	dir, err := os.MkdirTemp("/dev/shm", "bench-net-nginx-")
	if err != nil {
		return nil, err
	}
	stop, err := func() (func(), error) {
		// nginx's workers run as an unprivileged user, which reads the file.
		if err := os.Chmod(dir, 0755); err != nil {
			return nil, err
		}
		www := filepath.Join(dir, "www")
		if err := os.Mkdir(www, 0755); err != nil {
			return nil, err
		}
		if err := os.WriteFile(filepath.Join(www, name), make([]byte, size), 0644); err != nil {
			return nil, err
		}
		conf := fmt.Sprintf(`daemon off;
worker_processes %d;
pid %s/nginx.pid;
error_log stderr;
events {
	worker_connections 4096;
}
http {
	access_log off;
	sendfile on;
	tcp_nopush on;
	keepalive_requests 1000000000;
	keepalive_timeout 300s;
	default_type application/octet-stream;
	server {
		listen %s:80;
		root %s;
	}
}
`, workers, dir, netHostAddr, www)
		path := filepath.Join(dir, "nginx.conf")
		if err := os.WriteFile(path, []byte(conf), 0644); err != nil {
			return nil, err
		}
		return s.startServer(ns, 80, "nginx", "-p", dir, "-c", path, "-e", "stderr")
	}()
	if err != nil {
		os.RemoveAll(dir)
		return nil, err
	}
	return func() {
		stop()
		os.RemoveAll(dir)
	}, nil
}

// wrk runs wrk for the -omit seconds of warm-up, whose results it drops,
// and then for the -time seconds that it measures.
func (s *netBenchSuite) wrk(file string, extra []string) (map[string]float64, error) {
	run := func(seconds int) harness.Result {
		argv := append([]string{toolPath("wrk"), "-t", fmt.Sprint(s.generatorThreads()), "-c", fmt.Sprint(connsPerThread * s.generatorThreads()),
			"-d", fmt.Sprintf("%ds", seconds), "--latency"}, extra...)
		argv = append(argv, fmt.Sprintf("http://%s/%s", netHostAddr, file))
		return s.runPeer(time.Duration(seconds+60)*time.Second, argv...)
	}
	if s.omit > 0 {
		if r := run(s.omit); r.Code != 0 {
			return nil, fmt.Errorf("warm-up: wrk printed %q", strings.TrimSpace(r.Output()))
		}
	}
	r := run(s.seconds)
	if r.Code != 0 {
		return nil, fmt.Errorf("wrk printed %q", strings.TrimSpace(r.Output()))
	}
	return parseWrk(r.Stdout)
}

var (
	wrkLatencyRE = regexp.MustCompile(`(?m)^\s+Latency\s+([0-9.]+)(us|ms|s|m|h)\s`)
	wrkPctRE     = regexp.MustCompile(`(?m)^\s*([0-9.]+)%\s+([0-9.]+)(us|ms|s|m|h)\s*$`)
	wrkRateRE    = regexp.MustCompile(`(?m)^Requests/sec:\s+([0-9.]+)`)
	wrkXferRE    = regexp.MustCompile(`(?m)^Transfer/sec:\s+([0-9.]+)([KMGTP]?)B`)
	wrkSocketRE  = regexp.MustCompile(`Socket errors: connect (\d+), read (\d+), write (\d+), timeout (\d+)`)
	wrkStatusRE  = regexp.MustCompile(`Non-2xx or 3xx responses: (\d+)`)
)

// wrkMicros converts a time that wrk prints to microseconds.
func wrkMicros(value, unit string) float64 {
	v, _ := strconv.ParseFloat(value, 64)
	return v * map[string]float64{"us": 1, "ms": 1e3, "s": 1e6, "m": 60e6, "h": 3600e6}[unit]
}

// parseWrk parses the summary of wrk with --latency. errors counts
// the socket errors and the responses that were not 2xx or 3xx.
func parseWrk(out string) (map[string]float64, error) {
	bad := fmt.Errorf("wrk printed %q", strings.TrimSpace(out))
	lat := wrkLatencyRE.FindStringSubmatch(out)
	rate := wrkRateRE.FindStringSubmatch(out)
	xfer := wrkXferRE.FindStringSubmatch(out)
	if lat == nil || rate == nil || xfer == nil {
		return nil, bad
	}
	m := map[string]float64{"mean_us": wrkMicros(lat[1], lat[2])}
	m["rps"], _ = strconv.ParseFloat(rate[1], 64)
	bytes, _ := strconv.ParseFloat(xfer[1], 64)
	bytes *= map[string]float64{"": 1, "K": 1 << 10, "M": 1 << 20, "G": 1 << 30, "T": 1 << 40, "P": 1 << 50}[xfer[2]]
	m["gbps"] = bytes * 8 / 1e9
	for _, p := range wrkPctRE.FindAllStringSubmatch(out, -1) {
		pct, _ := strconv.ParseFloat(p[1], 64)
		switch pct {
		case 50:
			m["p50_us"] = wrkMicros(p[2], p[3])
		case 99:
			m["p99_us"] = wrkMicros(p[2], p[3])
		}
	}
	if _, ok := m["p50_us"]; !ok {
		return nil, bad
	}
	if _, ok := m["p99_us"]; !ok {
		return nil, bad
	}
	m["errors"] = 0
	if e := wrkSocketRE.FindStringSubmatch(out); e != nil {
		for _, n := range e[1:] {
			v, _ := strconv.ParseFloat(n, 64)
			m["errors"] += v
		}
	}
	if e := wrkStatusRE.FindStringSubmatch(out); e != nil {
		v, _ := strconv.ParseFloat(e[1], 64)
		m["errors"] += v
	}
	return m, nil
}
