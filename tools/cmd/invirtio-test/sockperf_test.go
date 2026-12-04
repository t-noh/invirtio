package main

import (
	"strings"
	"testing"
)

const sockperfPingPong = `sockperf: == version #3.7-no.git ==
sockperf: [Total Run] RunTime=10.400 sec; Warm up time=400 msec; SentMessages=412345; ReceivedMessages=412344
sockperf: ========= Printing statistics for Server No: 0
sockperf: [Valid Duration] RunTime=10.000 sec; SentMessages=400000; ReceivedMessages=400000
sockperf: ====> avg-rtt=24.312 (std-dev=2.103, mean-ad=1.234, median-ad=1.000, siqr=0.800, cv=0.086, std-error=0.003, 99.0% ci=[24.303, 24.321])
sockperf: # dropped messages = 2; # duplicated messages = 0; # out-of-order messages = 0
sockperf: Summary: Round trip is 24.312 usec
sockperf: Total 400000 observations; each percentile contains 4000.00 observations
sockperf: ---> <MAX> observation =  120.512
sockperf: ---> percentile 99.999 =   98.100
sockperf: ---> percentile 99.990 =   70.003
sockperf: ---> percentile 99.900 =   45.120
sockperf: ---> percentile 99.000 =   31.004
sockperf: ---> percentile 90.000 =   26.500
sockperf: ---> percentile 50.000 =   24.000
sockperf: ---> <MIN> observation =   20.010
`

const sockperfThroughput = "sockperf: \x1b[2;35m== version #3.7-no.git == \x1b[0m\n" +
	"sockperf[CLIENT] send on:\n[ 0] IP = 10.71.0.2       PORT = 11111 # UDP\n" +
	"sockperf: Warmup stage (sending a few dummy messages)...\nsockperf: Starting test...\n" +
	"sockperf: Test end (interrupted by timer)\nsockperf: Test ended\n" +
	"sockperf: Total of 3027707 messages sent in 10.000 sec\n\n" +
	"sockperf: \x1b[2;35mNOTE: test was performed, using msg-size=64. For getting maximum throughput consider using --msg-size=1472\x1b[0m\n" +
	"sockperf: Summary: Message Rate is 302760 [msg/sec]\n" +
	"sockperf: Summary: BandWidth is 18.479 MBps (147.832 Mbps)\n"

func TestParseSockperfLatency(t *testing.T) {
	m, err := parseSockperfLatency(sockperfPingPong)
	want := map[string]float64{"tps": 40000, "mean_us": 24.312, "p50_us": 24, "p99_us": 31.004, "p999_us": 45.12, "dropped": 2}
	if err != nil || len(m) != len(want) {
		t.Fatalf("parseSockperfLatency = %v, %v", m, err)
	}
	for k, v := range want {
		if m[k] != v {
			t.Errorf("%s = %v, want %v", k, m[k], v)
		}
	}
	if _, err := parseSockperfLatency("sockperf: ERROR: connect failed\n"); err == nil {
		t.Error("parseSockperfLatency accepts an error")
	}
}

func TestParseSockperfThroughput(t *testing.T) {
	m, err := parseSockperfThroughput(sockperfThroughput)
	if err != nil || m["sent"] != 3027707 || m["seconds"] != 10 {
		t.Errorf("parseSockperfThroughput = %v, %v", m, err)
	}
	truncated := sockperfThroughput[:strings.Index(sockperfThroughput, "sockperf: Total of")]
	if _, err := parseSockperfThroughput(truncated); err == nil {
		t.Error("parseSockperfThroughput accepts a truncated summary")
	}
}

func TestParseUDPInDatagrams(t *testing.T) {
	snmp := "Udp: InDatagrams NoPorts InErrors OutDatagrams\nUdp: 1234 5 0 99\nUdpLite: InDatagrams\nUdpLite: 7\n"
	if n, err := parseUDPInDatagrams(snmp); err != nil || n != 1234 {
		t.Errorf("parseUDPInDatagrams = %v, %v", n, err)
	}
	if _, err := parseUDPInDatagrams("Ip: Forwarding\nIp: 1\n"); err == nil {
		t.Error("parseUDPInDatagrams accepts a file without Udp")
	}
}
