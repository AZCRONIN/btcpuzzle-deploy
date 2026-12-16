package main

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"math"
	"math/big"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"time"

	_ "modernc.org/sqlite"
)

type Store struct {
	db           *sql.DB
	offlineAfter int64
}

func openStore(dbPath string, offlineAfter time.Duration) (*Store, error) {
	if err := os.MkdirAll(filepath.Dir(dbPath), 0o700); err != nil {
		return nil, fmt.Errorf("create data directory: %w", err)
	}
	absPath, err := filepath.Abs(dbPath)
	if err != nil {
		return nil, err
	}
	slashPath := filepath.ToSlash(absPath)
	if len(slashPath) >= 2 && slashPath[1] == ':' {
		slashPath = "/" + slashPath
	}
	u := &url.URL{Scheme: "file", Path: slashPath}
	q := u.Query()
	q.Add("_pragma", "busy_timeout(5000)")
	q.Add("_pragma", "journal_mode(WAL)")
	q.Add("_pragma", "foreign_keys(1)")
	q.Add("_pragma", "synchronous(NORMAL)")
	u.RawQuery = q.Encode()

	db, err := sql.Open("sqlite", u.String())
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	db.SetMaxIdleConns(1)
	store := &Store{db: db, offlineAfter: int64(offlineAfter.Seconds())}
	if err := store.migrate(context.Background()); err != nil {
		_ = db.Close()
		return nil, err
	}
	return store, nil
}

func (s *Store) Close() error {
	return s.db.Close()
}

func (s *Store) migrate(ctx context.Context) error {
	statements := []string{
		`CREATE TABLE IF NOT EXISTS devices (
			device_id TEXT PRIMARY KEY,
			hostname TEXT NOT NULL DEFAULT '',
			display_name TEXT NOT NULL DEFAULT '',
			backend TEXT NOT NULL DEFAULT '',
			miner_mode TEXT NOT NULL DEFAULT 'btcpuzzle',
			xmr_available INTEGER NOT NULL DEFAULT 0,
			cpu_threads INTEGER NOT NULL DEFAULT 0,
			cpu_total_threads INTEGER NOT NULL DEFAULT 0,
			cpu_model TEXT NOT NULL DEFAULT '',
			client_version TEXT NOT NULL DEFAULT '',
			puzzle INTEGER NOT NULL DEFAULT 0,
			registered_at INTEGER NOT NULL DEFAULT 0,
			updated_at INTEGER NOT NULL DEFAULT 0
		)`,
		`CREATE TABLE IF NOT EXISTS workers (
			id TEXT PRIMARY KEY,
			device_id TEXT NOT NULL,
			worker_name TEXT NOT NULL,
			puzzle INTEGER NOT NULL DEFAULT 0,
			model TEXT NOT NULL DEFAULT '',
			device_count INTEGER NOT NULL DEFAULT 0,
			speed REAL NOT NULL DEFAULT 0,
			miner_mode TEXT NOT NULL DEFAULT 'btcpuzzle',
			xmr_hashrate REAL NOT NULL DEFAULT 0,
			xmr_hashrate_1m REAL NOT NULL DEFAULT 0,
			xmr_hashrate_15m REAL NOT NULL DEFAULT 0,
			xmr_shares_good INTEGER NOT NULL DEFAULT 0,
			xmr_shares_total INTEGER NOT NULL DEFAULT 0,
			xmr_uptime INTEGER NOT NULL DEFAULT 0,
			xmr_hugepages_allocated INTEGER NOT NULL DEFAULT 0,
			xmr_hugepages_total INTEGER NOT NULL DEFAULT 0,
			xmr_connected INTEGER NOT NULL DEFAULT 0,
			range_hex TEXT NOT NULL DEFAULT '',
			last_seen INTEGER NOT NULL DEFAULT 0,
			online_since INTEGER NOT NULL DEFAULT 0,
			explicit_offline INTEGER NOT NULL DEFAULT 0,
			service_active INTEGER NOT NULL DEFAULT 0,
			ranges_scanned INTEGER NOT NULL DEFAULT 0,
			online_seconds_total INTEGER NOT NULL DEFAULT 0,
			progress_hex TEXT NOT NULL DEFAULT '',
			progress_done TEXT NOT NULL DEFAULT '',
			progress_total TEXT NOT NULL DEFAULT '',
			progress_saved_at INTEGER NOT NULL DEFAULT 0,
			created_at INTEGER NOT NULL DEFAULT 0,
			updated_at INTEGER NOT NULL DEFAULT 0
		)`,
		`CREATE INDEX IF NOT EXISTS idx_workers_device ON workers(device_id)`,
		`CREATE TABLE IF NOT EXISTS found_keys (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			fingerprint TEXT NOT NULL UNIQUE,
			device_id TEXT NOT NULL DEFAULT '',
			worker_name TEXT NOT NULL DEFAULT '',
			puzzle INTEGER NOT NULL DEFAULT 0,
			address TEXT NOT NULL DEFAULT '',
			range_hex TEXT NOT NULL DEFAULT '',
			encrypted_key TEXT NOT NULL,
			found_at INTEGER NOT NULL,
			tg_sent INTEGER NOT NULL DEFAULT 0,
			tg_sent_at INTEGER NOT NULL DEFAULT 0
		)`,
		`CREATE INDEX IF NOT EXISTS idx_found_keys_time ON found_keys(found_at DESC)`,
		`CREATE TABLE IF NOT EXISTS ingest_events (
			fingerprint TEXT PRIMARY KEY,
			kind TEXT NOT NULL,
			device_id TEXT NOT NULL DEFAULT '',
			worker_name TEXT NOT NULL DEFAULT '',
			created_at INTEGER NOT NULL
		)`,
		`CREATE INDEX IF NOT EXISTS idx_ingest_events_time ON ingest_events(created_at)`,
		`CREATE TABLE IF NOT EXISTS runtime_kv (
			key TEXT PRIMARY KEY,
			value TEXT NOT NULL
		)`,
		`CREATE TABLE IF NOT EXISTS commands (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			device_id TEXT NOT NULL,
			action TEXT NOT NULL,
			value TEXT NOT NULL DEFAULT '',
			status TEXT NOT NULL DEFAULT 'pending',
			result TEXT NOT NULL DEFAULT '',
			created_at INTEGER NOT NULL DEFAULT 0,
			delivered_at INTEGER NOT NULL DEFAULT 0,
			completed_at INTEGER NOT NULL DEFAULT 0
		)`,
		`CREATE INDEX IF NOT EXISTS idx_commands_device_status ON commands(device_id, status, id)`,
	}
	for i, statement := range statements {
		if _, err := s.db.ExecContext(ctx, statement); err != nil {
			return fmt.Errorf("migrate database statement %d: %w", i+1, err)
		}
	}
	for _, column := range []struct {
		name string
		ddl  string
	}{
		{"display_name", `ALTER TABLE devices ADD COLUMN display_name TEXT NOT NULL DEFAULT ''`},
		{"cpu_total_threads", `ALTER TABLE devices ADD COLUMN cpu_total_threads INTEGER NOT NULL DEFAULT 0`},
		{"cpu_model", `ALTER TABLE devices ADD COLUMN cpu_model TEXT NOT NULL DEFAULT ''`},
		{"miner_mode", `ALTER TABLE devices ADD COLUMN miner_mode TEXT NOT NULL DEFAULT 'btcpuzzle'`},
		{"xmr_available", `ALTER TABLE devices ADD COLUMN xmr_available INTEGER NOT NULL DEFAULT 0`},
	} {
		if err := s.ensureColumn(ctx, "devices", column.name, column.ddl); err != nil {
			return err
		}
	}
	for _, column := range []struct {
		name string
		ddl  string
	}{
		{"miner_mode", `ALTER TABLE workers ADD COLUMN miner_mode TEXT NOT NULL DEFAULT 'btcpuzzle'`},
		{"xmr_hashrate", `ALTER TABLE workers ADD COLUMN xmr_hashrate REAL NOT NULL DEFAULT 0`},
		{"xmr_hashrate_1m", `ALTER TABLE workers ADD COLUMN xmr_hashrate_1m REAL NOT NULL DEFAULT 0`},
		{"xmr_hashrate_15m", `ALTER TABLE workers ADD COLUMN xmr_hashrate_15m REAL NOT NULL DEFAULT 0`},
		{"xmr_shares_good", `ALTER TABLE workers ADD COLUMN xmr_shares_good INTEGER NOT NULL DEFAULT 0`},
		{"xmr_shares_total", `ALTER TABLE workers ADD COLUMN xmr_shares_total INTEGER NOT NULL DEFAULT 0`},
		{"xmr_uptime", `ALTER TABLE workers ADD COLUMN xmr_uptime INTEGER NOT NULL DEFAULT 0`},
		{"xmr_hugepages_allocated", `ALTER TABLE workers ADD COLUMN xmr_hugepages_allocated INTEGER NOT NULL DEFAULT 0`},
		{"xmr_hugepages_total", `ALTER TABLE workers ADD COLUMN xmr_hugepages_total INTEGER NOT NULL DEFAULT 0`},
		{"xmr_connected", `ALTER TABLE workers ADD COLUMN xmr_connected INTEGER NOT NULL DEFAULT 0`},
		{"service_active", `ALTER TABLE workers ADD COLUMN service_active INTEGER NOT NULL DEFAULT 0`},
	} {
		if err := s.ensureColumn(ctx, "workers", column.name, column.ddl); err != nil {
			return err
		}
	}
	_, _ = s.db.ExecContext(ctx, `DELETE FROM ingest_events WHERE created_at < ?`, time.Now().AddDate(0, 0, -30).Unix())
	return nil
}

