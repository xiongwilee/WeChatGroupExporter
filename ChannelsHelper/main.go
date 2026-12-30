// The part of wx_channels_download (https://github.com/ltaoo/wx_channels_download) this app needs:
// it lets WeChat's own Channels page look up a video. Runs only while the app is connected.
//
// Only two hosts are ever decrypted, the certificate is made on this Mac and valid for nothing
// else, no root is needed, and everything listens on this Mac only.
package main

import (
	"context"
	"crypto/rand"
	"crypto/rsa"
	"crypto/subtle"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"encoding/pem"
	"flag"
	"fmt"
	"io"
	"math/big"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/ltaoo/echo"
	"github.com/rs/zerolog"

	"wx_channel/pkg/scraper/wxchannels"
)

var hosts = []string{"channels.weixin.qq.com", "res.wx.qq.com"}

// Pages that may connect to the lookup socket.
var pageOrigins = map[string]bool{"https://channels.weixin.qq.com": true, "https://liteapp.weixin.qq.com": true}

const certificateName = "WeChat Export Helper Channels"

func main() {
	if len(os.Args) < 2 {
		fail(fmt.Errorf("usage: %s certificate|serve", os.Args[0]))
	}
	flags := flag.NewFlagSet(os.Args[1], flag.ExitOnError)
	dir := flags.String("dir", "", "folder for the certificate")
	upstream := flags.String("upstream", "", "proxy this Mac already uses, e.g. http://127.0.0.1:7890")
	otherwise := flags.String("otherwise", "DIRECT", "PAC result for all other traffic")
	keepCache := flags.Bool("keep-cache", false, "leave WeChat's page cache alone")
	_ = flags.Parse(os.Args[2:])
	if *dir == "" {
		fail(fmt.Errorf("-dir is required"))
	}
	var err error
	switch os.Args[1] {
	case "certificate":
		err = ensureCertificate(*dir)
	case "serve":
		err = serve(*dir, *upstream, *otherwise, *keepCache)
	default:
		err = fmt.Errorf("unknown command %s", os.Args[1])
	}
	if err != nil {
		fail(err)
	}
}

func fail(err error) {
	fmt.Fprintln(os.Stderr, err)
	os.Exit(1)
}

func paths(dir string) (string, string) {
	return filepath.Join(dir, "channels-ca.pem"), filepath.Join(dir, "channels-ca.key")
}

// ensureCertificate keeps a usable certificate or makes a new one.
func ensureCertificate(dir string) error {
	certPath, keyPath := paths(dir)
	if data, err := os.ReadFile(certPath); err == nil {
		if block, _ := pem.Decode(data); block != nil {
			cert, err := x509.ParseCertificate(block.Bytes)
			_, keyErr := os.Stat(keyPath)
			if err == nil && keyErr == nil && time.Until(cert.NotAfter) > 14*24*time.Hour {
				return nil
			}
		}
	}
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		return err
	}
	serial, err := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 127))
	if err != nil {
		return err
	}
	template := &x509.Certificate{
		SerialNumber:                serial,
		Subject:                     pkix.Name{CommonName: certificateName},
		NotBefore:                   time.Now().Add(-time.Hour),
		NotAfter:                    time.Now().AddDate(1, 0, 0),
		KeyUsage:                    x509.KeyUsageCertSign,
		BasicConstraintsValid:       true,
		IsCA:                        true,
		MaxPathLenZero:              true,
		PermittedDNSDomainsCritical: true,
		PermittedDNSDomains:         hosts,
	}
	der, err := x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	keyPEM := pem.EncodeToMemory(&pem.Block{Type: "RSA PRIVATE KEY", Bytes: x509.MarshalPKCS1PrivateKey(key)})
	_ = os.Remove(keyPath)
	if err := os.WriteFile(keyPath, keyPEM, 0o600); err != nil {
		return err
	}
	return os.WriteFile(certPath, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), 0o600)
}

