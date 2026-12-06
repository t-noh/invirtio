package main

import (
	"testing"

	"invirtio/internal/bench"
)

// memtierSummary has the shape of memtier 2.4.4's --json-out-file, as
// run_stats.cpp writes it, cut to the fields that parseMemtier reads.
const memtierSummary = `{
"configuration": {"server": "10.71.0.1", "protocol": "memcache_text"},
"ALL STATS": {
"Sets": {"Count": 100, "Ops/sec": 9000.00, "Hits/sec": 0.00, "Misses/sec": 0.00, "Latency": 0.120, "Average Latency": 0.120,
  "Percentile Latencies": {"p50.00": 0.111, "p99.00": 0.300, "p99.90": 0.500}},
"Gets": {"Count": 1000, "Ops/sec": 90000.00, "Hits/sec": 89100.00, "Misses/sec": 900.00, "Latency": 0.110, "Average Latency": 0.110,
  "Percentile Latencies": {"p50.00": 0.103, "p99.00": 0.280, "p99.90": 0.450}},
"Totals": {"Count": 1100, "Ops/sec": 99000.00, "Hits/sec": 89100.00, "Misses/sec": 900.00, "Latency": 0.111, "Average Latency": 0.111,
  "Percentile Latencies": {"p50.00": 0.104, "p99.00": 0.290, "p99.90": 0.470,
    "Histogram log format": {"Compressed Histogram": "HISTFAAAACl4nJNpmSzMwMDAzQABTFCaEUQ"}}},
"Runtime": {"Start time": 1, "Finish time": 30001, "Total duration": 30000, "Time unit": "MILLISECONDS", "Interrupted": "false"}
}
}`

func TestParseMemtier(t *testing.T) {
	m, err := parseMemtier([]byte(memtierSummary))
	want := map[string]float64{"ops_per_s": 99000, "mean_us": 111, "p50_us": 104, "p99_us": 290, "p999_us": 470, "hit_pct": 99}
	if err != nil || len(m) != len(want) {
		t.Fatalf("parseMemtier = %v, %v", m, err)
	}
	for k, v := range want {
		if d := m[k] - v; d > 1e-9 || d < -1e-9 {
			t.Errorf("%s = %v, want %v", k, m[k], v)
		}
	}
	if _, err := parseMemtier([]byte(`{"ALL STATS": {}}`)); err == nil {
		t.Error("parseMemtier accepts a summary without operations")
	}
}

// wrkSummary is wrk 4.1.0's output with --latency, as wrk.c prints it.
const wrkSummary = `Running 10s test @ http://10.71.0.1/1k
  2 threads and 32 connections
  Thread Stats   Avg      Stdev     Max   +/- Stdev
    Latency   351.47us  123.45us   5.67ms   89.12%
    Req/Sec    45.12k     2.34k   50.00k    70.00%
  Latency Distribution
     50%  330.00us
     75%  400.00us
     90%  500.00us
     99%    1.20ms
  901234 requests in 10.00s, 1.10GB read
  Socket errors: connect 0, read 2, write 0, timeout 1
  Non-2xx or 3xx responses: 3
Requests/sec:  90123.40
Transfer/sec:    112.00MB
`

func TestParseWrk(t *testing.T) {
	m, err := parseWrk(wrkSummary)
	want := map[string]float64{"rps": 90123.4, "gbps": 112 * (1 << 20) * 8 / 1e9, "mean_us": 351.47, "p50_us": 330, "p99_us": 1200, "errors": 6}
	if err != nil || len(m) != len(want) {
		t.Fatalf("parseWrk = %v, %v", m, err)
	}
	for k, v := range want {
		if d := m[k] - v; d > 1e-6 || d < -1e-6 {
			t.Errorf("%s = %v, want %v", k, m[k], v)
		}
	}
	if _, err := parseWrk("unable to connect to 10.71.0.1:80 Connection refused\n"); err == nil {
		t.Error("parseWrk accepts an error")
	}
}

// wrk2Summary is wrk2's output with --latency, as wrk.c at commit 44a94c1
// prints it, cut to the lines that parseWrk reads.
const wrk2Summary = `Running 30s test @ http://10.71.0.1/1k
  6 threads and 96 connections
  Thread calibration: mean lat.: 0.412ms, rate sampling interval: 10ms
  Thread Stats   Avg      Stdev     Max   +/- Stdev
    Latency   210.33us   80.12us   3.10ms   75.00%
    Req/Sec     8.79k   500.00     10.00k    70.00%
  Latency Distribution (HdrHistogram - Recorded Latency)
 50.000%  198.00us
 75.000%  240.00us
 90.000%  290.00us
 99.000%  450.00us
 99.900%    1.20ms
 99.990%    2.50ms
 99.999%    3.00ms
100.000%    3.10ms

  Detailed Percentile spectrum:
       Value   Percentile   TotalCount 1/(1-Percentile)

       0.081     0.000000            1         1.00
       0.198     0.500000       550000         2.00
----------------------------------------------------------
  1499000 requests in 30.00s, 1.83GB read
Requests/sec:  49966.67
Transfer/sec:     62.50MB
`

func TestParseWrk2(t *testing.T) {
	m, err := parseWrk(wrk2Summary)
	want := map[string]float64{"rps": 49966.67, "mean_us": 210.33, "p50_us": 198, "p99_us": 450, "p999_us": 1200, "errors": 0}
	if err != nil {
		t.Fatalf("parseWrk = %v, %v", m, err)
	}
	for k, v := range want {
		if d := m[k] - v; d > 1e-6 || d < -1e-6 {
			t.Errorf("%s = %v, want %v", k, m[k], v)
		}
	}
}

func TestSplitConns(t *testing.T) {
	s := &netBenchSuite{opts: &bench.Options{}}
	// Without pinned CPUs the far end counts as 2 CPUs.
	for conns, want := range map[int][2]int{1: {1, 1}, 2: {2, 1}, 3: {1, 3}, 4: {2, 2}, 96: {2, 48}} {
		if threads, per := s.splitConns(conns); threads != want[0] || per != want[1] {
			t.Errorf("splitConns(%d) = %d, %d, want %d, %d", conns, threads, per, want[0], want[1])
		}
	}
}