func (s *Store) ensureColumn(ctx context.Context, table, column, alterSQL string) error {
	rows, err := s.db.QueryContext(ctx, `PRAGMA table_info(`+table+`)`)
	if err != nil {
		return fmt.Errorf("inspect %s columns: %w", table, err)
	}
	found := false
	for rows.Next() {
		var cid, notNull, pk int
		var name, columnType string
		var defaultValue sql.NullString
		if err := rows.Scan(&cid, &name, &columnType, &notNull, &defaultValue, &pk); err != nil {
			_ = rows.Close()
			return err
		}
		if name == column {
			found = true
		}
	}
	if err := rows.Err(); err != nil {
		_ = rows.Close()
		return err
	}
	if err := rows.Close(); err != nil {
		return err
	}
	if found {
		return nil
	}
	if _, err := s.db.ExecContext(ctx, alterSQL); err != nil {
		return fmt.Errorf("add %s.%s: %w", table, column, err)
	}
	return nil
}

func workerKey(deviceID, workerName string) string {
	return deviceID + ":" + workerName
}

func (s *Store) upsertDevice(ctx context.Context, req RegisterRequest, now int64) error {
	deviceID := sanitizeDeviceID(req.DeviceID, req.Hostname)
	hostname := sanitizeDeviceID(req.Hostname, deviceID)
	backend := truncateString(req.Backend, 32)
	minerMode := normalizeMinerMode(req.MinerMode)
	if minerMode == "" {
		minerMode = "btcpuzzle"
	}
	version := truncateString(req.ClientVersion, 64)
	cpuModel := truncateString(req.CPUModel, 200)
	if req.CPUThreads < 0 || req.CPUThreads > 4096 {
		req.CPUThreads = 0
	}
	if req.CPUTotalThreads < 0 || req.CPUTotalThreads > 4096 {
		req.CPUTotalThreads = 0
	}
	if req.Puzzle < 0 || req.Puzzle > 1000000 {
		req.Puzzle = 0
	}
	xmrAvailable := 0
	if req.XMRAvailable {
		xmrAvailable = 1
	}
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	_, err = tx.ExecContext(ctx, `
INSERT INTO devices(device_id, hostname, backend, miner_mode, xmr_available,
                    cpu_threads, cpu_total_threads, cpu_model,
                    client_version, puzzle, registered_at, updated_at)
VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(device_id) DO UPDATE SET
    hostname = CASE WHEN excluded.hostname != '' THEN excluded.hostname ELSE devices.hostname END,
    backend = CASE WHEN excluded.backend != '' THEN excluded.backend ELSE devices.backend END,
    miner_mode = excluded.miner_mode,
    xmr_available = CASE WHEN excluded.xmr_available != 0 THEN 1 ELSE devices.xmr_available END,
    cpu_threads = excluded.cpu_threads,
    cpu_total_threads = CASE WHEN excluded.cpu_total_threads > 0 THEN excluded.cpu_total_threads ELSE devices.cpu_total_threads END,
    cpu_model = CASE WHEN excluded.cpu_model != '' THEN excluded.cpu_model ELSE devices.cpu_model END,
    client_version = CASE WHEN excluded.client_version != '' THEN excluded.client_version ELSE devices.client_version END,
    puzzle = CASE WHEN excluded.puzzle > 0 THEN excluded.puzzle ELSE devices.puzzle END,
    registered_at = excluded.registered_at,
    updated_at = excluded.updated_at`,
		deviceID, hostname, backend, minerMode, xmrAvailable,
		req.CPUThreads, req.CPUTotalThreads, cpuModel, version, req.Puzzle, now, now)
	if err != nil {
		return err
	}
	if minerMode == "xmr" {
		_, err = tx.ExecContext(ctx, `
UPDATE workers SET miner_mode = 'xmr', speed = 0, updated_at = ?
WHERE device_id = ?`, now, deviceID)
	} else {
		_, err = tx.ExecContext(ctx, `
UPDATE workers SET miner_mode = 'btcpuzzle',
                   xmr_hashrate = 0, xmr_hashrate_1m = 0, xmr_hashrate_15m = 0,
                   xmr_shares_good = 0, xmr_shares_total = 0, xmr_uptime = 0,
                   xmr_hugepages_allocated = 0, xmr_hugepages_total = 0,
                   xmr_connected = 0, updated_at = ?
WHERE device_id = ?`, now, deviceID)
	}
	if err != nil {
		return err
	}
	return tx.Commit()
}

