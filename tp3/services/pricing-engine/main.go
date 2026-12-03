// pricing-engine (Service B): GET /price.
// No telemetry library: Beyla observes it from the kernel.
//
// Environment variables (fault injection):
//   BASE_LATENCY_MS   latency added to every request (default 0)
//   SLOW_RATIO        share of requests that take SLOW_LATENCY_MS instead (0..1, default 0)
//   SLOW_LATENCY_MS   latency of those slow requests (default 0)
//   ERROR_RATE        share of requests answered with HTTP 500 (0..1, default 0)
//   CPU_WORK          SHA-256 rounds computed per request, i.e. CPU cost (default 0)
package main

import (
	"crypto/sha256"
	"encoding/json"
	"log"
	"math/rand/v2"
	"net/http"
	"os"
	"strconv"
	"time"
)

func envFloat(name string, def float64) float64 {
	if v, err := strconv.ParseFloat(os.Getenv(name), 64); err == nil {
		return v
	}
	return def
}

var (
	baseLatency = time.Duration(envFloat("BASE_LATENCY_MS", 0)) * time.Millisecond
	slowLatency = time.Duration(envFloat("SLOW_LATENCY_MS", 0)) * time.Millisecond
	slowRatio   = envFloat("SLOW_RATIO", 0)
	errorRate   = envFloat("ERROR_RATE", 0)
	cpuWork     = int(envFloat("CPU_WORK", 0))
)

var catalog = map[string]float64{"book": 12.5, "pen": 1.2, "laptop": 899}

func burnCPU(rounds int) byte {
	sum := sha256.Sum256([]byte("pricing"))
	for i := 0; i < rounds; i++ {
		sum = sha256.Sum256(sum[:])
	}
	return sum[0]
}

func price(w http.ResponseWriter, r *http.Request) {
	burnCPU(cpuWork)

	if rand.Float64() < slowRatio {
		time.Sleep(slowLatency)
	} else {
		time.Sleep(baseLatency)
	}

	if rand.Float64() < errorRate {
		http.Error(w, `{"error":"pricing failure"}`, http.StatusInternalServerError)
		return
	}

	product := r.URL.Query().Get("product_id")
	unit, ok := catalog[product]
	if !ok {
		http.Error(w, `{"error":"unknown product"}`, http.StatusNotFound)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]any{"product_id": product, "unit_price": unit})
}

func main() {
	http.HandleFunc("GET /price", price)
	http.HandleFunc("GET /healthz", func(w http.ResponseWriter, r *http.Request) { w.Write([]byte("ok")) })
	log.Printf("pricing-engine on :8080 base=%v slow=%v@%.2f errors=%.2f cpu=%d",
		baseLatency, slowLatency, slowRatio, errorRate, cpuWork)
	log.Fatal(http.ListenAndServe(":8080", nil))
}
