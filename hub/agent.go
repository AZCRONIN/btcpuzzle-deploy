package main

import (
	"bytes"
	"encoding/json"
	"io"
	"math/big"
	"net/http"
	"strconv"
	"strings"
)

func parseAgentRoute(requestPath string) (token, deviceID string, rest []string, ok bool) {
	if !strings.HasPrefix(requestPath, "/agent/") {
		return "", "", nil, false
	}
	parts := strings.Split(strings.TrimPrefix(requestPath, "/agent/"), "/")
	if len(parts) < 2 || parts[0] == "" {
		return "", "", nil, false
	}
	token = parts[0]
	idx := 1
	if parts[1] == "d" {
		if len(parts) < 4 || parts[2] == "" {
			return "", "", nil, false
		}
		deviceID = parts[2]
		idx = 3
	}
	if idx >= len(parts) || parts[idx] == "" {
		return "", "", nil, false
	}
	return token, deviceID, parts[idx:], true
}

func (s *Server) handleAgent(w http.ResponseWriter, r *http.Request) {
	token, deviceID, rest, ok := parseAgentRoute(r.URL.Path)
	if !ok || !validRelayToken(token, s.cfg.RelayToken) {
		http.NotFound(w, r)
		return
	}
	action := rest[0]
	switch action {
	case "commands":
		if len(rest) == 1 {
			s.handleAgentCommands(w, r, deviceID)
			return
		}
		if len(rest) == 3 && rest[2] == "result" {
			commandID, err := strconv.ParseInt(rest[1], 10, 64)
			if err != nil {
				http.NotFound(w, r)
				return
			}
			s.handleAgentCommandResult(w, r, deviceID, commandID)
			return
		}
		http.NotFound(w, r)
		return
	case "register", "progress", "metrics":
		if len(rest) != 1 {
			http.NotFound(w, r)
			return
		}
	default:
		http.NotFound(w, r)
		return
	}
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxJSONRequestBytes))
	if err != nil {
		writeJSON(w, http.StatusRequestEntityTooLarge, map[string]any{"error": "request body too large"})
		return
	}

	switch action {
	case "register":
		s.handleAgentRegister(w, r, deviceID, body)
	case "progress":
		s.handleAgentProgress(w, r, deviceID, body)
	case "metrics":
		s.handleAgentMetrics(w, r, deviceID, body)
	}
}

func (s *Server) handleAgentRegister(w http.ResponseWriter, r *http.Request, pathDeviceID string, body []byte) {
	var req RegisterRequest
	decoder := json.NewDecoder(bytes.NewReader(body))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid JSON"})
		return
	}
	deviceID := pathDeviceID
	if deviceID == "" {
		deviceID = req.DeviceID
	}
	if deviceID == "" {
		deviceID = req.Hostname
	}
	if deviceID == "" {
		deviceID = req.WorkerName
	}
	deviceID = sanitizeDeviceID(deviceID, "")
	if deviceID == "unknown" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "device id is required"})
		return
	}
	req.DeviceID = deviceID
	req.Hostname = sanitizeDeviceID(req.Hostname, deviceID)
	req.Backend = truncateString(strings.ToLower(req.Backend), 32)
	req.MinerMode = normalizeMinerMode(req.MinerMode)
	if req.MinerMode == "" {
		req.MinerMode = "btcpuzzle"
	}
	req.CPUModel = truncateString(req.CPUModel, 200)
	req.ClientVersion = truncateString(req.ClientVersion, 64)
	if req.Puzzle < 0 || req.Puzzle > 1_000_000 {
		req.Puzzle = 0
	}
	if req.CPUThreads < 0 || req.CPUThreads > 4096 {
		req.CPUThreads = 0
	}
	if req.CPUTotalThreads < 0 || req.CPUTotalThreads > 4096 {
		req.CPUTotalThreads = 0
	}
	if err := s.store.upsertDevice(r.Context(), req, unixNow()); err != nil {
		s.logger.Printf("device registration failed: %v", err)
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "database error"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "device_id": deviceID})
}

func (s *Server) handleAgentMetrics(w http.ResponseWriter, r *http.Request, pathDeviceID string, body []byte) {
	var req MetricsRequest
	decoder := json.NewDecoder(bytes.NewReader(body))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid JSON"})
		return
	}
	if strings.TrimSpace(req.WorkerName) == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "worker_name is required"})
		return
	}
	req.WorkerName = sanitizeWorkerName(req.WorkerName)
	req.MinerMode = normalizeMinerMode(req.MinerMode)
	if req.MinerMode == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid miner_mode"})
		return
	}
	req.Backend = truncateString(strings.ToLower(req.Backend), 32)
	if req.Backend == "" {
		req.Backend = "cpu"
	}
	req.DeviceID = pathDeviceID
	if req.DeviceID == "" {
		req.DeviceID = req.WorkerName
	}
	req.DeviceID = sanitizeDeviceID(req.DeviceID, req.WorkerName)
	if req.DeviceID == "unknown" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "device id is required"})
		return
	}
	if err := s.store.recordMetrics(r.Context(), req, unixNow()); err != nil {
		s.logger.Printf("metrics update failed: %v", err)
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "database error"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) handleAgentProgress(w http.ResponseWriter, r *http.Request, pathDeviceID string, body []byte) {
	var req ProgressRequest
	decoder := json.NewDecoder(bytes.NewReader(body))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid JSON"})
		return
	}
	if req.WorkerName == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "worker_name is required"})
		return
	}
	if req.Puzzle < 0 || req.Puzzle > 1_000_000 {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid puzzle"})
		return
	}
	if _, ok := parseHexBigInt(req.RangeHex); !ok {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid range_hex"})
		return
	}
	total, ok := rangeTotal(req.WorkloadStart, req.WorkloadEnd)
	if !ok {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid workload range"})
		return
	}
	done, ok := new(big.Int).SetString(req.Done, 10)
	if !ok || done.Sign() < 0 || done.Cmp(total) > 0 {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid progress offset"})
		return
	}
	now := unixNow()
	if req.SavedAt <= 0 || req.SavedAt > now+86400 {
		req.SavedAt = now
	}
	deviceID := pathDeviceID
	if deviceID == "" {
		deviceID = req.DeviceID
	}
	if deviceID == "" {
		deviceID = req.WorkerName
	}
	deviceID = sanitizeDeviceID(deviceID, "unknown")
	req.DeviceID = deviceID
	req.WorkerName = sanitizeWorkerName(req.WorkerName)
	req.RangeHex = truncateString(strings.ToUpper(req.RangeHex), 128)
	if err := s.store.recordProgress(r.Context(), req, total, now); err != nil {
		s.logger.Printf("progress update failed: %v", err)
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "database error"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}