type workerState struct {
	exists          bool
	lastSeen        int64
	onlineSince     int64
	explicitOffline bool
	totalOnline     int64
	rangeHex        string
}

func (s *Store) workerStateTx(ctx context.Context, tx *sql.Tx, id string) (workerState, error) {
	var st workerState
	var offline int
	err := tx.QueryRowContext(ctx, `
SELECT last_seen, online_since, explicit_offline, online_seconds_total, range_hex
FROM workers WHERE id = ?`, id).Scan(&st.lastSeen, &st.onlineSince, &offline, &st.totalOnline, &st.rangeHex)
	if errors.Is(err, sql.ErrNoRows) {
		return st, nil
	}
	if err != nil {
		return st, err
	}
	st.exists = true
	st.explicitOffline = offline != 0
	return st, nil
}

func (s *Store) ensureDeviceTx(ctx context.Context, tx *sql.Tx, deviceID string, now int64) error {
	_, err := tx.ExecContext(ctx, `
INSERT INTO devices(device_id, registered_at, updated_at)
VALUES(?, ?, ?)
ON CONFLICT(device_id) DO NOTHING`, deviceID, now, now)
	return err
}

func normalizeWorkerInput(deviceID, workerName string) (string, string) {
	deviceID = sanitizeDeviceID(deviceID, workerName)
	workerName = sanitizeWorkerName(workerName)
	return deviceID, workerName
}

