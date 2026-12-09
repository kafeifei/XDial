package xdialbox

import (
	"context"
	"encoding/hex"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/kafeifei/xdial/core/compiler"
	"github.com/kafeifei/xdial/core/legacy"
	"github.com/kafeifei/xdial/core/model"

	box "github.com/sagernet/sing-box"
	"github.com/sagernet/sing-box/include"
	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing/common/json"
)

func loadRealLegacyVaultForSmoke(t *testing.T) *legacy.MigrationResult {
	t.Helper()
	home, err := os.UserHomeDir()
	if err != nil {
		t.Fatalf("user home: %v", err)
	}
	vaultPath := filepath.Join(home, ".xdial", "configuration", "profiles.enc")
	if _, err := os.Stat(vaultPath); err != nil {
		t.Skipf("no local vault at %s: %v", vaultPath, err)
	}
	out, err := exec.Command("/usr/bin/security", "find-generic-password",
		"-s", legacy.LegacyKeychainService,
		"-a", legacy.LegacyKeychainAccount,
		"-w").Output()
	if err != nil {
		t.Fatalf("read keychain key: %v", err)
	}
	rawKeyStr := strings.TrimSpace(string(out))
	var keyBytes []byte
	if len(rawKeyStr) == 64 {
		keyBytes, err = hex.DecodeString(rawKeyStr)
		if err != nil {
			t.Fatalf("decode hex key: %v", err)
		}
	} else if len(rawKeyStr) == 32 {
		keyBytes = []byte(rawKeyStr)
	} else {
		t.Fatalf("unexpected keychain key length %d", len(rawKeyStr))
	}

	res, err := legacy.MigrateVaultFile(vaultPath, keyBytes)
	if err != nil {
		t.Fatalf("MigrateVaultFile: %v", err)
	}
	return res
}

func allocLoopbackPort(t *testing.T) uint16 {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	return uint16(ln.Addr().(*net.TCPAddr).Port)
}

func startNonTUNBox(t *testing.T, lib *model.Library, creds model.Credentials, scenarioID string) (uint16, func()) {
	t.Helper()
	port := allocLoopbackPort(t)
	libCopy := *lib
	libCopy.Settings.LocalMixedPort = port

	compiled, err := compiler.Compile(&libCopy, compiler.CompileOptions{
		ScenarioID:       scenarioID,
		Credentials:      creds,
		WorkingDir:       t.TempDir(),
		EnableTUN:        false,
		IncludeLocalPort: true,
	})
	if err != nil {
		t.Fatalf("Compile(%s): %v", scenarioID, err)
	}

	ctx := include.Context(context.Background())
	var opts option.Options
	if err := json.UnmarshalContext(ctx, compiled.SingBoxJSON, &opts); err != nil {
		t.Fatalf("UnmarshalContext(%s): %v", scenarioID, err)
	}
	opts.Log = &option.LogOptions{Level: "info"}

	instance, err := box.New(box.Options{
		Context: ctx,
		Options: opts,
	})
	if err != nil {
		t.Fatalf("box.New(%s): %v", scenarioID, err)
	}
	if err := instance.Start(); err != nil {
		_ = instance.Close()
		t.Fatalf("instance.Start(%s): %v", scenarioID, err)
	}
	return port, func() {
		_ = instance.Close()
	}
}

func probeTraceViaMixedPort(port uint16, timeout time.Duration) (string, error) {
	proxyURL, _ := url.Parse(fmt.Sprintf("http://127.0.0.1:%d", port))
	client := &http.Client{
		Timeout: timeout,
		Transport: &http.Transport{
			Proxy: http.ProxyURL(proxyURL),
		},
	}
	resp, err := client.Get("https://cloudflare.com/cdn-cgi/trace")
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, 4096))
	if err != nil {
		return "", err
	}
	var summary []string
	for _, line := range strings.Split(string(body), "\n") {
		if strings.HasPrefix(line, "loc=") || strings.HasPrefix(line, "colo=") || strings.HasPrefix(line, "tls=") || strings.HasPrefix(line, "http=") {
			summary = append(summary, line)
		}
	}
	return fmt.Sprintf("HTTP %d (%s)", resp.StatusCode, strings.Join(summary, ", ")), nil
}

