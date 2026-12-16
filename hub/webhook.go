package main

import (
	"crypto/sha256"
	"encoding/hex"
	"net/http"
	"strconv"
	"strings"
)

func parseHookPath(requestPath string) (token, deviceID string, ok bool) {
	if !strings.HasPrefix(requestPath, "/hook/") {
		return "", "", false
	}
	parts := strings.Split(strings.TrimPrefix(requestPath, "/hook/"), "/")
	if len(parts) < 1 || parts[0] == "" {
		return "", "", false
	}
	token = parts[0]
	switch len(parts) {
	case 1:
		return token, "", true
	case 3:
		if parts[1] != "d" || parts[2] == "" {
			return "", "", false
		}
		return token, parts[2], true
	default:
		return "", "", false
	}
}

func sha256Fingerprint(parts ...string) string {
	h := sha256.New()
	for _, part := range parts {
		_, _ = h.Write([]byte(part))
		_, _ = h.Write([]byte{0})
	}
	return hex.EncodeToString(h.Sum(nil))
}

func plainText(w http.ResponseWriter, status int, value string) {
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	_, _ = w.Write([]byte(value))
}

func (s *Server) handleWebhook(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	token, deviceID, ok := parseHookPath(r.URL.Path)
	if !ok || !validRelayToken(token, s.cfg.RelayToken) {
		http.NotFound(w, r)
		return
	}
	// The official webhook uses an empty body; cap it defensively in case a
	// future client adds a small JSON body.
	r.Body = http.MaxBytesReader(w, r.Body, maxJSONRequestBytes)

	status := strings.TrimSpace(r.Header.Get("Status"))
	workerName := truncateString(r.Header.Get("Workername"), 64)
	if workerName == "" {
		workerName = "worker"
	}
	puzzle, _ := strconv.Atoi(strings.TrimSpace(r.Header.Get("Targetpuzzle")))
	if puzzle < 0 || puzzle > 1_000_000 {
		puzzle = 0
	}
	deviceID = sanitizeDeviceID(deviceID, workerName)
	now := unixNow()

	switch status {
	case "workerStarted":
		if err := s.store.touchWorkerStarted(r.Context(), deviceID, workerName, puzzle, now); err != nil {
			s.logger.Printf("workerStarted update failed: %v", err)
			plainText(w, http.StatusInternalServerError, "false")
			return
		}
		plainText(w, http.StatusOK, "true")

	case "workerExited":
		if err := s.store.markWorkerExited(r.Context(), deviceID, workerName, now); err != nil {
			s.logger.Printf("workerExited update failed: %v", err)
			plainText(w, http.StatusInternalServerError, "false")
			return
		}
		plainText(w, http.StatusOK, "true")

	case "rangeScanned":
		rangeHex := truncateString(r.Header.Get("HEX"), 128)
		securityHash := truncateString(r.Header.Get("Securityhash"), 256)
		fingerprint := sha256Fingerprint("rangeScanned", deviceID, workerName,
			strconv.Itoa(puzzle), rangeHex, securityHash)
		first, err := s.store.recordEvent(r.Context(), fingerprint, status, deviceID, workerName, now)
		if err != nil {
			s.logger.Printf("rangeScanned event failed: %v", err)
			plainText(w, http.StatusInternalServerError, "false")
			return
		}
		if first {
			if err := s.store.incrementRangesScanned(r.Context(), deviceID, workerName, puzzle, now); err != nil {
				s.logger.Printf("rangeScanned counter failed: %v", err)
				plainText(w, http.StatusInternalServerError, "false")
				return
			}
		}
		plainText(w, http.StatusOK, "true")

	case "keyFound":
		s.handleKeyFoundWebhook(w, r, deviceID, workerName, puzzle, now)

	default:
		// Unknown/future statuses are acknowledged without notifying Telegram.
		plainText(w, http.StatusOK, "true")
	}
}

func (s *Server) handleKeyFoundWebhook(w http.ResponseWriter, r *http.Request, deviceID, workerName string, puzzle int, now int64) {
	encryptedFlag := strings.ToLower(strings.TrimSpace(r.Header.Get("Encrypted")))
	if encryptedFlag != "true" && encryptedFlag != "1" {
		s.logger.Printf("rejected plaintext keyFound webhook without storing it")
		plainText(w, http.StatusBadRequest, "false")
		return
	}
	encryptedKey := strings.TrimSpace(r.Header.Get("PrivateKey"))
	if encryptedKey == "" || len(encryptedKey) > 16_384 {
		plainText(w, http.StatusBadRequest, "false")
		return
	}
	address := truncateString(r.Header.Get("Address"), 128)
	rangeHex := truncateString(r.Header.Get("HEX"), 128)
	key := FoundKey{
		DeviceID:     deviceID,
		WorkerName:   workerName,
		Puzzle:       puzzle,
		Address:      address,
		RangeHex:     rangeHex,
		EncryptedKey: encryptedKey,
		FoundAt:      now,
	}
	fingerprint := sha256Fingerprint("keyFound", deviceID, workerName,
		strconv.Itoa(puzzle), address, rangeHex, encryptedKey)
	stored, _, err := s.store.storeFoundKey(r.Context(), key, fingerprint)
	if err != nil {
		s.logger.Printf("keyFound store failed: %v", err)
		plainText(w, http.StatusInternalServerError, "false")
		return
	}

	if !stored.TGSent {
		if s.telegramConfigured() {
			if err := s.telegram.SendFoundKey(r.Context(), stored); err != nil {
				s.logger.Printf("keyFound stored but Telegram delivery failed: %v", err)
				plainText(w, http.StatusServiceUnavailable, "false")
				return
			}
		}
		if err := s.store.markFoundKeyTGSent(r.Context(), stored.ID, unixNow()); err != nil {
			s.logger.Printf("keyFound Telegram-sent marker failed: %v", err)
			plainText(w, http.StatusInternalServerError, "false")
			return
		}
	}
	plainText(w, http.StatusOK, "true")
}