func (s *Store) touchWorkerStarted(ctx context.Context, deviceID, workerName string, puzzle int, now int64) error {
	deviceID, workerName = normalizeWorkerInput(deviceID, workerName)
	id := workerKey(deviceID, workerName)
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err := s.ensureDeviceTx(ctx, tx, deviceID, now); err != nil {
		return err
	}
	st, err := s.workerStateTx(ctx, tx, id)
	if err != nil {
		return err
	}
	onlineSince := st.onlineSince
	totalOnline := st.totalOnline
	wasOnline := st.exists && !st.explicitOffline && st.lastSeen > 0 && now-st.lastSeen <= s.offlineAfter
	if !wasOnline {
		if st.exists && st.onlineSince > 0 && st.lastSeen > st.onlineSince {
			totalOnline += st.lastSeen - st.onlineSince
		}
		onlineSince = now
	}
	_, err = tx.ExecContext(ctx, `
INSERT INTO workers(id, device_id, worker_name, puzzle, last_seen, online_since, explicit_offline,
                    online_seconds_total, created_at, updated_at)
VALUES(?, ?, ?, ?, ?, ?, 0, ?, ?, ?)
ON CONFLICT(id) DO UPDATE SET
    puzzle = CASE WHEN excluded.puzzle > 0 THEN excluded.puzzle ELSE workers.puzzle END,
    last_seen = excluded.last_seen,
    online_since = excluded.online_since,
    explicit_offline = 0,
    online_seconds_total = excluded.online_seconds_total,
    updated_at = excluded.updated_at`,
		id, deviceID, workerName, puzzle, now, onlineSince, totalOnline, now, now)
	if err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) recordPing(ctx context.Context, deviceID, workerName string, puzzle int, model string, deviceCount int, speed float64, rangeHex string, now int64) error {
	deviceID, workerName = normalizeWorkerInput(deviceID, workerName)
	id := workerKey(deviceID, workerName)
	model = truncateString(model, 200)
	rangeHex = truncateString(rangeHex, 128)
	if deviceCount < 0 || deviceCount > 1024 {
		deviceCount = 0
	}
	if speed < 0 || speed != speed {
		speed = 0
	}
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err := s.ensureDeviceTx(ctx, tx, deviceID, now); err != nil {
		return err
	}
	st, err := s.workerStateTx(ctx, tx, id)
	if err != nil {
		return err
	}
	onlineSince := st.onlineSince
	totalOnline := st.totalOnline
	wasOnline := st.exists && !st.explicitOffline && st.lastSeen > 0 && now-st.lastSeen <= s.offlineAfter
	if !wasOnline {
		if st.exists && st.onlineSince > 0 && st.lastSeen > st.onlineSince {
			totalOnline += st.lastSeen - st.onlineSince
		}
		onlineSince = now
	}
	rangeChanged := rangeHex != "" && st.rangeHex != "" && rangeHex != st.rangeHex
	_, err = tx.ExecContext(ctx, `
INSERT INTO workers(id, device_id, worker_name, puzzle, model, device_count, speed, range_hex,
                    last_seen, online_since, explicit_offline, online_seconds_total,
                    progress_hex, progress_done, progress_total, progress_saved_at, created_at, updated_at)
VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, '', '', '', 0, ?, ?)
ON CONFLICT(id) DO UPDATE SET
    puzzle = CASE WHEN excluded.puzzle > 0 THEN excluded.puzzle ELSE workers.puzzle END,
    model = CASE WHEN excluded.model != '' THEN excluded.model ELSE workers.model END,
    device_count = CASE WHEN excluded.device_count > 0 THEN excluded.device_count ELSE workers.device_count END,
    speed = excluded.speed,
    range_hex = CASE WHEN excluded.range_hex != '' THEN excluded.range_hex ELSE workers.range_hex END,
    last_seen = excluded.last_seen,
    online_since = excluded.online_since,
    explicit_offline = 0,
    online_seconds_total = excluded.online_seconds_total,
    progress_hex = CASE WHEN ? THEN '' ELSE workers.progress_hex END,
    progress_done = CASE WHEN ? THEN '' ELSE workers.progress_done END,
    progress_total = CASE WHEN ? THEN '' ELSE workers.progress_total END,
    progress_saved_at = CASE WHEN ? THEN 0 ELSE workers.progress_saved_at END,
    updated_at = excluded.updated_at`,
		id, deviceID, workerName, puzzle, model, deviceCount, speed, rangeHex,
		now, onlineSince, totalOnline, now, now,
		rangeChanged, rangeChanged, rangeChanged, rangeChanged)
	if err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) recordRangeAssignment(ctx context.Context, deviceID, workerName string, puzzle int, rangeHex string, now int64) error {
	deviceID, workerName = normalizeWorkerInput(deviceID, workerName)
	id := workerKey(deviceID, workerName)
	rangeHex = truncateString(rangeHex, 128)
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err := s.ensureDeviceTx(ctx, tx, deviceID, now); err != nil {
		return err
	}
	st, err := s.workerStateTx(ctx, tx, id)
	if err != nil {
		return err
	}
	onlineSince := st.onlineSince
	totalOnline := st.totalOnline
	wasOnline := st.exists && !st.explicitOffline && st.lastSeen > 0 && now-st.lastSeen <= s.offlineAfter
	if !wasOnline {
		if st.exists && st.onlineSince > 0 && st.lastSeen > st.onlineSince {
			totalOnline += st.lastSeen - st.onlineSince
		}
		onlineSince = now
	}
	rangeChanged := rangeHex != "" && rangeHex != st.rangeHex
	_, err = tx.ExecContext(ctx, `
INSERT INTO workers(id, device_id, worker_name, puzzle, range_hex, last_seen, online_since,
                    explicit_offline, online_seconds_total, created_at, updated_at)
VALUES(?, ?, ?, ?, ?, ?, ?, 0, ?, ?, ?)
ON CONFLICT(id) DO UPDATE SET
    puzzle = CASE WHEN excluded.puzzle > 0 THEN excluded.puzzle ELSE workers.puzzle END,
    range_hex = CASE WHEN excluded.range_hex != '' THEN excluded.range_hex ELSE workers.range_hex END,
    last_seen = excluded.last_seen,
    online_since = excluded.online_since,
    explicit_offline = 0,
    online_seconds_total = excluded.online_seconds_total,
    speed = CASE WHEN ? THEN 0 ELSE workers.speed END,
    progress_hex = CASE WHEN ? THEN '' ELSE workers.progress_hex END,
    progress_done = CASE WHEN ? THEN '' ELSE workers.progress_done END,
    progress_total = CASE WHEN ? THEN '' ELSE workers.progress_total END,
    progress_saved_at = CASE WHEN ? THEN 0 ELSE workers.progress_saved_at END,
    updated_at = excluded.updated_at`,
		id, deviceID, workerName, puzzle, rangeHex, now, onlineSince, totalOnline, now, now,
		rangeChanged, rangeChanged, rangeChanged, rangeChanged, rangeChanged)
	if err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) markWorkerExited(ctx context.Context, deviceID, workerName string, now int64) error {
	deviceID, workerName = normalizeWorkerInput(deviceID, workerName)
	id := workerKey(deviceID, workerName)
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err := s.ensureDeviceTx(ctx, tx, deviceID, now); err != nil {
		return err
	}
	st, err := s.workerStateTx(ctx, tx, id)
	if err != nil {
		return err
	}
	if !st.exists {
		_, err = tx.ExecContext(ctx, `
INSERT INTO workers(id, device_id, worker_name, explicit_offline, created_at, updated_at)
VALUES(?, ?, ?, 1, ?, ?)`, id, deviceID, workerName, now, now)
		if err != nil {
			return err
		}
		return tx.Commit()
	}
	totalOnline := st.totalOnline
	wasOnline := !st.explicitOffline && st.lastSeen > 0 && now-st.lastSeen <= s.offlineAfter
	if wasOnline && st.onlineSince > 0 && now > st.onlineSince {
		totalOnline += now - st.onlineSince
	}
	_, err = tx.ExecContext(ctx, `
UPDATE workers SET explicit_offline = 1, speed = 0, online_since = 0,
                   online_seconds_total = ?, updated_at = ?
WHERE id = ?`, totalOnline, now, id)
	if err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) incrementRangesScanned(ctx context.Context, deviceID, workerName string, puzzle int, now int64) error {
	deviceID, workerName = normalizeWorkerInput(deviceID, workerName)
	id := workerKey(deviceID, workerName)
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err := s.ensureDeviceTx(ctx, tx, deviceID, now); err != nil {
		return err
	}
	_, err = tx.ExecContext(ctx, `
INSERT INTO workers(id, device_id, worker_name, puzzle, ranges_scanned, created_at, updated_at)
VALUES(?, ?, ?, ?, 1, ?, ?)
ON CONFLICT(id) DO UPDATE SET
    puzzle = CASE WHEN excluded.puzzle > 0 THEN excluded.puzzle ELSE workers.puzzle END,
    ranges_scanned = workers.ranges_scanned + 1,
    updated_at = excluded.updated_at`,
		id, deviceID, workerName, puzzle, now, now)
	if err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) recordProgress(ctx context.Context, req ProgressRequest, total *big.Int, now int64) error {
	deviceID := sanitizeDeviceID(req.DeviceID, req.WorkerName)
	workerName := sanitizeWorkerName(req.WorkerName)
	id := workerKey(deviceID, workerName)
	rangeHex := truncateString(req.RangeHex, 128)
	done := truncateString(req.Done, 128)
	totalText := ""
	if total != nil {
		totalText = total.String()
	}
	savedAt := req.SavedAt
	if savedAt <= 0 {
		savedAt = now
	}
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err := s.ensureDeviceTx(ctx, tx, deviceID, now); err != nil {
		return err
	}
	_, err = tx.ExecContext(ctx, `
INSERT INTO workers(id, device_id, worker_name, puzzle, range_hex, explicit_offline,
                    progress_hex, progress_done, progress_total, progress_saved_at, created_at, updated_at)
VALUES(?, ?, ?, ?, ?, 1, ?, ?, ?, ?, ?, ?)
ON CONFLICT(id) DO UPDATE SET
    puzzle = CASE WHEN excluded.puzzle > 0 THEN excluded.puzzle ELSE workers.puzzle END,
    range_hex = CASE WHEN excluded.range_hex != '' THEN excluded.range_hex ELSE workers.range_hex END,
    progress_hex = excluded.progress_hex,
    progress_done = excluded.progress_done,
    progress_total = excluded.progress_total,
    progress_saved_at = excluded.progress_saved_at,
    updated_at = excluded.updated_at`,
		id, deviceID, workerName, req.Puzzle, rangeHex,
		rangeHex, done, totalText, savedAt, now, now)
	if err != nil {
		return err
	}
	return tx.Commit()
}

