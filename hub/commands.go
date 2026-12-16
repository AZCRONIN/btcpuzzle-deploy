package main

import (
	"database/sql"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strconv"
	"strings"
	"time"
	"unicode"
)

type queuedCommand struct {
	ID     int64  `json:"id"`
	Action string `json:"action"`
	Value  string `json:"value"`
}

type batchCommandRequest struct {
	Action    string   `json:"action"`
	DeviceIDs []string `json:"device_ids"`
}

type batchQueuedItem struct {
	DeviceID  string `json:"device_id"`
	CommandID int64  `json:"command_id"`
}

type batchSkippedItem struct {
	DeviceID string `json:"device_id"`
	Reason   string `json:"reason"`
}

func commandValueString(value any) string {
	switch typed := value.(type) {
	case string:
		return strings.TrimSpace(typed)
	case float64:
		return strconv.FormatFloat(typed, 'f', -1, 64)
	default:
		return ""
	}
}

func validDisplayName(value string) bool {
	runes := []rune(strings.TrimSpace(value))
	if len(runes) == 0 || len(runes) > 40 {
		return false
	}
	for _, r := range runes {
		if unicode.IsControl(r) {
			return false
		}
	}
	return true
}

func (s *Server) handleCommands(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	if !s.validSession(r) {
		writeJSON(w, http.StatusUnauthorized, map[string]any{"error": "unauthorized"})
		return
	}
	if strings.TrimSpace(r.Header.Get("X-Requested-With")) != "btcpuzzle-hub" {
		writeJSON(w, http.StatusForbidden, map[string]any{"error": "missing request marker"})
		return
	}
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxJSONRequestBytes))
	if err != nil {
		writeJSON(w, http.StatusRequestEntityTooLarge, map[string]any{"error": "request body too large"})
		return
	}
	var payload struct {
		DeviceID string `json:"device_id"`
		Action   string `json:"action"`
		Value    any    `json:"value"`
	}
	if err := json.Unmarshal(body, &payload); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid JSON"})
		return
	}
	deviceID := sanitizeDeviceID(payload.DeviceID, "")
	if deviceID == "unknown" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid device_id"})
		return
	}
	action := strings.ToLower(strings.TrimSpace(payload.Action))
	value := commandValueString(payload.Value)
	meta, err := s.store.deviceCommandMeta(r.Context(), deviceID)
	if err != nil {
		s.logger.Printf("command device lookup failed: %v", err)
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "database error"})
		return
	}
	if !meta.Exists {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "device not found"})
		return
	}
	now := unixNow()

	switch action {
	case "rename":
		if !validDisplayName(value) {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "显示名称需要 1–40 个字符，且不能包含控制字符"})
			return
		}
		if err := s.store.setDisplayName(r.Context(), deviceID, value, now); err != nil {
			if errors.Is(err, sql.ErrNoRows) {
				writeJSON(w, http.StatusNotFound, map[string]any{"error": "device not found"})
				return
			}
			s.logger.Printf("rename device failed: %v", err)
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "database error"})
			return
		}
		command, err := s.store.recordImmediateCommand(r.Context(), deviceID, action, value, "display name updated", now)
		if err != nil {
			s.logger.Printf("record rename command failed: %v", err)
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "database error"})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "command": command, "display_name": value})
		return

	case "set_threads":
		if strings.EqualFold(value, "auto") {
			if meta.MinerMode != "xmr" {
				writeJSON(w, http.StatusBadRequest, map[string]any{"error": "只有 XMR 模式支持自动调优"})
				return
			}
			value = "auto"
		} else {
			threads, err := strconv.Atoi(value)
			if err != nil || threads < 0 {
				writeJSON(w, http.StatusBadRequest, map[string]any{"error": "线程数必须是数字，0 表示全部逻辑线程"})
				return
			}
			maxThreads := 4096
			if meta.CPUTotalThreads > 0 {
				maxThreads = meta.CPUTotalThreads
			}
			if threads > maxThreads {
				writeJSON(w, http.StatusBadRequest, map[string]any{
					"error": "线程数不能超过设备逻辑线程总数 " + strconv.Itoa(maxThreads),
				})
				return
			}
		}

	case "restart":
		if value != "" {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "restart 不接受参数"})
			return
		}

	case "start_miner", "stop_miner":
		if value != "" {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": action + " 不接受参数"})
			return
		}

	case "switch_miner":
		value = normalizeMinerMode(value)
		if value == "" {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "矿工类型只能是 xmr 或 btcpuzzle"})
			return
		}
		if value == "xmr" && !meta.XMRAvailable {
			writeJSON(w, http.StatusConflict, map[string]any{"error": "该设备尚未安装 XMRig，请先在设备上重新运行安装器"})
			return
		}

	default:
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "unsupported action"})
		return
	}

	pending, err := s.store.pendingCommandCount(r.Context(), deviceID)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "database error"})
		return
	}
	if pending >= 10 {
		writeJSON(w, http.StatusTooManyRequests, map[string]any{"error": "该设备待执行命令过多，请稍后再试"})
		return
	}
	command, err := s.store.enqueueCommand(r.Context(), deviceID, action, value, now)
	if err != nil {
		s.logger.Printf("enqueue command failed: %v", err)
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "database error"})
		return
	}
	s.notifyDeviceWaiters(deviceID)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "command": command})
}

