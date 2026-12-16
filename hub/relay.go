package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strconv"
	"strings"
	"time"
)

const maxProxyResponseBytes = 4 << 20

var hopByHopHeaders = map[string]struct{}{
	"Connection":          {},
	"Keep-Alive":          {},
	"Proxy-Authenticate":  {},
	"Proxy-Authorization": {},
	"Te":                  {},
	"Trailer":             {},
	"Transfer-Encoding":   {},
	"Upgrade":             {},
}

func skipUpstreamRequestHeader(key string) bool {
	if _, ok := hopByHopHeaders[http.CanonicalHeaderKey(key)]; ok {
		return true
	}
	switch http.CanonicalHeaderKey(key) {
	case "Host", "Content-Length", "Accept-Encoding", "Cookie", "Authorization",
		"X-Real-Ip", "X-Forwarded-For", "X-Forwarded-Host", "X-Forwarded-Proto",
		"Cf-Connecting-Ip", "Forwarded":
		return true
	default:
		return false
	}
}

func parseRelayPath(requestPath string) (token, deviceID, rest string, ok bool) {
	if !strings.HasPrefix(requestPath, "/r/") {
		return "", "", "", false
	}
	parts := strings.Split(strings.TrimPrefix(requestPath, "/r/"), "/")
	if len(parts) < 3 || parts[0] == "" {
		return "", "", "", false
	}
	token = parts[0]
	idx := 1
	if parts[1] == "d" {
		if len(parts) < 5 || parts[2] == "" {
			return "", "", "", false
		}
		deviceID = parts[2]
		idx = 3
	}
	if idx >= len(parts) || parts[idx] != "api" {
		return "", "", "", false
	}
	rest = strings.Join(parts[idx+1:], "/")
	if rest == "" {
		return "", "", "", false
	}
	return token, deviceID, rest, true
}

func validUpstreamRest(rest string) bool {
	if rest == "" || len(rest) > 240 {
		return false
	}
	parts := strings.Split(rest, "/")
	if len(parts) < 2 || len(parts) > 8 || parts[0] != "puzzle" {
		return false
	}
	if parts[1] != "available" {
		if parts[1] == "" {
			return false
		}
		for _, c := range parts[1] {
			if c < '0' || c > '9' {
				return false
			}
		}
	}
	for _, part := range parts[2:] {
		if part == "" || part == "." || part == ".." {
			return false
		}
		for _, c := range part {
			if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
				(c >= '0' && c <= '9') || c == '_' || c == '-' || c == '.' || c == '~') {
				return false
			}
		}
	}
	return true
}

func pathPuzzleCode(rest string) int {
	parts := strings.Split(rest, "/")
	if len(parts) < 2 {
		return 0
	}
	n, err := strconv.Atoi(parts[1])
	if err != nil || n < 0 || n > 1_000_000 {
		return 0
	}
	return n
}

func isRangePingPath(rest string) bool {
	return strings.HasPrefix(rest, "puzzle/") && strings.HasSuffix(rest, "/range/ping")
}

func isRangeRequestPath(rest string) bool {
	return strings.HasPrefix(rest, "puzzle/") && strings.HasSuffix(rest, "/range")
}

