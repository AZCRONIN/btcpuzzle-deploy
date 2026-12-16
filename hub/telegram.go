package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"html"
	"io"
	"log"
	"net/http"
	"strconv"
	"strings"
	"time"
)

type TelegramService struct {
	cfg    Config
	store  *Store
	client *http.Client
	logger *log.Logger
}

type telegramUpdate struct {
	UpdateID int64 `json:"update_id"`
	Message  *struct {
		Text string `json:"text"`
		Chat struct {
			ID int64 `json:"id"`
		} `json:"chat"`
	} `json:"message"`
}

type telegramResponse struct {
	OK          bool            `json:"ok"`
	Description string          `json:"description"`
	Result      json.RawMessage `json:"result"`
}

func newTelegramService(cfg Config, store *Store, client *http.Client, logger *log.Logger) *TelegramService {
	return &TelegramService{cfg: cfg, store: store, client: client, logger: logger}
}

func (t *TelegramService) redactError(err error) string {
	if err == nil {
		return ""
	}
	text := err.Error()
	if t.cfg.TelegramToken != "" {
		text = strings.ReplaceAll(text, t.cfg.TelegramToken, "[redacted]")
	}
	return text
}

func (t *TelegramService) call(ctx context.Context, method string, payload any, out any) error {
	base := strings.TrimRight(t.cfg.TelegramAPIBase.String(), "/")
	endpoint := fmt.Sprintf("%s/bot%s/%s", base, t.cfg.TelegramToken, method)
	body, err := json.Marshal(payload)
	if err != nil {
		return err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(body))
	if err != nil {
		return errors.New("telegram request construction failed")
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("User-Agent", "btcpuzzle-hub/"+version)
	resp, err := t.client.Do(req)
	if err != nil {
		return fmt.Errorf("telegram %s: %s", method, t.redactError(err))
	}
	defer resp.Body.Close()
	respBody, err := io.ReadAll(io.LimitReader(resp.Body, 2<<20))
	if err != nil {
		return fmt.Errorf("telegram %s response read failed", method)
	}
	var envelope telegramResponse
	if err := json.Unmarshal(respBody, &envelope); err != nil {
		return fmt.Errorf("telegram %s returned HTTP %d with invalid JSON", method, resp.StatusCode)
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 || !envelope.OK {
		desc := truncateString(envelope.Description, 160)
		if desc == "" {
			desc = http.StatusText(resp.StatusCode)
		}
		return fmt.Errorf("telegram %s failed (HTTP %d): %s", method, resp.StatusCode, desc)
	}
	if out != nil && len(envelope.Result) > 0 {
		if err := json.Unmarshal(envelope.Result, out); err != nil {
			return fmt.Errorf("telegram %s result parse failed", method)
		}
	}
	return nil
}

func (t *TelegramService) sendPlain(ctx context.Context, text string) error {
	return t.send(ctx, text, "")
}

func (t *TelegramService) sendHTML(ctx context.Context, text string) error {
	return t.send(ctx, text, "HTML")
}

func (t *TelegramService) send(ctx context.Context, text, parseMode string) error {
	payload := map[string]any{
		"chat_id":                  t.cfg.TelegramChatID,
		"text":                     text,
		"disable_web_page_preview": true,
	}
	if parseMode != "" {
		payload["parse_mode"] = parseMode
	}
	return t.call(ctx, "sendMessage", payload, nil)
}

func (t *TelegramService) sendChunked(ctx context.Context, text string, parseMode string) error {
	const chunkSize = 3600
	for len(text) > 0 {
		cut := len(text)
		if cut > chunkSize {
			cut = chunkSize
			for cut > 0 && !utf8Start(text[cut]) {
				cut--
			}
			if cut == 0 {
				cut = chunkSize
			}
		}
		chunk := strings.TrimRight(text[:cut], "\n")
		if chunk != "" {
			if err := t.send(ctx, chunk, parseMode); err != nil {
				return err
			}
		}
		text = strings.TrimLeft(text[cut:], "\n")
	}
	return nil
}

func utf8Start(b byte) bool {
	return b&0xC0 != 0x80
}

func (t *TelegramService) SendFoundKey(ctx context.Context, key FoundKey) error {
	puzzle := strconv.Itoa(key.Puzzle)
	device := html.EscapeString(key.DeviceID)
	worker := html.EscapeString(key.WorkerName)
	address := html.EscapeString(key.Address)
	rangeHex := html.EscapeString(key.RangeHex)
	cipher := html.EscapeString(key.EncryptedKey)
	header := fmt.Sprintf(
		"🎯 <b>TARGET KEY FOUND</b>\n\n"+
			"<b>Puzzle:</b> %s\n"+
			"<b>设备:</b> <code>%s</code>\n"+
			"<b>Worker:</b> <code>%s</code>\n"+
			"<b>时间:</b> %s\n"+
			"<b>Address:</b> <code>%s</code>\n"+
			"<b>Range:</b> <code>%s</code>",
		puzzle, device, worker, formatUnixTime(key.FoundAt), address, rangeHex,
	)
	msg := header + "\n\n<b>RSA 加密私钥密文：</b>\n<pre>" + cipher + "</pre>\n\n" +
		"私钥未上传；请使用离线 RSA 私钥解密。"
	if len([]rune(msg)) <= 3900 {
		return t.sendHTML(ctx, msg)
	}
	if err := t.sendHTML(ctx, header); err != nil {
		return err
	}
	return t.sendChunkedHTMLPre(ctx, key.EncryptedKey)
}

func (t *TelegramService) sendChunkedHTMLPre(ctx context.Context, ciphertext string) error {
	const chunkRunes = 3000
	runes := []rune(ciphertext)
	for len(runes) > 0 {
		n := chunkRunes
		if len(runes) < n {
			n = len(runes)
		}
		chunk := string(runes[:n])
		if err := t.sendHTML(ctx, "<pre>"+html.EscapeString(chunk)+"</pre>"); err != nil {
			return err
		}
		runes = runes[n:]
	}
	return nil
}

func (t *TelegramService) Run(ctx context.Context) {
	offset, _ := t.store.getKV(ctx, "telegram_offset")
	var offsetID int64
	if offset != "" {
		offsetID, _ = strconv.ParseInt(offset, 10, 64)
	}
	backoff := 5 * time.Second
	for {
		select {
		case <-ctx.Done():
			return
		default:
		}

		payload := map[string]any{
			"timeout":         t.cfg.TelegramPollTimeout,
			"allowed_updates": []string{"message"},
		}
		if offsetID > 0 {
			payload["offset"] = offsetID
		}
		var updates []telegramUpdate
		callCtx, cancel := context.WithTimeout(ctx, time.Duration(t.cfg.TelegramPollTimeout+20)*time.Second)
		err := t.call(callCtx, "getUpdates", payload, &updates)
		cancel()
		if err != nil {
			if ctx.Err() != nil {
				return
			}
			t.logger.Printf("telegram poll failed: %v", err)
			if !sleepContext(ctx, backoff) {
				return
			}
			if backoff < time.Minute {
				backoff *= 2
				if backoff > time.Minute {
					backoff = time.Minute
				}
			}
			continue
		}
		backoff = 5 * time.Second
		for _, update := range updates {
			if update.UpdateID >= offsetID {
				offsetID = update.UpdateID + 1
			}
			if update.Message == nil {
				continue
			}
			if strconv.FormatInt(update.Message.Chat.ID, 10) != t.cfg.TelegramChatID {
				continue
			}
			reply, parseMode := t.handleCommand(ctx, update.Message.Text)
			if reply == "" {
				continue
			}
			sendCtx, sendCancel := context.WithTimeout(ctx, 25*time.Second)
			if parseMode == "HTML" {
				err = t.sendHTML(sendCtx, reply)
			} else {
				err = t.sendPlain(sendCtx, reply)
			}
			sendCancel()
			if err != nil {
				t.logger.Printf("telegram reply failed: %v", err)
			}
		}
		if offsetID > 0 {
			_ = t.store.setKV(ctx, "telegram_offset", strconv.FormatInt(offsetID, 10))
		}
	}
}

func sleepContext(ctx context.Context, d time.Duration) bool {
	timer := time.NewTimer(d)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return false
	case <-timer.C:
		return true
	}
}

const telegramHelp = `btcpuzzle 中心通知机器人

本机器人默认只主动推送 keyFound（包含 RSA 加密后的密文）；设备上线、下线、扫完范围不会主动通知。

手动查询：
/status   - 总览、在线数量、总速度和每台设备
/hashrate - 各设备实时速度
/online   - 在线/离线设备列表
/found    - 最近找到的密钥密文
/help     - 显示本帮助`

func (t *TelegramService) handleCommand(ctx context.Context, text string) (string, string) {
	fields := strings.Fields(strings.TrimSpace(text))
	if len(fields) == 0 {
		return "", ""
	}
	cmd := strings.ToLower(fields[0])
	if i := strings.IndexByte(cmd, '@'); i >= 0 {
		cmd = cmd[:i]
	}
	dashboard, err := t.store.dashboard(ctx, true)
	if err != nil {
		return "读取状态失败，请稍后重试。", ""
	}
	switch cmd {
	case "/start", "/help":
		return telegramHelp, ""
	case "/status":
		return buildTelegramStatus(dashboard), ""
	case "/hashrate", "/speed":
		return buildTelegramSpeed(dashboard), ""
	case "/online", "/workers":
		return buildTelegramOnline(dashboard), ""
	case "/found", "/keys":
		return buildTelegramFound(dashboard), "HTML"
	default:
		return "未知命令。\n\n" + telegramHelp, ""
	}
}

func buildTelegramStatus(d Dashboard) string {
	totalLine := fmt.Sprintf("在线 %d / %d，离线 %d，BTC 总速度 %s",
		d.Summary.Online, d.Summary.TotalWorkers, d.Summary.Offline, d.Summary.SpeedText)
	if d.Summary.TotalXMRHash > 0 {
		totalLine += "，XMR 总速度 " + d.Summary.XMRHashText
	}
	lines := []string{
		"📊 Puzzle 中心矿工总览",
		totalLine,
		"",
	}
	for _, w := range d.Workers {
		lines = append(lines, workerLine(w))
		if len(lines) >= 40 {
			lines = append(lines, "…还有更多设备，请打开网页查看")
			break
		}
	}
	if len(d.Workers) == 0 {
		lines = append(lines, "还没有设备上报。")
	}
	return strings.Join(lines, "\n")
}

func buildTelegramSpeed(d Dashboard) string {
	lines := []string{
		"⚡ 实时算力",
		fmt.Sprintf("BTC：%s · XMR：%s", d.Summary.SpeedText, d.Summary.XMRHashText),
		"",
	}
	for _, w := range d.Workers {
		if !w.Online {
			continue
		}
		lines = append(lines, fmt.Sprintf("%s/%s：%s", w.DeviceID, w.WorkerName, workerSpeedText(w)))
		if len(lines) >= 40 {
			break
		}
	}
	if len(lines) == 3 {
		lines = append(lines, "当前没有在线设备。")
	}
	return strings.Join(lines, "\n")
}

func buildTelegramOnline(d Dashboard) string {
	lines := []string{"🟢 在线情况", fmt.Sprintf("在线 %d，离线 %d", d.Summary.Online, d.Summary.Offline), ""}
	for _, w := range d.Workers {
		state := "离线"
		if w.Online {
			state = "在线 · " + formatDuration(w.OnlineSeconds)
		}
		lines = append(lines, fmt.Sprintf("%s/%s [%s]：%s（%s）",
			w.DeviceID, w.WorkerName, minerModeLabel(w), state, workerSpeedText(w)))
		if len(lines) >= 60 {
			break
		}
	}
	if len(d.Workers) == 0 {
		lines = append(lines, "还没有设备。")
	}
	return strings.Join(lines, "\n")
}

func buildTelegramFound(d Dashboard) string {
	if len(d.FoundKeys) == 0 {
		return "还没有找到密钥。"
	}
	keys := d.FoundKeys
	if len(keys) > 5 {
		keys = keys[:5]
	}
	var b strings.Builder
	b.WriteString("<b>最近找到的密钥</b>\n\n")
	for i, key := range keys {
		fmt.Fprintf(&b, "%d. Puzzle %d · %s/%s\n   %s · %s\n",
			i+1, key.Puzzle, html.EscapeString(key.DeviceID), html.EscapeString(key.WorkerName),
			html.EscapeString(key.Address), formatUnixTime(key.FoundAt))
	}
	latest := d.FoundKeys[0]
	b.WriteString("\n<b>最新密文：</b>\n<pre>")
	b.WriteString(html.EscapeString(latest.EncryptedKey))
	b.WriteString("</pre>\n\n私钥未上传，请使用离线 RSA 私钥解密。")
	return b.String()
}

func workerLine(w Worker) string {
	state := "🔴"
	if w.Online {
		state = "🟢"
	}
	extra := w.Model
	if w.MinerMode == "xmr" {
		if w.CPUThreads > 0 {
			extra = fmt.Sprintf("CPU %d线程", w.CPUThreads)
		} else {
			extra = "CPU 全部线程"
		}
	} else if w.Backend == "cpu" && w.CPUThreads > 0 {
		extra = fmt.Sprintf("CPU %d线程", w.CPUThreads)
	}
	target := fmt.Sprintf("P%d", w.Puzzle)
	if w.MinerMode == "xmr" {
		target = "XMR"
	}
	return fmt.Sprintf("%s %s/%s · %s · %s · %s",
		state, w.DeviceID, w.WorkerName, target, workerSpeedText(w), extra)
}

func minerModeLabel(w Worker) string {
	if w.MinerMode == "xmr" {
		return "XMR"
	}
	return "BTC"
}

func workerSpeedText(w Worker) string {
	if w.MinerMode == "xmr" {
		return w.XMRHashrateText
	}
	return w.SpeedFormatted
}

func formatDuration(seconds int64) string {
	if seconds <= 0 {
		return "0秒"
	}
	days := seconds / 86400
	seconds %= 86400
	hours := seconds / 3600
	seconds %= 3600
	minutes := seconds / 60
	seconds %= 60
	parts := make([]string, 0, 4)
	if days > 0 {
		parts = append(parts, fmt.Sprintf("%d天", days))
	}
	if hours > 0 || days > 0 {
		parts = append(parts, fmt.Sprintf("%d小时", hours))
	}
	if minutes > 0 || hours > 0 || days > 0 {
		parts = append(parts, fmt.Sprintf("%d分", minutes))
	}
	parts = append(parts, fmt.Sprintf("%d秒", seconds))
	return strings.Join(parts, "")
}