func (s *Server) handleBatchCommands(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	if !s.validSession(r) {
		writeJSON(w, http.StatusUnauthorized, map[string]any{"error": "unauthorized"})
		return
	}
	if strings.TrimSpace(r.Header.Get("X-Requested-With")) != "btcpuzzle-hub" {
		writeJSON(w, http.StatusForbidden, map[string]any{"error": "missing request marker"})
		return
	}
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxJSONRequestBytes))
	if err != nil {
		writeJSON(w, http.StatusRequestEntityTooLarge, map[string]any{"error": "request body too large"})
		return
	}
	var payload batchCommandRequest
	decoder := json.NewDecoder(strings.NewReader(string(body)))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&payload); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid JSON"})
		return
	}
	action := strings.ToLower(strings.TrimSpace(payload.Action))
	if action != "update_agent" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "unsupported batch action"})
		return
	}
	if len(payload.DeviceIDs) > 2000 {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "too many devices in one batch"})
		return
	}

	var deviceIDs []string
	if len(payload.DeviceIDs) == 0 {
		deviceIDs, err = s.store.listDeviceIDs(r.Context())
		if err != nil {
			s.logger.Printf("list devices for batch failed: %v", err)
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "database error"})
			return
		}
	} else {
		seen := make(map[string]struct{}, len(payload.DeviceIDs))
		deviceIDs = make([]string, 0, len(payload.DeviceIDs))
		for _, raw := range payload.DeviceIDs {
			id := sanitizeDeviceID(raw, "")
			if id == "unknown" {
				continue
			}
			if _, exists := seen[id]; exists {
				continue
			}
			seen[id] = struct{}{}
			deviceIDs = append(deviceIDs, id)
		}
	}

	now := unixNow()
	queued := make([]batchQueuedItem, 0)
	skipped := make([]batchSkippedItem, 0)
	for _, deviceID := range deviceIDs {
		meta, err := s.store.deviceCommandMeta(r.Context(), deviceID)
		if err != nil {
			s.logger.Printf("batch device lookup failed for %s: %v", deviceID, err)
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "database error"})
			return
		}
		if !meta.Exists {
			skipped = append(skipped, batchSkippedItem{DeviceID: deviceID, Reason: "not_found"})
			continue
		}
		pending, err := s.store.pendingCommandCount(r.Context(), deviceID)
		if err != nil {
			s.logger.Printf("batch pending lookup failed for %s: %v", deviceID, err)
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "database error"})
			return
		}
		if pending >= 10 {
			skipped = append(skipped, batchSkippedItem{DeviceID: deviceID, Reason: "queue_full"})
			continue
		}
		alreadyPending, err := s.store.hasPendingAction(r.Context(), deviceID, action)
		if err != nil {
			s.logger.Printf("batch action lookup failed for %s: %v", deviceID, err)
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "database error"})
			return
		}
		if alreadyPending {
			skipped = append(skipped, batchSkippedItem{DeviceID: deviceID, Reason: "already_pending"})
			continue
		}
		command, err := s.store.enqueueCommand(r.Context(), deviceID, action, "", now)
		if err != nil {
			s.logger.Printf("batch enqueue failed for %s: %v", deviceID, err)
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "database error"})
			return
		}
		s.notifyDeviceWaiters(deviceID)
		queued = append(queued, batchQueuedItem{DeviceID: deviceID, CommandID: command.ID})
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"ok":      true,
		"action":  action,
		"queued":  queued,
		"skipped": skipped,
	})
}

