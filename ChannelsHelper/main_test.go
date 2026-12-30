package main

import (
	"crypto/x509"
	"encoding/pem"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"

	"github.com/ltaoo/echo/cert"

	"wx_channel/pkg/scraper/wxchannels"
)

func TestCertificateIsOnlyGoodForChannels(t *testing.T) {
	dir := t.TempDir()
	if err := ensureCertificate(dir); err != nil {
		t.Fatal(err)
	}
	certPath, keyPath := paths(dir)
	first, _ := os.ReadFile(certPath)
	key, _ := os.ReadFile(keyPath)
	if info, _ := os.Stat(keyPath); info.Mode().Perm() != 0o600 {
		t.Fatal("the key must be private")
	}
	if err := ensureCertificate(dir); err != nil {
		t.Fatal(err)
	}
	if second, _ := os.ReadFile(certPath); string(first) != string(second) {
		t.Fatal("a valid certificate must be kept")
	}
	ca, caKey, err := cert.LoadRootCA(first, key)
	if err != nil {
		t.Fatal(err)
	}
	manager, _ := cert.NewManager(ca, caKey)
	roots := x509.NewCertPool()
	roots.AddCert(ca)
	for host, allowed := range map[string]bool{hosts[0]: true, hosts[1]: true, "mp.weixin.qq.com": false, "www.icbc.com.cn": false} {
		made, err := manager.GetCertificate(host)
		if err != nil {
			t.Fatal(err)
		}
		leaf, _ := x509.ParseCertificate(made.Certificate[0])
		if _, err = leaf.Verify(x509.VerifyOptions{DNSName: host, Roots: roots}); (err == nil) != allowed {
			t.Errorf("%s: %v", host, err)
		}
	}
	if block, _ := pem.Decode(first); block == nil {
		t.Fatal("not PEM")
	}
}

func TestOnlyKnownRequestsAreServed(t *testing.T) {
	proxied := 0
	proxy := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { proxied++ })
	h := handler(proxy, wxchannels.NewClient(wxchannels.ClientOptions{}), "127.0.0.1:5", "secret", "PROXY 127.0.0.1:7890")
	do := func(method, target, host string, headers map[string]string) *httptest.ResponseRecorder {
		r := httptest.NewRequest(method, target, nil)
		r.Host = host
		if method != http.MethodConnect {
			r.URL.Host = ""
		}
		for k, v := range headers {
			r.Header.Set(k, v)
		}
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		return w
	}
	own, auth := "127.0.0.1:5", map[string]string{"Authorization": "Bearer secret"}
	do("CONNECT", "channels.weixin.qq.com:443", "channels.weixin.qq.com:443", nil)
	for _, other := range []string{"mp.weixin.qq.com:443", "channels.weixin.qq.com.evil.com:443", "channels.weixin.qq.com:22"} {
		if do("CONNECT", other, other, nil).Code != 403 {
			t.Error(other)
		}
	}
	if proxied != 1 {
		t.Error("proxied", proxied)
	}
	if do("GET", "/api/channels/status", own, nil).Code != 403 || do("GET", "/api/channels/status", "evil.com", auth).Code != 403 {
		t.Error("lookups need the token and our own address")
	}
	if w := do("GET", "/api/channels/status", own, auth); !strings.Contains(w.Body.String(), `"available":false`) {
		t.Error(w.Body.String())
	}
	if do("GET", "/ws/channels", own, map[string]string{"Origin": "https://evil.com"}).Code != 403 {
		t.Error("foreign page connected")
	}
	if script := do("GET", "/proxy.pac", own, nil).Body.String(); !strings.Contains(script, `"PROXY 127.0.0.1:5; PROXY 127.0.0.1:7890"`) {
		t.Error(script)
	}
}
