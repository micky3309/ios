// Package tlsutil 负责 qtun 的 TLS 材料：自签证书生成、SPKI 指纹计算与校验。
//
// 设计取舍：不建 CA，不走 ACME。服务端自签一张证书，客户端固定它的
// SPKI SHA-256 指纹。换证书只需把新指纹填进客户端配置，不需要重新签发。
//
// 指纹用 SPKI 而不是整张证书的 SHA-256：这样证书到期重新生成时，
// 只要密钥不变（用同一个 key.pem），指纹就不变，客户端无需改动。
package tlsutil

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/hex"
	"encoding/pem"
	"errors"
	"fmt"
	"math/big"
	"net"
	"os"
	"strings"
	"time"
)

// ---------------------------------------------------------------------------
// 指纹
// ---------------------------------------------------------------------------

// Fingerprint 返回证书公钥的 SPKI SHA-256，形如 "sha256:AB:CD:...".
func Fingerprint(cert *x509.Certificate) string {
	sum := sha256.Sum256(cert.RawSubjectPublicKeyInfo)
	return "sha256:" + hex.EncodeToString(sum[:])
}

// NormalizeFingerprint 把各种写法的指纹统一成裸小写 hex（去掉冒号/空格/sha256: 前缀）。
func NormalizeFingerprint(s string) string {
	s = strings.ToLower(strings.TrimSpace(s))
	s = strings.TrimPrefix(s, "sha256:")
	s = strings.ReplaceAll(s, ":", "")
	s = strings.ReplaceAll(s, " ", "")
	return s
}

// VerifyFingerprint 常量时间比较两个指纹（已归一化）。
func VerifyFingerprint(cert *x509.Certificate, want string) error {
	if want == "" {
		return errors.New("tlsutil: 未配置期望指纹")
	}
	got := NormalizeFingerprint(Fingerprint(cert))
	exp := NormalizeFingerprint(want)
	if len(got) != len(exp) {
		return fmt.Errorf("tlsutil: 指纹不匹配 (got %s)", got)
	}
	// 定长比较，避免时序侧信道。长度已相等。
	var diff byte
	for i := 0; i < len(got); i++ {
		diff |= got[i] ^ exp[i]
	}
	if diff != 0 {
		return fmt.Errorf("tlsutil: 指纹不匹配 (got %s, want %s)", got, exp)
	}
	return nil
}

// ---------------------------------------------------------------------------
// 自签证书
// ---------------------------------------------------------------------------

// CertPair 是服务端证书与私钥的 PEM 字节。
type CertPair struct {
	CertPEM []byte
	KeyPEM  []byte
}

// GenerateSelfSigned 生成一张自签证书。
//
// 注意：长期有效（默认 10 年）是有意的 —— 我们靠指纹固定信任，而不是靠有效期。
// 证书过期只会让 TLS 栈抱怨，客户端仍按指纹校验；但为了少踩坑，给足 10 年。
func GenerateSelfSigned(hosts []string, validFor time.Duration) (*CertPair, error) {
	if validFor <= 0 {
		validFor = 10 * 365 * 24 * time.Hour
	}

	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, fmt.Errorf("tlsutil: 生成密钥失败: %w", err)
	}

	serialMax := new(big.Int).Lsh(big.NewInt(1), 128)
	serial, err := rand.Int(rand.Reader, serialMax)
	if err != nil {
		return nil, fmt.Errorf("tlsutil: 生成序列号失败: %w", err)
	}

	// 确保 CN/SAN 里至少有一个名字，否则部分 TLS 栈会拒绝。
	if len(hosts) == 0 {
		hosts = []string{"qtun"}
	}

	tmpl := &x509.Certificate{
		SerialNumber:          serial,
		Subject:               pkix.Name{CommonName: hosts[0], Organization: []string{"qtun"}},
		NotBefore:             time.Now().Add(-time.Hour), // 容忍轻微时钟偏差
		NotAfter:              time.Now().Add(validFor),
		KeyUsage:              x509.KeyUsageDigitalSignature | x509.KeyUsageKeyEncipherment,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		BasicConstraintsValid: true,
		IsCA:                  true, // 自签根，标记为 CA 以免某些栈抱怨
	}

	for _, h := range hosts {
		if ip := net.ParseIP(h); ip != nil {
			tmpl.IPAddresses = append(tmpl.IPAddresses, ip)
		} else {
			tmpl.DNSNames = append(tmpl.DNSNames, h)
		}
	}

	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		return nil, fmt.Errorf("tlsutil: 签发证书失败: %w", err)
	}

	keyDER, err := x509.MarshalECPrivateKey(key)
	if err != nil {
		return nil, fmt.Errorf("tlsutil: 序列化私钥失败: %w", err)
	}

	return &CertPair{
		CertPEM: pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}),
		KeyPEM:  pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyDER}),
	}, nil
}