func nonNegativeFinite(value float64) float64 {
	if value < 0 || math.IsNaN(value) || math.IsInf(value, 0) {
		return 0
	}
	return value
}

func (s *Store) recordMetrics(ctx context.Context, req MetricsRequest, now int64) error {
	deviceID := sanitizeDeviceID(req.DeviceID, req.WorkerName)
	workerName := sanitizeWorkerName(req.WorkerName)
	id := workerKey(deviceID, workerName)
	minerMode := normalizeMinerMode(req.MinerMode)
	if minerMode == "" {
		return fmt.Errorf("invalid miner mode")
	}
	if req.CPUThreads < 0 || req.CPUThreads > 4096 {
		req.CPUThreads = 0
	}
	if req.Puzzle < 0 || req.Puzzle > 1_000_000 {
		req.Puzzle = 0
	}
	hashrate := nonNegativeFinite(req.XMRHashrate)
	hashrate1m := nonNegativeFinite(req.XMRHashrate1m)
	hashrate15m := nonNegativeFinite(req.XMRHashrate15m)
	if minerMode != "xmr" {
		hashrate, hashrate1m, hashrate15m = 0, 0, 0
		req.XMRSharesGood, req.XMRSharesTotal, req.XMRUptime = 0, 0, 0
		req.XMRHugePagesAlloc, req.XMRHugePagesTotal = 0, 0
		req.XMRConnected = false
	}
	if req.XMRSharesGood < 0 {
		req.XMRSharesGood = 0
	}
	if req.XMRSharesTotal < req.XMRSharesGood {
		req.XMRSharesTotal = req.XMRSharesGood
	}
	if req.XMRUptime < 0 {
		req.XMRUptime = 0
	}
	if req.XMRHugePagesAlloc < 0 {
		req.XMRHugePagesAlloc = 0
	}
	if req.XMRHugePagesTotal < req.XMRHugePagesAlloc {
		req.XMRHugePagesTotal = req.XMRHugePagesAlloc
	}
	xmrConnected := 0
	if req.XMRConnected && req.ServiceActive {
		xmrConnected = 1
	}
	xmrAvailable := 0
	if req.XMRAvailable {
		xmrAvailable = 1
	}
	serviceActive := 0
	if req.ServiceActive {
		serviceActive = 1
	}

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err := s.ensureDeviceTx(ctx, tx, deviceID, now); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, `
UPDATE devices
SET miner_mode = ?, xmr_available = CASE WHEN ? = 1 THEN 1 ELSE xmr_available END,
    cpu_threads = ?, updated_at = ?
WHERE device_id = ?`, minerMode, xmrAvailable, req.CPUThreads, now, deviceID); err != nil {
		return err
	}
	st, err := s.workerStateTx(ctx, tx, id)
	if err != nil {
		return err
	}
	explicitOffline := 0
	onlineSince := int64(0)
	totalOnline := st.totalOnline
	if req.ServiceActive {
		onlineSince = st.onlineSince
		wasOnline := st.exists && !st.explicitOffline && st.lastSeen > 0 && now-st.lastSeen <= s.offlineAfter
		if !wasOnline {
			if st.exists && st.onlineSince > 0 && st.lastSeen > st.onlineSince {
				totalOnline += st.lastSeen - st.onlineSince
			}
			onlineSince = now
		}
	} else {
		explicitOffline = 1
		wasOnline := st.exists && !st.explicitOffline && st.lastSeen > 0 && now-st.lastSeen <= s.offlineAfter
		if wasOnline && st.onlineSince > 0 && now > st.onlineSince {
			totalOnline += now - st.onlineSince
		}
		hashrate, hashrate1m, hashrate15m = 0, 0, 0
		req.XMRSharesGood, req.XMRSharesTotal, req.XMRUptime = 0, 0, 0
		req.XMRHugePagesAlloc, req.XMRHugePagesTotal = 0, 0
		xmrConnected = 0
	}
	_, err = tx.ExecContext(ctx, `
INSERT INTO workers(id, device_id, worker_name, puzzle, miner_mode,
                    last_seen, online_since, explicit_offline, service_active, online_seconds_total,
                    xmr_hashrate, xmr_hashrate_1m, xmr_hashrate_15m,
                    xmr_shares_good, xmr_shares_total, xmr_uptime,
                    xmr_hugepages_allocated, xmr_hugepages_total, xmr_connected,
                    created_at, updated_at)
VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(id) DO UPDATE SET
    puzzle = CASE WHEN excluded.puzzle > 0 THEN excluded.puzzle ELSE workers.puzzle END,
    miner_mode = excluded.miner_mode,
    speed = CASE WHEN excluded.miner_mode = 'xmr' OR excluded.explicit_offline = 1 THEN 0 ELSE workers.speed END,
    last_seen = excluded.last_seen,
    online_since = excluded.online_since,
    explicit_offline = excluded.explicit_offline,
    service_active = excluded.service_active,
    online_seconds_total = excluded.online_seconds_total,
    xmr_hashrate = excluded.xmr_hashrate,
    xmr_hashrate_1m = excluded.xmr_hashrate_1m,
    xmr_hashrate_15m = excluded.xmr_hashrate_15m,
    xmr_shares_good = excluded.xmr_shares_good,
    xmr_shares_total = excluded.xmr_shares_total,
    xmr_uptime = excluded.xmr_uptime,
    xmr_hugepages_allocated = excluded.xmr_hugepages_allocated,
    xmr_hugepages_total = excluded.xmr_hugepages_total,
    xmr_connected = excluded.xmr_connected,
    updated_at = excluded.updated_at`,
		id, deviceID, workerName, req.Puzzle, minerMode,
		now, onlineSince, explicitOffline, serviceActive, totalOnline,
		hashrate, hashrate1m, hashrate15m,
		req.XMRSharesGood, req.XMRSharesTotal, req.XMRUptime,
		req.XMRHugePagesAlloc, req.XMRHugePagesTotal, xmrConnected,
		now, now)
	if err != nil {
		return err
	}
	return tx.Commit()
}