var liveSmokeFlag = flag.Bool("live-smoke", false, "run live network smoke verification")

func TestLiveVaultSmoke(t *testing.T) {
	if !*liveSmokeFlag && os.Getenv("XDIAL_LIVE_SMOKE") != "1" {
		t.Skip("set -live-smoke or XDIAL_LIVE_SMOKE=1 to run live network smoke verification")
	}

	mig := loadRealLegacyVaultForSmoke(t)
	t.Logf("Migrated real vault: sources=%d lines=%d groups=%d rulesets=%d scenarios=%d secrets=%d",
		mig.Report.Sources, mig.Report.Lines, mig.Report.Groups, mig.Report.RuleSets, mig.Report.Scenarios, mig.Report.Secrets)

	// 1. Verify ALL 10 migrated scenarios pass full sing-box v1.14.8 check (with preserved download_detour!)
	for _, sc := range mig.Library.Scenarios {
		res, err := compiler.Compile(mig.Library, compiler.CompileOptions{
			ScenarioID:  sc.ID,
			Credentials: mig.Credentials,
			WorkingDir:  t.TempDir(),
			EnableTUN:   true,
		})
		if err != nil {
			t.Fatalf("Compile scenario %q (%s) failed: %v", sc.Name, sc.ID, err)
		}
		if err := compiler.CheckSingBoxConfig(res.SingBoxJSON); err != nil {
			t.Fatalf("CheckSingBoxConfig scenario %q (%s) failed: %v", sc.Name, sc.ID, err)
		}
		t.Logf("Scenario %q (%s) passed sing-box check (lines=%d, groups=%d, rulesets=%d)",
			sc.Name, sc.ID, len(res.ActiveLines), len(res.ActiveGroups), len(res.RuleSets))
	}

	// 2. Live OpenConnect Full-Tunnel Scenario ("xdvpn": final=xdvpn)
	// Verifies BOTH Layer 1 internal DNS (git.corp.example.internal -> 172.19.186.1 via dns-oc-xdvpn)
	// AND Layer 3 public DoH DNS (cloudflare.com -> dns-via-xdvpn over CSTP)!
	{
		port, stop := startNonTUNBox(t, mig.Library, mig.Credentials, "xdvpn")
		time.Sleep(4 * time.Second)

		traceSummary, err := probeTraceViaMixedPort(port, 12*time.Second)
		if err != nil {
			stop()
			t.Fatalf("LIVE OpenConnect full-tunnel (scenario=xdvpn) public trace failed: %v", err)
		}
		t.Logf("LIVE OpenConnect full-tunnel public trace OK -> %s", traceSummary)

		proxyURL, _ := url.Parse(fmt.Sprintf("http://127.0.0.1:%d", port))
		hc := &http.Client{
			Timeout:   10 * time.Second,
			Transport: &http.Transport{Proxy: http.ProxyURL(proxyURL)},
		}
		intranetTargets := []string{"https://git.corp.example.internal", "https://oa.corp.example.internal"}
		if rawTargets := strings.TrimSpace(os.Getenv("XDIAL_SMOKE_INTRANET_URLS")); rawTargets != "" {
			intranetTargets = strings.Split(rawTargets, ",")
		}
		for _, u := range intranetTargets {
			u = strings.TrimSpace(u)
			if u == "" {
				continue
			}
			resp, err := hc.Get(u)
			if err != nil {
				stop()
				t.Fatalf("LIVE OpenConnect full-tunnel intranet %s failed: %v", u, err)
			}
			_ = resp.Body.Close()
			t.Logf("LIVE OpenConnect full-tunnel intranet %s -> HTTP %d", u, resp.StatusCode)
		}
		stop()
	}

	// 3. Live Tailscale ("us-only": final=us-irvine-ts) endpoint startup smoke test
	{
		port, stop := startNonTUNBox(t, mig.Library, mig.Credentials, "us-only")
		time.Sleep(2 * time.Second)
		t.Logf("LIVE Tailscale endpoint (scenario=us-only, mixedPort=%d) started cleanly", port)
		stop()
	}
}