func (s *Server) handleAgentCommands(w http.ResponseWriter, r *http.Request, deviceID string) {
	if r.Method != http.MethodGet {
		w.Header().Set("Allow", http.MethodGet)
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	deviceID = sanitizeDeviceID(deviceID, "")
	if deviceID == "unknown" {
		http.NotFound(w, r)
		return
	}
	waitSeconds := 0
	if raw := strings.TrimSpace(r.URL.Query().Get("wait")); raw != "" {
		if parsed, err := strconv.Atoi(raw); err == nil {
			waitSeconds = parsed
		}
	}
	if waitSeconds < 0 {
		waitSeconds = 0
	}
	if waitSeconds > 25 {
		waitSeconds = 25
	}
	deadline := time.Now().Add(time.Duration(waitSeconds) * time.Second)
	for {
		waitCh, cancel := s.registerDeviceWaiter(deviceID)
		command, err := s.store.claimNextCommand(r.Context(), deviceID, unixNow())
		if err != nil {
			cancel()
			s.logger.Printf("claim command failed: %v", err)
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "database error"})
			return
		}
		if command != nil {
			cancel()
			writeJSON(w, http.StatusOK, map[string]any{
				"command": &queuedCommand{ID: command.ID, Action: command.Action, Value: command.Value},
			})
			return
		}
		if waitSeconds == 0 {
			cancel()
			writeJSON(w, http.StatusOK, map[string]any{"command": nil})
			return
		}
		remaining := time.Until(deadline)
		if remaining <= 0 {
			cancel()
			writeJSON(w, http.StatusOK, map[string]any{"command": nil})
			return
		}
		timer := time.NewTimer(remaining)
		select {
		case <-waitCh:
			timer.Stop()
			cancel()
			continue
		case <-timer.C:
			cancel()
			writeJSON(w, http.StatusOK, map[string]any{"command": nil})
			return
		case <-r.Context().Done():
			timer.Stop()
			cancel()
			return
		}
	}
}

func (s *Server) handleAgentCommandResult(w http.ResponseWriter, r *http.Request, deviceID string, commandID int64) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	deviceID = sanitizeDeviceID(deviceID, "")
	if commandID <= 0 || deviceID == "unknown" {
		http.NotFound(w, r)
		return
	}
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxJSONRequestBytes))
	if err != nil {
		writeJSON(w, http.StatusRequestEntityTooLarge, map[string]any{"error": "request body too large"})
		return
	}
	var payload struct {
		Status string `json:"status"`
		Result string `json:"result"`
	}
	decoder := json.NewDecoder(strings.NewReader(string(body)))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&payload); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid JSON"})
		return
	}
	status := strings.ToLower(strings.TrimSpace(payload.Status))
	if status != "done" && status != "failed" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "status must be done or failed"})
		return
	}
	result := truncateString(payload.Result, 500)
	ok, err := s.store.completeCommand(r.Context(), deviceID, commandID, status, result, unixNow())
	if err != nil {
		s.logger.Printf("complete command failed: %v", err)
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "database error"})
		return
	}
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "command not found"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}