func serve(dir, upstream, otherwise string, keepCache bool) error {
	token := os.Getenv("CHANNELS_HELPER_TOKEN")
	if len(token) < 16 {
		return fmt.Errorf("CHANNELS_HELPER_TOKEN is missing")
	}
	certPath, keyPath := paths(dir)
	cert, err := os.ReadFile(certPath)
	if err != nil {
		return err
	}
	key, err := os.ReadFile(keyPath)
	if err != nil {
		return err
	}
	out, err := claimOutput()
	if err != nil {
		return err
	}
	echo.SetLogEnabled(false)
	proxy, err := echo.NewEchoWithOptions(cert, key, &echo.Options{InterceptOnlyMatched: true, UpstreamProxy: upstream})
	if err != nil {
		return err
	}
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return err
	}
	address := listener.Addr().String()
	logger := zerolog.Nop()
	client := wxchannels.NewClient(wxchannels.ClientOptions{})
	for _, plugin := range wxchannels.NewInterceptorPlugins(wxchannels.InterceptorConfig{
		Version: "app",
		Mode:    "release",
		FrontendVariables: map[string]any{
			"apiHost": address, "apiOrigin": "http://" + address, "apiProtocol": "http",
			"channelsWSURL": "ws://" + address + "/ws/channels",
		},
	}, &logger) {
		proxy.AddPlugin(plugin)
	}
	if !keepCache {
		clearPageCache(&logger)
	}

	go func() {
		// The app holds the other end: when it is gone, so are we.
		_, _ = io.Copy(io.Discard, os.Stdin)
		os.Exit(0)
	}()
	fmt.Fprintf(out, "{\"port\":%d}\n", listener.Addr().(*net.TCPAddr).Port)
	server := &http.Server{Handler: handler(proxy, client, address, token, otherwise), ReadHeaderTimeout: 20 * time.Second}
	return server.Serve(listener)
}

// claimOutput keeps standard output for the ready line alone. Some libraries hold on to the original
// output from the moment they are loaded, so the descriptor itself is redirected, not just os.Stdout.
func claimOutput() (*os.File, error) {
	kept, err := syscall.Dup(1)
	if err != nil {
		return nil, err
	}
	syscall.CloseOnExec(kept)
	null, err := os.OpenFile(os.DevNull, os.O_WRONLY, 0)
	if err != nil {
		return nil, err
	}
	defer null.Close()
	if err := syscall.Dup2(int(null.Fd()), 1); err != nil {
		return nil, err
	}
	return os.NewFile(uintptr(kept), "ready"), nil
}

// WeChat keeps the page script it loaded without us. The library moves that cache entry to a backup
// folder once per WeChat version; we come and go, so it has to look every time.
func clearPageCache(logger *zerolog.Logger) {
	if home, err := os.UserHomeDir(); err == nil {
		_ = os.Remove(filepath.Join(home, "Library/Containers/com.tencent.xinWeChat/Data/Documents/app_data/radium/web/profiles/.wxchannels-liteapp-sdk-version"))
	}
	wxchannels.StartLiteAppCacheCleanup(context.Background(), "app", logger)
}

func pac(address, otherwise string) string {
	return fmt.Sprintf(`function FindProxyForURL(url, host) {
  if (url.substring(0, 6) == "https:" && (host == "%s" || host == "%s")) return "PROXY %s; %s";
  return "%s";
}
`, hosts[0], hosts[1], address, otherwise, otherwise)
}

func handler(proxy http.Handler, client *wxchannels.Client, address, token, otherwise string) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodConnect {
			for _, host := range hosts {
				if r.Host == host+":443" {
					proxy.ServeHTTP(w, r)
					return
				}
			}
			http.Error(w, "not handled here", http.StatusForbidden)
			return
		}
		// Rejects web pages that reach us through a name of their own.
		if r.Host != address || r.URL.Host != "" {
			http.Error(w, "not handled here", http.StatusForbidden)
			return
		}
		switch r.URL.Path {
		case "/proxy.pac":
			w.Header().Set("Content-Type", "application/x-ns-proxy-autoconfig")
			_, _ = io.WriteString(w, pac(address, otherwise))
			return
		case "/ws/channels":
			if !pageOrigins[r.Header.Get("Origin")] {
				http.Error(w, "unknown page", http.StatusForbidden)
				return
			}
			client.ServeWebsocket(w, r)
			return
		}
		if subtle.ConstantTimeCompare([]byte(r.Header.Get("Authorization")), []byte("Bearer "+token)) != 1 {
			http.Error(w, "not allowed", http.StatusForbidden)
			return
		}
		switch r.URL.Path {
		case "/api/channels/status":
			answer(w, map[string]any{"available": client.Available()}, nil)
		case "/api/channels/feed/profile":
			query := r.URL.Query()
			data, err := client.FetchChannelsFeedProfile(strings.TrimSpace(query.Get("oid")), strings.TrimSpace(query.Get("nid")), "", "")
			answer(w, data, err)
		default:
			http.NotFound(w, r)
		}
	})
}

func answer(w http.ResponseWriter, data any, err error) {
	reply := map[string]any{"code": 0, "data": data}
	if err != nil {
		reply = map[string]any{"code": 400, "msg": err.Error()}
	}
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(reply)
}