// LoadOrCreate 从磁盘读取证书；不存在则生成并写回（0600 私钥）。
func LoadOrCreate(certPath, keyPath string, hosts []string) (*CertPair, error) {
	certOK := fileExists(certPath)
	keyOK := fileExists(keyPath)

	if certOK && keyOK {
		c, err := os.ReadFile(certPath)
		if err != nil {
			return nil, err
		}
		k, err := os.ReadFile(keyPath)
		if err != nil {
			return nil, err
		}
		return &CertPair{CertPEM: c, KeyPEM: k}, nil
	}

	pair, err := GenerateSelfSigned(hosts, 0)
	if err != nil {
		return nil, err
	}
	if err := os.WriteFile(certPath, pair.CertPEM, 0o644); err != nil {
		return nil, fmt.Errorf("tlsutil: 写证书失败: %w", err)
	}
	if err := os.WriteFile(keyPath, pair.KeyPEM, 0o600); err != nil {
		return nil, fmt.Errorf("tlsutil: 写私钥失败: %w", err)
	}
	return pair, nil
}

// ParseCert 解析 PEM 证书的第一块。
func ParseCert(certPEM []byte) (*x509.Certificate, error) {
	block, _ := pem.Decode(certPEM)
	if block == nil {
		return nil, errors.New("tlsutil: 无法解析 PEM")
	}
	return x509.ParseCertificate(block.Bytes)
}

// ---------------------------------------------------------------------------
// tls.Config
// ---------------------------------------------------------------------------

// ServerConfig 构造服务端 tls.Config。
func ServerConfig(pair *CertPair) (*tls.Config, error) {
	cert, err := tls.X509KeyPair(pair.CertPEM, pair.KeyPEM)
	if err != nil {
		return nil, fmt.Errorf("tlsutil: 加载密钥对失败: %w", err)
	}
	return &tls.Config{
		Certificates: []tls.Certificate{cert},
		MinVersion:   tls.VersionTLS13,
		NextProtos:   []string{protoALPN},
	}, nil
}

// ClientConfig 构造客户端 tls.Config，用固定指纹代替 CA 验证。
//
// 做法：InsecureSkipVerify=true 关掉标准链校验，然后在 VerifyPeerCertificate
// 里自己按 SPKI 指纹比对。这是指纹固定（certificate pinning）的标准写法。
func ClientConfig(serverName, wantFingerprint string) *tls.Config {
	return &tls.Config{
		ServerName:         serverName,
		MinVersion:         tls.VersionTLS13,
		NextProtos:         []string{protoALPN},
		InsecureSkipVerify: true, // 由 VerifyPeerCertificate 接管
		VerifyPeerCertificate: func(rawCerts [][]byte, _ [][]*x509.Certificate) error {
			if len(rawCerts) == 0 {
				return errors.New("tlsutil: 服务端未提供证书")
			}
			cert, err := x509.ParseCertificate(rawCerts[0])
			if err != nil {
				return fmt.Errorf("tlsutil: 解析服务端证书失败: %w", err)
			}
			return VerifyFingerprint(cert, wantFingerprint)
		},
	}
}

// ClientConfigALPN 与 ClientConfig 相同（同样用 SPKI 指纹固定服务端），
// 但使用调用方指定的 ALPN 列表。iOS 直连内核用它连接服务端的直连信令口
// （ALPN=qtun-direct/1），而不是设备控制面（qtun/1）。
func ClientConfigALPN(serverName, wantFingerprint string, alpn ...string) *tls.Config {
	c := ClientConfig(serverName, wantFingerprint)
	if len(alpn) > 0 {
		c.NextProtos = append([]string(nil), alpn...)
	}
	return c
}

const protoALPN = "qtun/1"

func fileExists(p string) bool {
	st, err := os.Stat(p)
	return err == nil && !st.IsDir()
}
