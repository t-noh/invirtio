package main

import (
	"errors"
	"fmt"
	"regexp"
	"strconv"
	"strings"
	"time"

	"invirtio/internal/harness"
)

// sockperfServers are the far end's sockperf servers, one for UDP and one
// for TCP, both on sockperf's default port.
var sockperfServers = [][]string{
	{"sockperf", "server", "-i", netPeerAddr},
	{"sockperf", "server", "-i", netPeerAddr, "--tcp"},
}

// sockperfLatencyKeys are the metrics of the latency modes. Every latency is
// a full round trip, as netperf's are, since --full-rtt turns off sockperf's
// default of reporting half of it.
var sockperfLatencyKeys = []string{"tps", "mean_us", "p50_us", "p99_us", "p999_us", "dropped"}

var (
	sockperfValidRE   = regexp.MustCompile(`\[Valid Duration\] RunTime=([0-9.]+) sec; SentMessages=(\d+); ReceivedMessages=(\d+)`)
	sockperfSentRE    = regexp.MustCompile(`Total of (\d+) messages sent in ([0-9.]+) sec`)
	sockperfAvgRE     = regexp.MustCompile(`====> avg-(?:rtt|latency)=([0-9.]+)`)
	sockperfPctRE     = regexp.MustCompile(`---> percentile ([0-9.]+) =\s*([0-9.]+)`)
	sockperfDroppedRE = regexp.MustCompile(`# dropped messages = (\d+)`)
)

// sockperfRun runs a sockperf client mode against the far end for the
// -omit seconds of warm-up, whose results it drops, and then for the -time
// seconds that it measures.
func (s *netBenchSuite) sockperfRun(ns, mode string, args []string, before func(), parse func(string) (map[string]float64, error)) (map[string]float64, error) {
	run := func(seconds int) harness.Result {
		argv := append([]string{"sockperf", mode, "-i", netPeerAddr, "-t", fmt.Sprint(seconds)}, args...)
		return s.run(ns, time.Duration(seconds+60)*time.Second, argv...)
	}
	if s.omit > 0 {
		if r := run(s.omit); r.Code != 0 {
			return nil, fmt.Errorf("warm-up: sockperf printed %q", strings.TrimSpace(r.Output()))
		}
	}
	if before != nil {
		before()
	}
	r := run(s.seconds)
	if r.Code != 0 {
		return nil, fmt.Errorf("sockperf printed %q", strings.TrimSpace(r.Output()))
	}
	return parse(r.Output())
}

// netBenchSockperfLatency runs a latency mode, ping-pong or under-load,
// over TCP or UDP with the extra arguments.
func netBenchSockperfLatency(mode string, tcp bool, extra ...string) func(*netBenchSuite, string) (map[string]float64, error) {
	return func(s *netBenchSuite, ns string) (map[string]float64, error) {
		args := append([]string{"--full-rtt"}, extra...)
		if tcp {
			args = append(args, "--tcp")
		}
		return s.sockperfRun(ns, mode, args, nil, parseSockperfLatency)
	}
}

// parseSockperfLatency parses the summary of a ping-pong or under-load
// client. Its transactions per second are the replies it received per
// second of its valid duration, the run without sockperf's own warm-up.
func parseSockperfLatency(out string) (map[string]float64, error) {
	bad := fmt.Errorf("sockperf printed %q", strings.TrimSpace(out))
	v := sockperfValidRE.FindStringSubmatch(out)
	avg := sockperfAvgRE.FindStringSubmatch(out)
	dropped := sockperfDroppedRE.FindStringSubmatch(out)
	if v == nil || avg == nil || dropped == nil {
		return nil, bad
	}
	secs, _ := strconv.ParseFloat(v[1], 64)
	received, _ := strconv.ParseFloat(v[3], 64)
	if secs <= 0 || received <= 0 {
		return nil, bad
	}
	m := map[string]float64{"tps": received / secs}
	m["mean_us"], _ = strconv.ParseFloat(avg[1], 64)
	m["dropped"], _ = strconv.ParseFloat(dropped[1], 64)
	pct := map[string]string{"50.000": "p50_us", "99.000": "p99_us", "99.900": "p999_us"}
	for _, p := range sockperfPctRE.FindAllStringSubmatch(out, -1) {
		if k, ok := pct[p[1]]; ok {
			m[k], _ = strconv.ParseFloat(p[2], 64)
		}
	}
	for _, k := range sockperfLatencyKeys {
		if _, ok := m[k]; !ok {
			return nil, bad
		}
	}
	return m, nil
}

// netBenchSockperfThroughput sends UDP messages of size bytes to the far end
// as fast as sockperf can. A throughput client gets no replies, so the far
// end's UDP counter, read around the whole run, gives the datagrams that
// reached its socket.
func netBenchSockperfThroughput(size int) func(*netBenchSuite, string) (map[string]float64, error) {
	return func(s *netBenchSuite, ns string) (map[string]float64, error) {
		var start float64
		var startErr error
		before := func() { start, startErr = peerUDPInDatagrams() }
		m, err := s.sockperfRun(ns, "throughput", []string{"-m", fmt.Sprint(size), "--mps=max"}, before, parseSockperfThroughput)
		if err != nil {
			return nil, err
		}
		end, err := peerUDPInDatagrams()
		if err = errors.Join(startErr, err); err != nil {
			return nil, err
		}
		sent, secs := m["sent"], m["seconds"]
		// The far end also receives the few dummy messages that sockperf
		// sends before the test, so it may count slightly more than were
		// sent.
		received := end - start
		if received > sent*1.01 {
			return nil, fmt.Errorf("the far end received %.0f datagrams of %.0f sent", received, sent)
		}
		received = min(received, sent)
		return map[string]float64{
			"sent_kpps":     sent / secs / 1e3,
			"received_kpps": received / secs / 1e3,
			"loss_pct":      100 * (sent - received) / sent,
		}, nil
	}
}

// parseSockperfThroughput parses the messages that a throughput client sent
// and the seconds it took from its summary.
func parseSockperfThroughput(out string) (map[string]float64, error) {
	t := sockperfSentRE.FindStringSubmatch(out)
	if t == nil {
		return nil, fmt.Errorf("sockperf printed %q", strings.TrimSpace(out))
	}
	sent, _ := strconv.ParseFloat(t[1], 64)
	secs, _ := strconv.ParseFloat(t[2], 64)
	if sent <= 0 || secs <= 0 {
		return nil, fmt.Errorf("sockperf printed %q", strings.TrimSpace(out))
	}
	return map[string]float64{"sent": sent, "seconds": secs}, nil
}

// peerUDPInDatagrams reads the UDP datagrams that the far end's namespace
// has delivered to its sockets.
func peerUDPInDatagrams() (float64, error) {
	r := harness.RunArgv(harness.InNS(netPeerNS, "cat", "/proc/net/snmp"))
	return parseUDPInDatagrams(r.Stdout)
}

// parseUDPInDatagrams finds InDatagrams in the Udp lines of /proc/net/snmp,
// a line of names followed by a line of values.
func parseUDPInDatagrams(snmp string) (float64, error) {
	var names []string
	for _, line := range strings.Split(snmp, "\n") {
		f := strings.Fields(line)
		if len(f) == 0 || f[0] != "Udp:" {
			continue
		}
		if names == nil {
			names = f
			continue
		}
		for i, name := range names {
			if name == "InDatagrams" && i < len(f) {
				return strconv.ParseFloat(f[i], 64)
			}
		}
	}
	return 0, errors.New("/proc/net/snmp has no Udp InDatagrams")
}
