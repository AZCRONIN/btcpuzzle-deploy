package main

import (
	"math/big"
	"strconv"
	"strings"
	"time"
)

type Device struct {
	DeviceID        string `json:"device_id"`
	Hostname        string `json:"hostname"`
	DisplayName     string `json:"display_name"`
	Backend         string `json:"backend"`
	MinerMode       string `json:"miner_mode"`
	XMRAvailable    bool   `json:"xmr_available"`
	CPUThreads      int    `json:"cpu_threads"`
	CPUTotalThreads int    `json:"cpu_total_threads"`
	CPUModel        string `json:"cpu_model"`
	ClientVer       string `json:"client_version"`
	Puzzle          int    `json:"puzzle"`
	LastSeen        int64  `json:"-"`
	UpdatedAt       int64  `json:"-"`
}

type Worker struct {
	ID                string  `json:"id"`
	DeviceID          string  `json:"device_id"`
	Hostname          string  `json:"hostname"`
	DisplayName       string  `json:"display_name"`
	WorkerName        string  `json:"worker_name"`
	Puzzle            int     `json:"puzzle"`
	Backend           string  `json:"backend"`
	MinerMode         string  `json:"miner_mode"`
	XMRAvailable      bool    `json:"xmr_available"`
	CPUThreads        int     `json:"cpu_threads"`
	CPUTotalThreads   int     `json:"cpu_total_threads"`
	CPUModel          string  `json:"cpu_model"`
	ClientVersion     string  `json:"client_version"`
	Model             string  `json:"model"`
	DeviceCount       int     `json:"device_count"`
	Speed             float64 `json:"speed"`
	SpeedFormatted    string  `json:"speed_formatted"`
	XMRHashrate       float64 `json:"xmr_hashrate"`
	XMRHashrateText   string  `json:"xmr_hashrate_formatted"`
	XMRHashrate1m     float64 `json:"xmr_hashrate_1m"`
	XMRHashrate15m    float64 `json:"xmr_hashrate_15m"`
	XMRSharesGood     int64   `json:"xmr_shares_good"`
	XMRSharesTotal    int64   `json:"xmr_shares_total"`
	XMRUptime         int64   `json:"xmr_uptime"`
	XMRHugePagesAlloc int64   `json:"xmr_hugepages_allocated"`
	XMRHugePagesTotal int64   `json:"xmr_hugepages_total"`
	XMRConnected      bool    `json:"xmr_connected"`
	RangeHex          string  `json:"range_hex"`
	Online            bool    `json:"online"`
	ServiceActive     bool    `json:"service_active"`
	Paused            bool    `json:"paused"`
	OnlineSeconds     int64   `json:"online_seconds"`
	TotalOnlineSecs   int64   `json:"total_online_seconds"`
	LastSeen          int64   `json:"last_seen"`
	LastSeenAgo       int64   `json:"last_seen_ago"`
	RangesScanned     int64   `json:"ranges_scanned"`
	ProgressPercent   float64 `json:"progress_percent"`
	ProgressAvailable bool    `json:"progress_available"`
	ProgressDone      string  `json:"progress_done"`
	ProgressTotal     string  `json:"progress_total"`
	ProgressSavedAt   int64   `json:"progress_saved_at"`
	ProgressStale     bool    `json:"progress_stale"`
	ETASeconds        int64   `json:"eta_seconds"`
	UpdatedAt         int64   `json:"updated_at"`
}

type FoundKey struct {
	ID           int64  `json:"id"`
	DeviceID     string `json:"device_id"`
	WorkerName   string `json:"worker_name"`
	Puzzle       int    `json:"puzzle"`
	Address      string `json:"address"`
	RangeHex     string `json:"range_hex"`
	EncryptedKey string `json:"encrypted_key"`
	FoundAt      int64  `json:"found_at"`
	TGSent       bool   `json:"tg_sent"`
}

type DashboardSummary struct {
	TotalWorkers int     `json:"total_workers"`
	Online       int     `json:"online"`
	Offline      int     `json:"offline"`
	TotalSpeed   float64 `json:"total_speed"`
	SpeedText    string  `json:"speed_formatted"`
	TotalXMRHash float64 `json:"total_xmr_hashrate"`
	XMRHashText  string  `json:"xmr_hashrate_formatted"`
}

type Dashboard struct {
	Now                 int64            `json:"now"`
	OfflineAfterSeconds int64            `json:"offline_after_seconds"`
	Summary             DashboardSummary `json:"summary"`
	Workers             []Worker         `json:"workers"`
	FoundKeys           []FoundKey       `json:"found_keys"`
	RecentCommands      []CommandRecord  `json:"recent_commands"`
	TelegramConfigured  bool             `json:"telegram_configured"`
	DashboardUpdatedAt  int64            `json:"dashboard_updated_at"`
}

type RegisterRequest struct {
	DeviceID        string `json:"device_id"`
	Hostname        string `json:"hostname"`
	WorkerName      string `json:"worker_name"`
	Backend         string `json:"backend"`
	MinerMode       string `json:"miner_mode"`
	XMRAvailable    bool   `json:"xmr_available"`
	Puzzle          int    `json:"puzzle"`
	CPUThreads      int    `json:"cpu_threads"`
	CPUTotalThreads int    `json:"cpu_total_threads"`
	CPUModel        string `json:"cpu_model"`
	ClientVersion   string `json:"client_version"`
}