// recordEvent returns true only the first time a fingerprint is seen.
func (s *Store) recordEvent(ctx context.Context, fingerprint, kind, deviceID, workerName string, now int64) (bool, error) {
	res, err := s.db.ExecContext(ctx, `
INSERT OR IGNORE INTO ingest_events(fingerprint, kind, device_id, worker_name, created_at)
VALUES(?, ?, ?, ?, ?)`, fingerprint, kind, deviceID, workerName, now)
	if err != nil {
		return false, err
	}
	n, err := res.RowsAffected()
	return n > 0, err
}

func (s *Store) storeFoundKey(ctx context.Context, key FoundKey, fingerprint string) (FoundKey, bool, error) {
	now := key.FoundAt
	res, err := s.db.ExecContext(ctx, `
INSERT OR IGNORE INTO found_keys(fingerprint, device_id, worker_name, puzzle, address, range_hex,
                                 encrypted_key, found_at, tg_sent, tg_sent_at)
VALUES(?, ?, ?, ?, ?, ?, ?, ?, 0, 0)`,
		fingerprint, key.DeviceID, key.WorkerName, key.Puzzle, key.Address, key.RangeHex,
		key.EncryptedKey, now)
	if err != nil {
		return FoundKey{}, false, err
	}
	inserted, _ := res.RowsAffected()
	var stored FoundKey
	var sent int
	err = s.db.QueryRowContext(ctx, `
SELECT id, device_id, worker_name, puzzle, address, range_hex, encrypted_key, found_at, tg_sent
FROM found_keys WHERE fingerprint = ?`, fingerprint).Scan(
		&stored.ID, &stored.DeviceID, &stored.WorkerName, &stored.Puzzle, &stored.Address,
		&stored.RangeHex, &stored.EncryptedKey, &stored.FoundAt, &sent)
	if err != nil {
		return FoundKey{}, false, err
	}
	stored.TGSent = sent != 0
	return stored, inserted > 0, nil
}

func (s *Store) markFoundKeyTGSent(ctx context.Context, id int64, now int64) error {
	_, err := s.db.ExecContext(ctx, `UPDATE found_keys SET tg_sent = 1, tg_sent_at = ? WHERE id = ?`, now, id)
	return err
}

func (s *Store) getKV(ctx context.Context, key string) (string, error) {
	var value string
	err := s.db.QueryRowContext(ctx, `SELECT value FROM runtime_kv WHERE key = ?`, key).Scan(&value)
	if errors.Is(err, sql.ErrNoRows) {
		return "", nil
	}
	return value, err
}

func (s *Store) setKV(ctx context.Context, key, value string) error {
	_, err := s.db.ExecContext(ctx, `
INSERT INTO runtime_kv(key, value) VALUES(?, ?)
ON CONFLICT(key) DO UPDATE SET value = excluded.value`, key, value)
	return err
}

