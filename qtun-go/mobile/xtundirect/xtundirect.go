// Package xtundirect 是 iOS 可链接的 Go 直连内核（gomobile bind 入口）。
//
// 用法（Swift，XCFramework 模块名 XtunDirect，符号前缀 Xtundirect）：
//
//	// 注意：Start 会阻塞到直连建立或失败（总时限由 config 的 start_timeout_ms
//	// 控制，建议 3000~5000ms），必须在后台队列调用，不要卡主线程。
//	let statusJSON = XtundirectStart(configJSON)   // 返回状态 JSON
//	// status.ok == true 且 status.carrier == "p2p" → 用 status.local_port
//	// status.ok == false（relay_fallback == true）→ 关闭直连，立即走 QTGW 中继
//	defer { XtundirectStop() }
//	let cur = XtundirectStatus()
//
// 设计约束：
//   - 不引 internal/client / 托盘 / Windows 依赖；只复用 internal/directclient
//     （而 directclient 只依赖 proto/p2p/punch/link/tlsutil/relay/logx）。
//   - 全局单实例（iOS 侧同一时刻只开一条直连隧道）；Start 会先停掉旧实例。
//   - 票据只在 config JSON 里传进来，绝不打印/回显/写日志。
//   - 所有复杂结构走 JSON 字符串，避免 gomobile 的类型限制。
package xtundirect

import (
	"context"
	"encoding/json"
	"sync"

	"qtun/internal/directclient"
)

var (
	mu  sync.Mutex
	cur *directclient.Client
)

// Version 返回内核版本串（与 directclient.Version 一致）。
func Version() string { return directclient.Version }

// Start 启动直连内核并阻塞到「直连已建立（carrier=p2p）或失败」。
//
// configJSON 字段见 directclient.Config（server/server_fp/ticket/service_id/
// budget_ms/start_timeout_ms/local_listen/log_level/version）。
// 返回状态 JSON（directclient.Status）：
//   - 成功：{"ok":true,"running":true,"carrier":"p2p","local_port":<随机端口>,
//     "peer":"ip:port","rtt_ms":...,"relay_fallback":false,...}
//   - 失败：{"ok":false,"running":false,"carrier":"relay","relay_fallback":true,
//     "error":"直连失败[...]: ..."}（error 不含票据）
//
// 失败时调用方必须立刻回退 QTGW 中继；本函数不会自动重试或回退。
func Start(configJSON string) string {
	var cfg directclient.Config
	if err := json.Unmarshal([]byte(configJSON), &cfg); err != nil {
		return failJSON("配置解析失败: " + err.Error())
	}

	// 全局单实例：先停掉旧内核（幂等），再启新的。
	mu.Lock()
	old := cur
	cur = nil
	mu.Unlock()
	if old != nil {
		old.Close()
	}

	c, err := directclient.Start(context.Background(), cfg)
	if err != nil {
		return failJSON(err.Error())
	}
	mu.Lock()
	cur = c
	mu.Unlock()
	return statusJSON(c.Status())
}

// Stop 停止直连内核并释放本机监听端口；幂等，未启动时为空操作。
func Stop() {
	mu.Lock()
	c := cur
	cur = nil
	mu.Unlock()
	if c != nil {
		c.Close()
	}
}

// Status 返回当前状态 JSON；未启动时 ok=false、relay_fallback=true。
func Status() string {
	mu.Lock()
	c := cur
	mu.Unlock()
	if c == nil {
		return failJSON("直连未启动")
	}
	return statusJSON(c.Status())
}

// statusJSON 把状态结构编码成 JSON 字符串。
func statusJSON(st directclient.Status) string {
	b, err := json.Marshal(st)
	if err != nil {
		return failJSON("状态编码失败: " + err.Error())
	}
	return string(b)
}

// failJSON 生成失败状态：ok=false、carrier=relay、relay_fallback=true。
func failJSON(msg string) string {
	st := directclient.Status{
		OK:            false,
		Running:       false,
		Carrier:       "relay",
		RelayFallback: true,
		Error:         msg,
		Version:       directclient.Version,
	}
	b, _ := json.Marshal(st)
	return string(b)
}