type MetricsRequest struct {
	DeviceID          string  `json:"device_id"`
	WorkerName        string  `json:"worker_name"`
	Backend           string  `json:"backend"`
	MinerMode         string  `json:"miner_mode"`
	XMRAvailable      bool    `json:"xmr_available"`
	ServiceActive     bool    `json:"service_active"`
	Puzzle            int     `json:"puzzle"`
	CPUThreads        int     `json:"cpu_threads"`
	XMRHashrate       float64 `json:"xmr_hashrate"`
	XMRHashrate1m     float64 `json:"xmr_hashrate_1m"`
	XMRHashrate15m    float64 `json:"xmr_hashrate_15m"`
	XMRSharesGood     int64   `json:"xmr_shares_good"`
	XMRSharesTotal    int64   `json:"xmr_shares_total"`
	XMRUptime         int64   `json:"xmr_uptime"`
	XMRHugePagesAlloc int64   `json:"xmr_hugepages_allocated"`
	XMRHugePagesTotal int64   `json:"xmr_hugepages_total"`
	XMRConnected      bool    `json:"xmr_connected"`
}

type ProgressRequest struct {
	DeviceID      string `json:"device_id"`
	WorkerName    string `json:"worker_name"`
	Puzzle        int    `json:"puzzle"`
	RangeHex      string `json:"range_hex"`
	WorkloadStart string `json:"workload_start"`
	WorkloadEnd   string `json:"workload_end"`
	Done          string `json:"done"`
	SavedAt       int64  `json:"saved_at"`
}

type CommandRecord struct {
	ID          int64  `json:"id"`
	DeviceID    string `json:"device_id"`
	Action      string `json:"action"`
	Value       string `json:"value"`
	Status      string `json:"status"`
	Result      string `json:"result"`
	CreatedAt   int64  `json:"created_at"`
	DeliveredAt int64  `json:"delivered_at"`
	CompletedAt int64  `json:"completed_at"`
}

func unixNow() int64 {
	return time.Now().Unix()
}

func parseHexBigInt(value string) (*big.Int, bool) {
	if value == "" || len(value) > 128 {
		return nil, false
	}
	for _, c := range value {
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')) {
			return nil, false
		}
	}
	n := new(big.Int)
	if _, ok := n.SetString(value, 16); !ok {
		return nil, false
	}
	return n, true
}

// rangeTotal mirrors the official client: workloadEnd and workloadStart are
// offsets inside the range's hex block, so count = end - start + 1.
func rangeTotal(workloadStart, workloadEnd string) (*big.Int, bool) {
	start, ok := parseHexBigInt(workloadStart)
	if !ok {
		return nil, false
	}
	end, ok := parseHexBigInt(workloadEnd)
	if !ok || end.Cmp(start) < 0 {
		return nil, false
	}
	total := new(big.Int).Sub(end, start)
	total.Add(total, big.NewInt(1))
	return total, true
}

func formatSpeed(keysPerSecond float64) string {
	if keysPerSecond <= 0 || keysPerSecond != keysPerSecond {
		return "0 keys/s"
	}
	units := []string{"keys/s", "kkeys/s", "Mkeys/s", "Gkeys/s", "Tkeys/s", "Pkeys/s", "Ekeys/s"}
	value := keysPerSecond
	idx := 0
	for value >= 1000 && idx < len(units)-1 {
		value /= 1000
		idx++
	}
	if idx == 0 {
		return formatFixed(value, 0) + " " + units[idx]
	}
	decimals := 2
	if value >= 100 {
		decimals = 1
	}
	return formatFixed(value, decimals) + " " + units[idx]
}

func formatHashrate(hashesPerSecond float64) string {
	if hashesPerSecond <= 0 || hashesPerSecond != hashesPerSecond {
		return "0 H/s"
	}
	units := []string{"H/s", "kH/s", "MH/s", "GH/s", "TH/s", "PH/s"}
	value := hashesPerSecond
	idx := 0
	for value >= 1000 && idx < len(units)-1 {
		value /= 1000
		idx++
	}
	decimals := 2
	if value >= 100 {
		decimals = 1
	}
	return formatFixed(value, decimals) + " " + units[idx]
}

func normalizeMinerMode(raw string) string {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "btcpuzzle", "btc", "puzzle":
		return "btcpuzzle"
	case "xmr", "monero":
		return "xmr"
	default:
		return ""
	}
}

func formatFixed(value float64, decimals int) string {
	s := strconv.FormatFloat(value, 'f', decimals, 64)
	if strings.Contains(s, ".") {
		s = strings.TrimRight(strings.TrimRight(s, "0"), ".")
	}
	return s
}

func formatUnixTime(ts int64) string {
	if ts <= 0 {
		return "-"
	}
	zone := time.FixedZone("UTC+8", 8*60*60)
	return time.Unix(ts, 0).In(zone).Format("2006-01-02 15:04:05 UTC+8")
}
