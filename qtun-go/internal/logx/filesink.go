package logx

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sync"
)

// 默认轮转参数。
const (
	// DefaultMaxSize 是单个日志文件的大小上限：10 MB。
	DefaultMaxSize int64 = 10 << 20

	// DefaultMaxFiles 是「活动文件 + 归档」的总数上限：5 个。
	// 也就是说 client.log 之外最多再留 client.log.1 .. client.log.4，
	// 总占用上限约 50 MB，对常驻服务足够，也不会把磁盘写爆。
	DefaultMaxFiles = 5
)

// FileSink 是带大小轮转的日志文件落点。
//
// 为什么自己写而不是用 lumberjack：项目坚持「零依赖膨胀」，轮转逻辑本身只有
// 几十行；更关键的是 Windows 不允许重命名「正被打开」的文件，必须严格按
// 「关闭 → 改名 → 重开」的顺序来，第三方库的时机不好控制。
//
// 并发安全：Write 全程持锁，且单次 Write 只会写入完整的一行（Logger 保证
// 一次调用只传一行），所以多 goroutine 同时打日志不会出现半行交错。
type FileSink struct {
	mu sync.Mutex

	path     string // 活动文件的绝对路径
	maxSize  int64
	maxFiles int

	f      *os.File
	size   int64
	closed bool
}

// NewFileSink 打开（或创建）日志文件，并按大小自动轮转。
//
//	path     活动文件路径，如 C:\qtun\logs\qtun-client.log
//	maxSize  单文件大小上限（字节），<=0 用 DefaultMaxSize
//	maxFiles 总文件数上限（含活动文件），<=0 用 DefaultMaxFiles
//
// 目录不存在会自动创建 —— 服务以 LocalSystem 运行时目录可能压根没建过。
func NewFileSink(path string, maxSize int64, maxFiles int) (*FileSink, error) {
	if path == "" {
		return nil, fmt.Errorf("日志文件路径不能为空")
	}
	if maxSize <= 0 {
		maxSize = DefaultMaxSize
	}
	if maxFiles <= 0 {
		maxFiles = DefaultMaxFiles
	}

	abs, err := filepath.Abs(path)
	if err != nil {
		return nil, fmt.Errorf("解析日志路径 %q 失败: %w", path, err)
	}
	if err := os.MkdirAll(filepath.Dir(abs), 0o755); err != nil {
		return nil, fmt.Errorf("创建日志目录 %s 失败: %w", filepath.Dir(abs), err)
	}

	s := &FileSink{path: abs, maxSize: maxSize, maxFiles: maxFiles}
	if err := s.openLocked(); err != nil {
		return nil, err
	}
	// 上次异常退出留下的巨无霸（比如被管道灌了一整晚）：启动时立刻轮转一次，
	// 免得第一行日志就触发轮转、把现场挤掉。
	if s.size >= s.maxSize {
		if err := s.rotateLocked(); err != nil {
			_ = s.f.Close()
			s.closed = true
			return nil, err
		}
	}
	return s, nil
}

// openLocked 以追加模式打开活动文件（调用方持锁或刚构造）。
func (s *FileSink) openLocked() error {
	f, err := os.OpenFile(s.path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
	if err != nil {
		return fmt.Errorf("打开日志文件 %s 失败: %w", s.path, err)
	}
	st, err := f.Stat()
	if err != nil {
		_ = f.Close()
		return fmt.Errorf("读取日志文件信息 %s 失败: %w", s.path, err)
	}
	s.f = f
	s.size = st.Size()
	return nil
}

// archiveName 返回第 i 个归档文件名（i 从 1 开始，1 是最新的归档）。
func (s *FileSink) archiveName(i int) string {
	return fmt.Sprintf("%s.%d", s.path, i)
}

// rotateLocked 关闭当前文件、滚动归档、重开空文件。调用方必须持锁。
func (s *FileSink) rotateLocked() error {
	if s.f != nil {
		_ = s.f.Close()
		s.f = nil
	}

	// 先删最旧的（否则改名时会被占用/残留）。
	if s.maxFiles > 1 {
		_ = os.Remove(s.archiveName(s.maxFiles - 1))
	}
	// 从旧到新腾位置：.N-2 → .N-1 …… .1 → .2。
	for i := s.maxFiles - 2; i >= 1; i-- {
		_ = os.Rename(s.archiveName(i), s.archiveName(i+1))
	}
	// 活动文件 → .1。改名失败（被占用）不致命：直接清空重写，日志不能因为
	// 轮转失败就停摆。
	if err := os.Rename(s.path, s.archiveName(1)); err != nil {
		if f, oerr := os.OpenFile(s.path, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o644); oerr == nil {
			_ = f.Close()
		}
	}

	if err := s.openLocked(); err != nil {
		return err
	}
	return nil
}

// Write 实现 io.Writer：超限先轮转，再整行写入。
func (s *FileSink) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed || s.f == nil {
		return 0, os.ErrClosed
	}
	// s.size > 0 的条件很重要：单行就超过 maxSize 时不能无限轮转。
	if s.size > 0 && s.size+int64(len(p)) > s.maxSize {
		if err := s.rotateLocked(); err != nil {
			return 0, err
		}
	}
	n, err := s.f.Write(p)
	s.size += int64(n)
	return n, err
}

// Path 返回活动文件的绝对路径（安装服务时打印给人看）。
func (s *FileSink) Path() string { return s.path }

// Close 关闭文件句柄。可重复调用。
func (s *FileSink) Close() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return nil
	}
	s.closed = true
	if s.f == nil {
		return nil
	}
	err := s.f.Close()
	s.f = nil
	return err
}

// 编译期断言：FileSink 必须同时满足 io.Writer / io.Closer。
var (
	_ io.Writer = (*FileSink)(nil)
	_ io.Closer = (*FileSink)(nil)
)

// NewFileLogger 创建「只写文件」的日志器。
//
// 服务模式必须用它：Windows 服务的 stdout/stderr 没有控制台，写进去等于丢了。
func NewFileLogger(tag string, level Level, path string, maxSize int64, maxFiles int) (*Logger, error) {
	s, err := NewFileSink(path, maxSize, maxFiles)
	if err != nil {
		return nil, err
	}
	l := &Logger{out: s, level: level, tag: tag, closers: []io.Closer{s}}
	return l, nil
}
