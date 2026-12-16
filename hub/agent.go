package main

import (
	"encoding/json"
	"io"
	"math/big"
	"net/http"
	"strings"
)

func parseAgentPath(requestPath string) (token, deviceID, action string, ok bool) {
	if !strings.HasPrefix(requestPath, "/agent/") {
		return "", "", "", false
	}
	parts := strings.Split(strings.TrimPrefix(requestPath, "/agent/"), "/")
	if len(parts) < 2 || parts[0] == "" {
		return "", "", "", false
	}
	token = parts[0]
	switch {
	case len(parts) == 2:
		return token, "", parts[1], true
	case len(parts) == 4 && parts[1] == "d" && parts[2] != "":
		return token, parts[2], parts[3], true
	default:
		return "", "", "", false
	}
}

func (s *Server) handleAgent(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	token, deviceID, action, ok := parseAgentPath(r.URL.Path)
	if !ok || !validRelayToken(token, s.cfg.RelayToken) {
		http.NotFound(w, r)
		return
	}
	if action != "register" && action != "progress" {
		http.NotFound(w, r)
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
	}
}

func (s *Server) handleAgentRegister(w http.ResponseWriter, r *http.Request, pathDeviceID string, body []byte) {
	var req RegisterRequest
	decoder := json.NewDecoder(strings.NewReader(string(body)))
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
	req.ClientVersion = truncateString(req.ClientVersion, 64)
	if req.Puzzle < 0 || req.Puzzle > 1_000_000 {
		req.Puzzle = 0
	}
	if req.CPUThreads < 0 || req.CPUThreads > 4096 {
		req.CPUThreads = 0
	}
	if err := s.store.upsertDevice(r.Context(), req, unixNow()); err != nil {
		s.logger.Printf("device registration failed: %v", err)
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "database error"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "device_id": deviceID})
}

func (s *Server) handleAgentProgress(w http.ResponseWriter, r *http.Request, pathDeviceID string, body []byte) {
	var req ProgressRequest
	decoder := json.NewDecoder(strings.NewReader(string(body)))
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