func (s *Store) dashboard(ctx context.Context, telegramConfigured bool) (Dashboard, error) {
	now := unixNow()
	rows, err := s.db.QueryContext(ctx, `
SELECT w.id, w.device_id, COALESCE(d.hostname, ''), COALESCE(d.display_name, ''), w.worker_name, w.puzzle,
       COALESCE(d.backend, ''), COALESCE(d.miner_mode, 'btcpuzzle'), COALESCE(d.xmr_available, 0),
       COALESCE(d.cpu_threads, 0), COALESCE(d.cpu_total_threads, 0),
       COALESCE(d.cpu_model, ''), COALESCE(d.client_version, ''),
       w.model, w.device_count, w.speed, w.range_hex, w.last_seen, w.online_since,
       w.explicit_offline, w.ranges_scanned, w.online_seconds_total,
       w.progress_hex, w.progress_done, w.progress_total, w.progress_saved_at, w.updated_at,
       w.miner_mode, w.xmr_hashrate, w.xmr_hashrate_1m, w.xmr_hashrate_15m,
       w.xmr_shares_good, w.xmr_shares_total, w.xmr_uptime,
	       w.xmr_hugepages_allocated, w.xmr_hugepages_total, w.xmr_connected, w.service_active
FROM workers w
LEFT JOIN devices d ON d.device_id = w.device_id`)
	if err != nil {
		return Dashboard{}, err
	}
	defer rows.Close()

	workers := make([]Worker, 0)
	for rows.Next() {
		var w Worker
		var explicitOffline int
		var progressHex string
		var onlineSince int64
		var storedOnlineTotal int64
		var deviceMode string
		var xmrAvailable int
		var workerMode string
		var xmrConnected int
		var serviceActive int
		if err := rows.Scan(
			&w.ID, &w.DeviceID, &w.Hostname, &w.DisplayName, &w.WorkerName, &w.Puzzle,
			&w.Backend, &deviceMode, &xmrAvailable, &w.CPUThreads, &w.CPUTotalThreads, &w.CPUModel, &w.ClientVersion,
			&w.Model, &w.DeviceCount, &w.Speed, &w.RangeHex, &w.LastSeen, &onlineSince,
			&explicitOffline, &w.RangesScanned, &storedOnlineTotal,
			&progressHex, &w.ProgressDone, &w.ProgressTotal, &w.ProgressSavedAt, &w.UpdatedAt,
			&workerMode, &w.XMRHashrate, &w.XMRHashrate1m, &w.XMRHashrate15m,
			&w.XMRSharesGood, &w.XMRSharesTotal, &w.XMRUptime,
			&w.XMRHugePagesAlloc, &w.XMRHugePagesTotal, &xmrConnected, &serviceActive,
		); err != nil {
			return Dashboard{}, err
		}
		w.MinerMode = normalizeMinerMode(workerMode)
		if w.MinerMode == "" {
			w.MinerMode = normalizeMinerMode(deviceMode)
		}
		if w.MinerMode == "" {
			w.MinerMode = "btcpuzzle"
		}
		w.XMRAvailable = xmrAvailable != 0
		w.XMRConnected = xmrConnected != 0
		w.ServiceActive = serviceActive != 0
		w.Online = explicitOffline == 0 && w.LastSeen > 0 && now-w.LastSeen <= s.offlineAfter
		w.Paused = !w.ServiceActive && explicitOffline != 0 && w.LastSeen > 0 && now-w.LastSeen <= s.offlineAfter
		w.TotalOnlineSecs = storedOnlineTotal
		if w.Online && onlineSince > 0 {
			w.OnlineSeconds = now - onlineSince
			if w.OnlineSeconds < 0 {
				w.OnlineSeconds = 0
			}
			w.TotalOnlineSecs += w.OnlineSeconds
		} else {
			w.OnlineSeconds = 0
		}
		if w.LastSeen > 0 {
			w.LastSeenAgo = now - w.LastSeen
			if w.LastSeenAgo < 0 {
				w.LastSeenAgo = 0
			}
		}
		w.SpeedFormatted = formatSpeed(w.Speed)
		w.XMRHashrateText = formatHashrate(w.XMRHashrate)
		// Compute progress against the stored total. Progress data is discarded
		// whenever a new range is assigned, but verify the range here as well.
		if w.MinerMode != "xmr" && w.ProgressDone != "" && w.ProgressTotal != "" && progressHex != "" && w.RangeHex != "" && progressHex == w.RangeHex {
			done, okDone := new(big.Int).SetString(w.ProgressDone, 10)
			total, okTotal := new(big.Int).SetString(w.ProgressTotal, 10)
			if okDone && okTotal && total.Sign() > 0 {
				doneClamped := new(big.Int)
				if done.Cmp(total) > 0 {
					doneClamped.Set(total)
				} else {
					doneClamped.Set(done)
				}
				pct := new(big.Float).Quo(new(big.Float).SetInt(doneClamped), new(big.Float).SetInt(total))
				pct.Mul(pct, big.NewFloat(100))
				w.ProgressPercent, _ = pct.Float64()
				w.ProgressAvailable = true
				w.ProgressStale = w.ProgressSavedAt > 0 && now-w.ProgressSavedAt > 15*60
				if w.Speed > 0 && doneClamped.Cmp(total) < 0 {
					remaining := new(big.Int).Sub(total, doneClamped)
					remainingF, _ := new(big.Float).SetInt(remaining).Float64()
					w.ETASeconds = int64(remainingF / w.Speed)
				}
			}
		}
		workers = append(workers, w)
	}
	if err := rows.Err(); err != nil {
		return Dashboard{}, err
	}

	sort.SliceStable(workers, func(i, j int) bool {
		if workers[i].Online != workers[j].Online {
			return workers[i].Online
		}
		if workers[i].DeviceID != workers[j].DeviceID {
			return workers[i].DeviceID < workers[j].DeviceID
		}
		return workers[i].WorkerName < workers[j].WorkerName
	})

	summary := DashboardSummary{TotalWorkers: len(workers)}
	for _, w := range workers {
		if w.Online {
			summary.Online++
			if w.MinerMode == "xmr" {
				summary.TotalXMRHash += w.XMRHashrate
			} else {
				summary.TotalSpeed += w.Speed
			}
		} else {
			summary.Offline++
		}
	}
	summary.SpeedText = formatSpeed(summary.TotalSpeed)
	summary.XMRHashText = formatHashrate(summary.TotalXMRHash)

	foundKeys, err := s.listFoundKeys(ctx, 50)
	if err != nil {
		return Dashboard{}, err
	}
	recentCommands, err := s.listRecentCommands(ctx, 30)
	if err != nil {
		return Dashboard{}, err
	}

	return Dashboard{
		Now:                 now,
		OfflineAfterSeconds: s.offlineAfter,
		Summary:             summary,
		Workers:             workers,
		FoundKeys:           foundKeys,
		RecentCommands:      recentCommands,
		TelegramConfigured:  telegramConfigured,
		DashboardUpdatedAt:  now,
	}, nil
}

