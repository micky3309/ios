// Package logx 是一个极简的分级日志器。
//
// 为什么不引 zap/logrus：这个项目要保证"单二进制、零依赖膨胀"，而我们的日志
// 需求只有「带级别和时间戳写一行」。标准库 log 加 30 行包装就够。
//
// 落点模型：Logger 有一个「主输出」（out，默认 stderr）+ 若干「附加落点」
// （sinks）。前台运行时只写 stderr，行为与以前完全一致；服务模式下主输出
// 换成 FileSink（Windows 服务的 stdout/stderr 是黑洞，不落盘等于没日志）。
package logx

import (
	"fmt"
	"io"
	"os"
	"strings"
	"sync"
	"time"
)

// Level 是日志级别。
type Level int

// 级别定义。
const (
	Debug Level = iota
	Info
	Warn
	Error
	Off
)

// ParseLevel 解析级别名。
func ParseLevel(s string) Level {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "debug":
		return Debug
	case "warn", "warning":
		return Warn
	case "error":
		return Error
	case "off", "none":
		return Off
	default:
		return Info
	}
}

func (l Level) String() string {
	switch l {
	case Debug:
		return "DBG"
	case Info:
		return "INF"
	case Warn:
		return "WRN"
	case Error:
		return "ERR"
	default:
		return "???"
	}
}

// Logger 是并发安全的日志器。
type Logger struct {
	mu    sync.Mutex
	out   io.Writer
	level Level
	tag   string

	// sinks 是附加落点：每条日志在主输出之后再写一份。
	// 典型用途是「前台运行时同时写 stderr 和日志文件」，方便边看屏边留档。
	sinks []io.Writer

	// closers 是随日志器一起关闭的资源（通常是 FileSink 的文件句柄）。
	closers []io.Closer
}

// New 创建日志器（写 stderr）。
func New(tag string, level Level) *Logger {
	return &Logger{out: os.Stderr, level: level, tag: tag}
}

// SetOutput 替换输出目标（测试用）。
//
// 注意：它只替换主输出，已经通过 AddSink 追加的附加落点不受影响。
func (l *Logger) SetOutput(w io.Writer) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.out = w
}

// SetLevel 调整级别（配置热重载时用：改了 log_level 不用重启进程）。
func (l *Logger) SetLevel(lv Level) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.level = lv
}

// AddSink 追加一个输出落点：每条日志在写主输出后再额外写一份。
//
// 为什么需要：服务模式要落盘、前台调试想看屏。双写比「二选一」好排错，
// 而 Logger 已经是并发安全的，多写一份几乎不花钱。
func (l *Logger) AddSink(w io.Writer) {
	if w == nil {
		return
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	l.sinks = append(l.sinks, w)
}

// AddCloser 登记一个随日志器关闭的资源（通常是 FileSink）。
func (l *Logger) AddCloser(c io.Closer) {
	if c == nil {
		return
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	l.closers = append(l.closers, c)
}

// Close 关闭登记过的资源。可重复调用。
func (l *Logger) Close() error {
	l.mu.Lock()
	cs := l.closers
	l.closers = nil
	l.mu.Unlock()

	var first error
	for _, c := range cs {
		if err := c.Close(); err != nil && first == nil {
			first = err
		}
	}
	return first
}

// WithTag 返回一个带新标签的日志器（共享同一输出、附加落点与级别）。
func (l *Logger) WithTag(tag string) *Logger {
	l.mu.Lock()
	defer l.mu.Unlock()
	return &Logger{
		out:   l.out,
		sinks: append([]io.Writer(nil), l.sinks...),
		level: l.level,
		tag:   l.tag + "/" + tag,
	}
}

func (l *Logger) log(lv Level, format string, args ...any) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if lv < l.level {
		return
	}
	// 一次格式化、一次转 []byte，再多落点复用 —— 避免每个 sink 各格式化一遍。
	ts := time.Now().Format("2006-01-02 15:04:05.000")
	line := fmt.Sprintf("%s %s [%s] %s\n", ts, lv.String(), l.tag, fmt.Sprintf(format, args...))
	b := []byte(line)
	if l.out != nil {
		_, _ = l.out.Write(b)
	}
	for _, w := range l.sinks {
		_, _ = w.Write(b)
	}
}

// Debugf 记一条 debug 日志。
func (l *Logger) Debugf(format string, args ...any) { l.log(Debug, format, args...) }

// Infof 记一条 info 日志。
func (l *Logger) Infof(format string, args ...any) { l.log(Info, format, args...) }

// Warnf 记一条 warn 日志。
func (l *Logger) Warnf(format string, args ...any) { l.log(Warn, format, args...) }

// Errorf 记一条 error 日志。
func (l *Logger) Errorf(format string, args ...any) { l.log(Error, format, args...) }