func (s *Server) handleRelay(w http.ResponseWriter, r *http.Request) {
	token, deviceID, rest, ok := parseRelayPath(r.URL.Path)
	if !ok || !validRelayToken(token, s.cfg.RelayToken) {
		http.NotFound(w, r)
		return
	}
	if !validUpstreamRest(rest) {
		http.NotFound(w, r)
		return
	}
	switch r.Method {
	case http.MethodGet, http.MethodPut, http.MethodPatch, http.MethodPost:
	default:
		w.Header().Set("Allow", "GET, PUT, PATCH, POST")
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}

	var bodyBytes []byte
	if r.Body != nil {
		limited := http.MaxBytesReader(w, r.Body, maxProxyRequestBytes)
		var err error
		bodyBytes, err = io.ReadAll(limited)
		if err != nil {
			var maxErr *http.MaxBytesError
			if errors.As(err, &maxErr) {
				writeJSON(w, http.StatusRequestEntityTooLarge, map[string]any{"error": "request body too large"})
				return
			}
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "could not read request body"})
			return
		}
	}

	upstreamURL := *s.cfg.UpstreamAPI
	upstreamURL.Path = strings.TrimRight(upstreamURL.Path, "/") + "/" + rest
	upstreamURL.RawQuery = r.URL.RawQuery

	upstreamReq, err := http.NewRequestWithContext(r.Context(), r.Method, upstreamURL.String(), bytes.NewReader(bodyBytes))
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]any{"error": "could not construct upstream request"})
		return
	}
	for key, values := range r.Header {
		if skipUpstreamRequestHeader(key) {
			continue
		}
		for _, value := range values {
			upstreamReq.Header.Add(key, value)
		}
	}
	if upstreamReq.Header.Get("User-Agent") == "" {
		upstreamReq.Header.Set("User-Agent", "btcpuzzle-hub/"+version)
	}
	upstreamReq.Host = upstreamURL.Host

	resp, err := s.upstreamClient.Do(upstreamReq)
	if err != nil {
		s.logger.Printf("upstream request failed for %s (method=%s): %v", rest, r.Method, err)
		writeJSON(w, http.StatusBadGateway, map[string]any{"error": "upstream unavailable"})
		return
	}
	defer resp.Body.Close()

	responseBody, err := io.ReadAll(io.LimitReader(resp.Body, maxProxyResponseBytes+1))
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]any{"error": "upstream response read failed"})
		return
	}
	if len(responseBody) > maxProxyResponseBytes {
		writeJSON(w, http.StatusBadGateway, map[string]any{"error": "upstream response too large"})
		return
	}

	for key, values := range resp.Header {
		canonical := http.CanonicalHeaderKey(key)
		if _, hop := hopByHopHeaders[canonical]; hop {
			continue
		}
		if canonical == "Content-Length" || canonical == "Set-Cookie" {
			continue
		}
		for _, value := range values {
			w.Header().Add(key, value)
		}
	}
	w.WriteHeader(resp.StatusCode)
	_, _ = w.Write(responseBody)

	if resp.StatusCode >= 200 && resp.StatusCode < 300 {
		workerName := r.Header.Get("WorkerName")
		if workerName == "" && deviceID == "" {
			return
		}
		switch {
		case r.Method == http.MethodPatch && isRangePingPath(rest):
			s.recordPingFromRelay(r, deviceID, workerName, pathPuzzleCode(rest))
		case r.Method == http.MethodGet && isRangeRequestPath(rest):
			s.recordRangeFromRelay(deviceID, workerName, pathPuzzleCode(rest), responseBody)
		}
	}
}

func (s *Server) recordPingFromRelay(r *http.Request, deviceID, workerName string, puzzle int) {
	speed := 0.0
	if raw := strings.TrimSpace(r.Header.Get("Speed")); raw != "" {
		if parsed, err := strconv.ParseFloat(raw, 64); err == nil && parsed >= 0 {
			speed = parsed
		}
	}
	deviceCount := 0
	if raw := strings.TrimSpace(r.Header.Get("GPUCount")); raw != "" {
		if parsed, err := strconv.Atoi(raw); err == nil {
			deviceCount = parsed
		}
	}
	model := truncateString(r.Header.Get("GPUName"), 200)
	rangeHex := truncateString(r.Header.Get("Hex"), 128)
	if rangeHex == "" {
		rangeHex = truncateString(r.Header.Get("HEX"), 128)
	}
	if err := s.store.recordPing(r.Context(), deviceID, workerName, puzzle, model, deviceCount, speed, rangeHex, unixNow()); err != nil {
		s.logger.Printf("record ping failed: %v", err)
	}
}

type rangeResponse struct {
	Hex           string `json:"hex"`
	PuzzleCode    int    `json:"puzzleCode"`
	WorkloadStart string `json:"workloadStart"`
	WorkloadEnd   string `json:"workloadEnd"`
}

func (s *Server) recordRangeFromRelay(deviceID, workerName string, puzzle int, body []byte) {
	var resp rangeResponse
	if err := json.Unmarshal(body, &resp); err != nil {
		return
	}
	if resp.PuzzleCode > 0 {
		puzzle = resp.PuzzleCode
	}
	if resp.Hex == "" {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := s.store.recordRangeAssignment(ctx, deviceID, workerName, puzzle, resp.Hex, unixNow()); err != nil {
		s.logger.Printf("record range assignment failed: %v", err)
	}
}