func (s *Store) listFoundKeys(ctx context.Context, limit int) ([]FoundKey, error) {
	if limit <= 0 {
		limit = 50
	}
	rows, err := s.db.QueryContext(ctx, `
SELECT id, device_id, worker_name, puzzle, address, range_hex, encrypted_key, found_at, tg_sent
FROM found_keys ORDER BY found_at DESC, id DESC LIMIT ?`, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	keys := make([]FoundKey, 0)
	for rows.Next() {
		var key FoundKey
		var sent int
		if err := rows.Scan(&key.ID, &key.DeviceID, &key.WorkerName, &key.Puzzle, &key.Address,
			&key.RangeHex, &key.EncryptedKey, &key.FoundAt, &sent); err != nil {
			return nil, err
		}
		key.TGSent = sent != 0
		keys = append(keys, key)
	}
	return keys, rows.Err()
}

func (s *Store) workerCounts(ctx context.Context) (online int, offline int, err error) {
	d, err := s.dashboard(ctx, false)
	if err != nil {
		return 0, 0, err
	}
	return d.Summary.Online, d.Summary.Offline, nil
}

type deviceCommandMeta struct {
	Exists          bool
	CPUThreads      int
	CPUTotalThreads int
	Backend         string
	MinerMode       string
	XMRAvailable    bool
}

func (s *Store) deviceCommandMeta(ctx context.Context, deviceID string) (deviceCommandMeta, error) {
	var meta deviceCommandMeta
	var threads, total, xmrAvailable int
	var backend, minerMode sql.NullString
	err := s.db.QueryRowContext(ctx, `
SELECT cpu_threads, cpu_total_threads, backend, miner_mode, xmr_available
FROM devices WHERE device_id = ?`, deviceID).
		Scan(&threads, &total, &backend, &minerMode, &xmrAvailable)
	if errors.Is(err, sql.ErrNoRows) {
		return meta, nil
	}
	if err != nil {
		return meta, err
	}
	meta.Exists = true
	meta.CPUThreads = threads
	meta.CPUTotalThreads = total
	meta.Backend = backend.String
	meta.MinerMode = normalizeMinerMode(minerMode.String)
	if meta.MinerMode == "" {
		meta.MinerMode = "btcpuzzle"
	}
	meta.XMRAvailable = xmrAvailable != 0
	return meta, nil
}

func (s *Store) setDisplayName(ctx context.Context, deviceID, displayName string, now int64) error {
	res, err := s.db.ExecContext(ctx, `
UPDATE devices SET display_name = ?, updated_at = ? WHERE device_id = ?`, displayName, now, deviceID)
	if err != nil {
		return err
	}
	n, err := res.RowsAffected()
	if err != nil {
		return err
	}
	if n == 0 {
		return sql.ErrNoRows
	}
	return nil
}

func (s *Store) pendingCommandCount(ctx context.Context, deviceID string) (int, error) {
	var count int
	err := s.db.QueryRowContext(ctx, `
SELECT COUNT(*) FROM commands WHERE device_id = ? AND status IN ('pending', 'delivered')`, deviceID).Scan(&count)
	return count, err
}

func (s *Store) hasPendingAction(ctx context.Context, deviceID, action string) (bool, error) {
	var count int
	err := s.db.QueryRowContext(ctx, `
SELECT COUNT(*) FROM commands
WHERE device_id = ? AND action = ? AND status IN ('pending', 'delivered')`,
		deviceID, action).Scan(&count)
	return count > 0, err
}

func (s *Store) listDeviceIDs(ctx context.Context) ([]string, error) {
	rows, err := s.db.QueryContext(ctx, `SELECT device_id FROM devices ORDER BY device_id ASC`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	ids := make([]string, 0)
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		ids = append(ids, id)
	}
	return ids, rows.Err()
}

func (s *Store) enqueueCommand(ctx context.Context, deviceID, action, value string, now int64) (CommandRecord, error) {
	res, err := s.db.ExecContext(ctx, `
INSERT INTO commands(device_id, action, value, status, created_at)
VALUES(?, ?, ?, 'pending', ?)`, deviceID, action, value, now)
	if err != nil {
		return CommandRecord{}, err
	}
	id, err := res.LastInsertId()
	if err != nil {
		return CommandRecord{}, err
	}
	return CommandRecord{
		ID:        id,
		DeviceID:  deviceID,
		Action:    action,
		Value:     value,
		Status:    "pending",
		CreatedAt: now,
	}, nil
}

func (s *Store) recordImmediateCommand(ctx context.Context, deviceID, action, value, result string, now int64) (CommandRecord, error) {
	res, err := s.db.ExecContext(ctx, `
INSERT INTO commands(device_id, action, value, status, result, created_at, completed_at)
VALUES(?, ?, ?, 'done', ?, ?, ?)`, deviceID, action, value, result, now, now)
	if err != nil {
		return CommandRecord{}, err
	}
	id, err := res.LastInsertId()
	if err != nil {
		return CommandRecord{}, err
	}
	return CommandRecord{
		ID:          id,
		DeviceID:    deviceID,
		Action:      action,
		Value:       value,
		Status:      "done",
		Result:      result,
		CreatedAt:   now,
		CompletedAt: now,
	}, nil
}

func (s *Store) claimNextCommand(ctx context.Context, deviceID string, now int64) (*CommandRecord, error) {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return nil, err
	}
	defer tx.Rollback()
	_, err = tx.ExecContext(ctx, `
UPDATE commands SET status = 'pending', delivered_at = 0
WHERE device_id = ? AND status = 'delivered' AND delivered_at > 0 AND delivered_at < ?`,
		deviceID, now-120)
	if err != nil {
		return nil, err
	}
	var command CommandRecord
	err = tx.QueryRowContext(ctx, `
SELECT id, device_id, action, value, status, result, created_at, delivered_at, completed_at
FROM commands WHERE device_id = ? AND status = 'pending' ORDER BY id ASC LIMIT 1`, deviceID).
		Scan(&command.ID, &command.DeviceID, &command.Action, &command.Value, &command.Status,
			&command.Result, &command.CreatedAt, &command.DeliveredAt, &command.CompletedAt)
	if errors.Is(err, sql.ErrNoRows) {
		if err := tx.Commit(); err != nil {
			return nil, err
		}
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	if _, err := tx.ExecContext(ctx, `
UPDATE commands SET status = 'delivered', delivered_at = ? WHERE id = ?`, now, command.ID); err != nil {
		return nil, err
	}
	command.Status = "delivered"
	command.DeliveredAt = now
	if err := tx.Commit(); err != nil {
		return nil, err
	}
	return &command, nil
}

func (s *Store) completeCommand(ctx context.Context, deviceID string, id int64, status, result string, now int64) (bool, error) {
	var currentStatus string
	err := s.db.QueryRowContext(ctx, `
SELECT status FROM commands WHERE id = ? AND device_id = ?`, id, deviceID).Scan(&currentStatus)
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	if currentStatus == "done" || currentStatus == "failed" {
		return true, nil
	}
	res, err := s.db.ExecContext(ctx, `
UPDATE commands SET status = ?, result = ?, completed_at = ?
WHERE id = ? AND device_id = ? AND status IN ('pending', 'delivered')`,
		status, result, now, id, deviceID)
	if err != nil {
		return false, err
	}
	n, _ := res.RowsAffected()
	return n > 0, nil
}

func (s *Store) listRecentCommands(ctx context.Context, limit int) ([]CommandRecord, error) {
	if limit <= 0 {
		limit = 30
	}
	rows, err := s.db.QueryContext(ctx, `
SELECT id, device_id, action, value, status, result, created_at, delivered_at, completed_at
FROM commands ORDER BY id DESC LIMIT ?`, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	commands := make([]CommandRecord, 0)
	for rows.Next() {
		var command CommandRecord
		if err := rows.Scan(&command.ID, &command.DeviceID, &command.Action, &command.Value,
			&command.Status, &command.Result, &command.CreatedAt, &command.DeliveredAt,
			&command.CompletedAt); err != nil {
			return nil, err
		}
		commands = append(commands, command)
	}
	return commands, rows.Err()
}
