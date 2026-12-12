package compiler

import (
	"bufio"
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"io"
	"math/big"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/kafeifei/xdial/core/model"
	"github.com/sagernet/sing-box"
	"github.com/sagernet/sing-box/common/srs"
	"github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/option"
	sjson "github.com/sagernet/sing/common/json"
)

func TestCompileDefaultDirectScenario(t *testing.T) {
	lib := model.DefaultLibrary()
	lib.Settings.LocalMixedPort = 7890
	lib.Settings.IPv6Mode = "ipv4_only"

	res, err := Compile(lib, CompileOptions{
		EnableTUN:        true,
		IncludeLocalPort: true,
	})
	if err != nil {
		t.Fatalf("Compile failed: %v", err)
	}
	if err := CheckSingBoxConfig(res.SingBoxJSON); err != nil {
		t.Fatalf("CheckSingBoxConfig failed: %v\n%s", err, string(res.SingBoxJSON))
	}

	inbounds := mustSliceMap(t, res.Config["inbounds"])
	if len(inbounds) != 2 {
		t.Fatalf("expected 2 inbounds, got %d", len(inbounds))
	}
	if inbounds[0]["type"] != "tun" || inbounds[0]["stack"] != "mixed" {
		t.Fatalf("unexpected tun inbound: %#v", inbounds[0])
	}
	tunAddrs := inbounds[0]["address"].([]string)
	if len(tunAddrs) != 1 || tunAddrs[0] != "198.18.0.1/30" {
		t.Fatalf("expected ipv4_only tun address 198.18.0.1/30, got %#v", tunAddrs)
	}
	if _, hasMTU := inbounds[0]["mtu"]; hasMTU {
		t.Fatalf("tun inbound should omit hardcoded mtu so sing-box selects 4064 under NE: %#v", inbounds[0])
	}
	if inbounds[1]["type"] != "mixed" || inbounds[1]["listen"] != "127.0.0.1" {
		t.Fatalf("unexpected mixed inbound: %#v", inbounds[1])
	}

	dnsCfg := res.Config["dns"].(map[string]any)
	if dnsCfg["final"] != "dns-direct" || dnsCfg["strategy"] != "ipv4_only" {
		t.Fatalf("unexpected dns config: %#v", dnsCfg)
	}
	routeCfg := res.Config["route"].(map[string]any)
	if routeCfg["final"] != "direct" {
		t.Fatalf("unexpected route final: %v", routeCfg["final"])
	}
}

func TestCompileGlobalProxyGroupsAndProtocols(t *testing.T) {
	lib := &model.Library{
		SchemaVersion: model.CurrentSchemaVersion,
		Sources: []model.Source{
			{ID: "sub-1", Name: "Airport", Kind: model.SourceSubscription},
		},
		Lines: []model.Line{
			{
				ID:         "vless-reality",
				Name:       "VLESS Reality",
				SourceID:   "sub-1",
				Type:       model.LineTypeVLESS,
				Server:     "reality.example.com",
				ServerPort: 443,
				UUID:       "11111111-2222-3333-4444-555555555555",
				Flow:       "xtls-rprx-vision",
				TLS: &model.TLSOptions{
					Enabled:         true,
					ServerName:      "www.microsoft.com",
					UTLSFingerprint: "chrome",
					Reality: &model.RealityOptions{
						Enabled:   true,
						PublicKey: "o3mV0V6R8zK9X1Y2Z3A4B5C6D7E8F9G0H1I2J3K4L5M",
						ShortID:   "abcd1234",
					},
				},
			},
			{
				ID:              "hy2-1",
				Name:            "Hysteria2",
				SourceID:        "sub-1",
				Type:            model.LineTypeHysteria2,
				Server:          "hy2.example.com",
				ServerPort:      8443,
				CredentialRef:   "cred-hy2",
				UpMbps:          50,
				DownMbps:        200,
				ObfsType:        "salamander",
				ObfsPasswordRef: "cred-hy2-obfs",
				TLS: &model.TLSOptions{
					Enabled:    true,
					ServerName: "hy2.example.com",
					ALPN:       []string{"h3"},
				},
			},
			{
				ID:            "ss-1",
				Name:          "Shadowsocks",
				SourceID:      "sub-1",
				Type:          model.LineTypeShadowsocks,
				Server:        "ss.example.com",
				ServerPort:    8388,
				Method:        "aes-256-gcm",
				CredentialRef: "cred-ss",
				UDPOverTCP:    true,
			},
			{
				ID:         "vmess-ws",
				Name:       "VMess WS TLS",
				SourceID:   "sub-1",
				Type:       model.LineTypeVMess,
				Server:     "vmess.example.com",
				ServerPort: 443,
				UUID:       "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
				Security:   "auto",
				TLS: &model.TLSOptions{
					Enabled:    true,
					ServerName: "vmess.example.com",
				},
				Transport: &model.TransportOptions{
					Type:                "ws",
					Path:                "/ws",
					Host:                []string{"cdn.example.com"},
					MaxEarlyData:        2048,
					EarlyDataHeaderName: "Sec-WebSocket-Protocol",
				},
				Multiplex: &model.MultiplexOptions{
					Enabled:        true,
					Protocol:       "h2mux",
					MaxConnections: 4,
					Padding:        true,
				},
			},
			{
				ID:            "trojan-grpc",
				Name:          "Trojan gRPC",
				Type:          model.LineTypeTrojan,
				Server:        "trojan.example.com",
				ServerPort:    443,
				CredentialRef: "cred-trojan",
				TLS:           &model.TLSOptions{Enabled: true, ServerName: "trojan.example.com"},
				Transport:     &model.TransportOptions{Type: "grpc", ServiceName: "tun"},
			},
			{
				ID:                "tuic-1",
				Name:              "TUIC",
				Type:              model.LineTypeTUIC,
				Server:            "tuic.example.com",
				ServerPort:        443,
				UUID:              "11111111-2222-3333-4444-555555555555",
				CredentialRef:     "cred-tuic",
				CongestionControl: "bbr",
				UDPRelayMode:      "quic",
				ZeroRTTHandshake:  true,
				TLS:               &model.TLSOptions{Enabled: true, ALPN: []string{"h3"}},
			},
			{
				ID:            "anytls-1",
				Name:          "AnyTLS",
				Type:          model.LineTypeAnyTLS,
				Server:        "anytls.example.com",
				ServerPort:    443,
				CredentialRef: "cred-anytls",
				TLS:           &model.TLSOptions{Enabled: true, ServerName: "anytls.example.com"},
			},
			{
				ID:            "unused-socks",
				Name:          "Unused",
				Type:          model.LineTypeSOCKS,
				Server:        "unused.example.com",
				ServerPort:    1080,
				CredentialRef: "missing-unused", // must NOT fail because unreachable
			},
		},
		Groups: []model.LineGroup{
			{
				ID:             "auto-best",
				Name:           "自动测速",
				Mode:           model.GroupModeURLTest,
				FollowSourceID: "sub-1",
				TestURL:        "https://www.gstatic.com/generate_204",
				Interval:       "3m",
				ToleranceMS:    50,
			},
			{
				ID:       "proxy-select",
				Name:     "手动选线",
				Mode:     model.GroupModeSelector,
				Members:  []string{"auto-best", "trojan-grpc", "tuic-1", "anytls-1"},
				Selected: "auto-best",
			},
			{
				ID:      "unused-group",
				Name:    "Unused Group",
				Mode:    model.GroupModeSelector,
				Members: []string{"unused-socks"},
			},
		},
		RuleSets: []model.RuleSet{
			{ID: "rs-cn", Name: "Direct CN", Kind: model.RuleSetInline, DomainSuffixes: []string{"cn"}},
			{ID: "rs-unused", Name: "Unused", Kind: model.RuleSetInline, Domains: []string{"unused.invalid"}},
		},
		Scenarios: []model.Scenario{
			{
				ID:   "global",
				Name: "全局代理",
				Rules: []model.ScenarioRule{
					{RuleSetID: "rs-cn", LineID: model.LineDirect},
				},
				FinalLineID: "proxy-select",
			},
		},
		Settings: model.Settings{
			ActiveScenarioID: "global",
			IPv6Mode:         "prefer_ipv4",
			RemoteDNSServer:  "dns.google",
			RemoteDNSPath:    "/dns-query",
		},
	}

	creds := model.Credentials{
		"cred-hy2":      "hy2-pass",
		"cred-hy2-obfs": "obfs-pass",
		"cred-ss":       "ss-pass",
		"cred-trojan":   "trojan-pass",
		"cred-tuic":     "tuic-pass",
		"cred-anytls":   "anytls-pass",
	}

	res, err := Compile(lib, CompileOptions{
		ScenarioID:  "global",
		Credentials: creds,
		EnableTUN:   true,
	})
	if err != nil {
		t.Fatalf("Compile failed: %v", err)
	}
	if err := CheckSingBoxConfig(res.SingBoxJSON); err != nil {
		t.Fatalf("CheckSingBoxConfig failed: %v\n%s", err, string(res.SingBoxJSON))
	}

	if slices.Contains(res.ActiveLines, "unused-socks") {
		t.Fatalf("unused-socks leaked into ActiveLines: %v", res.ActiveLines)
	}
	if slices.Contains(res.ActiveGroups, "unused-group") {
		t.Fatalf("unused-group leaked into ActiveGroups: %v", res.ActiveGroups)
	}
	if slices.Contains(res.RuleSets, "rs-unused") {
		t.Fatalf("rs-unused leaked into RuleSets: %v", res.RuleSets)
	}

	// Verify RemoteDNSServer as domain gets domain_resolver: dns-direct
	dnsCfg := res.Config["dns"].(map[string]any)
	if dnsCfg["final"] != "dns-via-proxy-select" {
		t.Fatalf("expected dns.final=dns-via-proxy-select, got %v", dnsCfg["final"])
	}
	servers := mustSliceMap(t, dnsCfg["servers"])
	var foundDoH map[string]any
	for _, s := range servers {
		if s["tag"] == "dns-via-proxy-select" {
			foundDoH = s
		}
	}
	if foundDoH == nil || foundDoH["domain_resolver"] != "dns-bootstrap" || foundDoH["detour"] != "proxy-select" {
		t.Fatalf("expected dns-via-proxy-select with domain_resolver=dns-bootstrap, got %#v", foundDoH)
	}

	// Missing credential in Credentials map must error cleanly.
	delete(creds, "cred-trojan")
	if _, err := Compile(lib, CompileOptions{ScenarioID: "global", Credentials: creds}); err == nil {
		t.Fatal("expected error for missing credential, got nil")
	}
}

func TestCompileEnterpriseHybridAndPureIPRuleSet(t *testing.T) {
	wgKey := base64.StdEncoding.EncodeToString(make([]byte, 32))
	wgPeerPub := base64.StdEncoding.EncodeToString(make([]byte, 32))
	wgPSK := base64.StdEncoding.EncodeToString(make([]byte, 32))
	workDir := t.TempDir()

	lib := &model.Library{
		SchemaVersion: model.CurrentSchemaVersion,
		Lines: []model.Line{
			{
				ID:            "oc-corp",
				Name:          "Corp VPN",
				Type:          model.LineTypeOpenConnect,
				Server:        "vpn.corp.example.com",
				ServerPort:    8443,
				Username:      "alice",
				CredentialRef: "cred-oc-pass",
				OpenConnect: &model.OpenConnectOptions{
					Flavor:            "anyconnect",
					AuthGroup:         "engineering",
					TOTPCredentialRef: "cred-oc-totp",
					Domains:           []string{"corp.internal", "corp.example.com"},
				},
			},
			{
				ID:   "ts-home",
				Name: "Tailnet",
				Type: model.LineTypeTailscale,
				Tailscale: &model.TailscaleOptions{
					Hostname:         "macbook",
					AcceptRoutes:     true,
					ExitNode:         "exit-tokyo",
					ExitNodeAllowLAN: true,
					AuthKeyRef:       "cred-ts-auth",
					Domains:          []string{"home.arpa"},
				},
			},
			{
				ID:   "wg-edge",
				Name: "WG Edge",
				Type: model.LineTypeWireGuard,
				WireGuard: &model.WireGuardOptions{
					LocalAddress:  []string{"10.8.0.2/32"},
					PrivateKeyRef: "cred-wg-priv",
					MTU:           1420,
					Peers: []model.WireGuardPeer{
						{
							Server:              "wg.example.com",
							ServerPort:          51820,
							PublicKey:           wgPeerPub,
							PreSharedKeyRef:     "cred-wg-psk",
							AllowedIPs:          []string{"0.0.0.0/0"},
							PersistentKeepalive: 25,
						},
					},
				},
			},
			{
				ID:            "hk-ss",
				Name:          "HK SS",
				Type:          model.LineTypeShadowsocks,
				Server:        "hk.example.com",
				ServerPort:    8388,
				Method:        "aes-256-gcm",
				CredentialRef: "cred-hk-ss",
			},
		},
		RuleSets: []model.RuleSet{
			{
				ID:             "rs-ads",
				Name:           "Ads",
				Kind:           model.RuleSetInline,
				DomainSuffixes: []string{"doubleclick.net"},
			},
			{
				ID:      "rs-pure-ip",
				Name:    "LAN Pure IP",
				Kind:    model.RuleSetInline,
				IPCIDRs: []string{"10.0.0.0/8", "192.168.0.0/16"},
			},
			{
				ID:             "rs-ai",
				Name:           "AI",
				Kind:           model.RuleSetInline,
				DomainSuffixes: []string{"anthropic.com", "claude.ai"},
			},
			{
				ID:             "rs-remote-cn",
				Name:           "Remote CN",
				Kind:           model.RuleSetRemote,
				URL:            "https://example.com/geosite-cn.srs",
				Format:         "binary",
				DownloadDetour: "hk-ss",
			},
		},
		Scenarios: []model.Scenario{
			{
				ID:   "hybrid",
				Name: "企业混合办公",
				Rules: []model.ScenarioRule{
					{RuleSetID: "rs-ads", LineID: model.LineBlock},
					{RuleSetID: "rs-pure-ip", LineID: model.LineDirect},
					{RuleSetID: "rs-ai", LineID: "wg-edge"},
					{RuleSetID: "rs-remote-cn", LineID: model.LineDirect},
				},
				FinalLineID: "hk-ss",
			},
			{
				ID:          "oc-full",
				Name:        "AnyConnect 全隧道",
				FinalLineID: "oc-corp",
			},
			{
				ID:          "ts-exit",
				Name:        "Tailscale ExitNode",
				FinalLineID: "ts-home",
			},
			{
				ID:   "lockdown",
				Name: "全部阻断",
				Rules: []model.ScenarioRule{
					{RuleSetID: "rs-ads", LineID: model.LineBlock},
				},
				FinalLineID: model.LineBlock,
			},
		},
	}

	creds := model.Credentials{
		"cred-oc-pass": "oc-pass",
		"cred-oc-totp": "JBSWY3DPEHPK3PXP",
		"cred-ts-auth": "tskey-auth-1234",
		"cred-wg-priv": wgKey,
		"cred-wg-psk":  wgPSK,
		"cred-hk-ss":   "hk-pass",
	}

	res, err := Compile(lib, CompileOptions{
		ScenarioID:  "hybrid",
		Credentials: creds,
		WorkingDir:  workDir,
		EnableTUN:   true,
	})
	if err != nil {
		t.Fatalf("Compile hybrid failed: %v", err)
	}
	if err := CheckSingBoxConfig(res.SingBoxJSON); err != nil {
		t.Fatalf("CheckSingBoxConfig hybrid failed: %v\n%s", err, string(res.SingBoxJSON))
	}

	// Ensure oc-corp and ts-home are NOT in active lines because hybrid only references direct, wg-edge, hk-ss.
	if slices.Contains(res.ActiveLines, "oc-corp") || slices.Contains(res.ActiveLines, "ts-home") {
		t.Fatalf("unreferenced endpoints leaked into hybrid scenario: %v", res.ActiveLines)
	}

	// Verify pure-IP rule_set is NOT emitted in dns.rules, while rs-ads & rs-ai ARE emitted.
	dnsCfg := res.Config["dns"].(map[string]any)
	dnsRules := mustSliceMap(t, dnsCfg["rules"])
	for _, dr := range dnsRules {
		if rsList, ok := dr["rule_set"].([]string); ok && slices.Contains(rsList, "rs-pure-ip") {
			t.Fatalf("pure-IP rule_set must NOT appear in dns.rules: %#v", dr)
		}
	}
	if dnsCfg["final"] != "dns-via-hk-ss" {
		t.Fatalf("expected dns.final=dns-via-hk-ss (no physical leak), got %v", dnsCfg["final"])
	}

	// Add explicit rules referencing oc-corp and ts-home to test Layer 1 + endpoints.
	lib.Scenarios[0].Rules = append([]model.ScenarioRule{
		{RuleSetID: "rs-ai", LineID: "oc-corp"},
	}, lib.Scenarios[0].Rules...)
	lib.Scenarios[0].Rules = append(lib.Scenarios[0].Rules, model.ScenarioRule{
		RuleSetID: "rs-ads", LineID: "ts-home",
	})
	resWithEndpoints, err := Compile(lib, CompileOptions{
		ScenarioID:  "hybrid",
		Credentials: creds,
		WorkingDir:  workDir,
		EnableTUN:   true,
	})
	if err != nil {
		t.Fatalf("Compile hybrid with endpoints failed: %v", err)
	}
	if err := CheckSingBoxConfig(resWithEndpoints.SingBoxJSON); err != nil {
		t.Fatalf("CheckSingBoxConfig hybrid with endpoints failed: %v\n%s", err, string(resWithEndpoints.SingBoxJSON))
	}
	endpoints := mustSliceMap(t, resWithEndpoints.Config["endpoints"])
	if len(endpoints) != 3 {
		t.Fatalf("expected 3 endpoints (oc, ts, wg), got %d", len(endpoints))
	}
	for _, ep := range endpoints {
		switch ep["tag"] {
		case "oc-corp":
			if ep["server"] != "vpn.corp.example.com:8443" || ep["flavor"] != "anyconnect" {
				t.Fatalf("unexpected openconnect endpoint: %#v", ep)
			}
		case "ts-home":
			wantDir := filepath.Join(workDir, "tailscale", "ts-home")
			if ep["state_directory"] != wantDir {
				t.Fatalf("expected tailscale state_directory=%q, got %v", wantDir, ep["state_directory"])
			}
		case "wg-edge":
			if ep["private_key"] != wgKey {
				t.Fatalf("missing wireguard private_key")
			}
		}
	}

	// Check oc-full, ts-exit, lockdown scenarios all pass CheckSingBoxConfig.
	for _, scID := range []string{"oc-full", "ts-exit", "lockdown"} {
		r, err := Compile(lib, CompileOptions{
			ScenarioID:  scID,
			Credentials: creds,
			WorkingDir:  workDir,
			EnableTUN:   true,
		})
		if err != nil {
			t.Fatalf("Compile %s failed: %v", scID, err)
		}
		if err := CheckSingBoxConfig(r.SingBoxJSON); err != nil {
			t.Fatalf("CheckSingBoxConfig %s failed: %v\n%s", scID, err, string(r.SingBoxJSON))
		}
		if scID == "oc-full" {
			ocDNS := r.Config["dns"].(map[string]any)
			if ocDNS["final"] != "dns-via-oc-corp" {
				t.Fatalf("expected oc-full dns.final=dns-via-oc-corp, got %v", ocDNS["final"])
			}
		}
	}
}

func TestCheckSingBoxConfigRejectsUnknownFields(t *testing.T) {
	bad := []byte(`{"unknown_top_field": 123, "outbounds": [{"type": "direct", "tag": "direct"}]}`)
	if err := CheckSingBoxConfig(bad); err == nil {
		t.Fatal("expected CheckSingBoxConfig to reject unknown field, got nil")
	}
}

func TestExplainThreeLayersAndTargets(t *testing.T) {
	lib := &model.Library{
		SchemaVersion: model.CurrentSchemaVersion,
		Lines: []model.Line{
			{
				ID:     "oc-corp",
				Name:   "Corp",
				Type:   model.LineTypeOpenConnect,
				Server: "vpn.corp.example.com",
				OpenConnect: &model.OpenConnectOptions{
					Domains: []string{"corp.internal"},
				},
			},
			{
				ID:   "ts-home",
				Name: "Tailnet",
				Type: model.LineTypeTailscale,
				Tailscale: &model.TailscaleOptions{
					Domains: []string{"home.arpa"},
				},
			},
			{
				ID:         "hk-proxy",
				Name:       "HK",
				Type:       model.LineTypeSOCKS,
				Server:     "127.0.0.1",
				ServerPort: 1080,
			},
		},
		RuleSets: []model.RuleSet{
			{ID: "rs-ads", Name: "Ads", Kind: model.RuleSetInline, DomainKeywords: []string{"adservice"}},
			{ID: "rs-remote", Name: "Remote", Kind: model.RuleSetRemote, URL: "https://example.com/list.srs"},
			{ID: "rs-ai", Name: "AI", Kind: model.RuleSetInline, DomainSuffixes: []string{"claude.ai"}},
			{ID: "rs-lan", Name: "LAN", Kind: model.RuleSetInline, IPCIDRs: []string{"10.0.0.0/8"}},
			{ID: "rs-ssh", Name: "SSH", Kind: model.RuleSetInline, Ports: []uint16{22}, PortRanges: []string{"2200:2299"}},
		},
		Scenarios: []model.Scenario{
			{
				ID:   "work",
				Name: "Work",
				Rules: []model.ScenarioRule{
					{RuleSetID: "rs-ads", LineID: model.LineBlock},
					{RuleSetID: "rs-remote", LineID: model.LineDirect},
					{RuleSetID: "rs-ai", LineID: "hk-proxy"},
					{RuleSetID: "rs-lan", LineID: model.LineDirect},
					{RuleSetID: "rs-ssh", LineID: model.LineDirect},
					{RuleSetID: "rs-ads", LineID: "oc-corp"}, // reaches oc-corp in closure
					{RuleSetID: "rs-ads", LineID: "ts-home"}, // reaches ts-home in closure
				},
				FinalLineID: "hk-proxy",
			},
		},
	}

	// 1. Layer 1 Tailscale
	r1, err := Explain(lib, "work", "nas.tail123.ts.net")
	if err != nil {
		t.Fatalf("Explain ts.net failed: %v", err)
	}
	if r1.SelectedLineID != "ts-home" || r1.DNSServerTag != "dns-ts-ts-home" || r1.MatchedRuleIndex != -1 {
		t.Fatalf("unexpected Layer 1 Tailscale explain: %+v", r1)
	}

	// 2. Layer 1 OpenConnect
	r2, err := Explain(lib, "work", "https://git.corp.internal/repo")
	if err != nil {
		t.Fatalf("Explain corp.internal failed: %v", err)
	}
	if r2.SelectedLineID != "oc-corp" || r2.DNSServerTag != "dns-oc-oc-corp" || r2.ParsedPort != 443 {
		t.Fatalf("unexpected Layer 1 OpenConnect explain: %+v", r2)
	}

	// 3. Layer 2 block
	r3, err := Explain(lib, "work", "adservice.google.com")
	if err != nil {
		t.Fatalf("Explain adservice failed: %v", err)
	}
	if r3.SelectedLineID != model.LineBlock || r3.DNSServerTag != "reject" || r3.MatchedRuleIndex != 0 {
		t.Fatalf("unexpected Layer 2 block explain: %+v", r3)
	}

	// 4. Layer 2 after remote rule-set records CandidateRemoteRuleSets
	r4, err := Explain(lib, "work", "https://claude.ai/chats")
	if err != nil {
		t.Fatalf("Explain claude.ai failed: %v", err)
	}
	if r4.SelectedLineID != "hk-proxy" || r4.DNSServerTag != "dns-via-hk-proxy" || r4.MatchedRuleIndex != 2 {
		t.Fatalf("unexpected Layer 2 claude.ai explain: %+v", r4)
	}
	if !slices.Equal(r4.CandidateRemoteRuleSets, []string{"rs-remote"}) {
		t.Fatalf("expected candidate remote rule_sets [rs-remote], got %v", r4.CandidateRemoteRuleSets)
	}

	// 5. Pure IP match
	r5, err := Explain(lib, "work", "10.20.30.40:8080")
	if err != nil {
		t.Fatalf("Explain IP failed: %v", err)
	}
	if r5.ParsedIP != "10.20.30.40" || r5.ParsedPort != 8080 || r5.SelectedLineID != model.LineDirect || r5.MatchedRuleIndex != 3 {
		t.Fatalf("unexpected IP explain: %+v", r5)
	}

	// 6. Port range match
	r6, err := Explain(lib, "work", "example.org:2222")
	if err != nil {
		t.Fatalf("Explain port range failed: %v", err)
	}
	if r6.SelectedLineID != model.LineDirect || r6.MatchedRuleIndex != 4 {
		t.Fatalf("unexpected port range explain: %+v", r6)
	}

	// 7. Layer 3 final fallback
	r7, err := Explain(lib, "work", "unknown.example.org")
	if err != nil {
		t.Fatalf("Explain final failed: %v", err)
	}
	if r7.MatchedRuleIndex != -1 || r7.SelectedLineID != "hk-proxy" || r7.DNSServerTag != "dns-via-hk-proxy" {
		t.Fatalf("unexpected final explain: %+v", r7)
	}
}

func TestCompileAdditionalTransportsAndExplainInvert(t *testing.T) {
	lib := &model.Library{
		SchemaVersion: model.CurrentSchemaVersion,
		Lines: []model.Line{
			{
				ID:            "ssh-jump",
				Name:          "SSH Jump",
				Type:          model.LineTypeSSH,
				Server:        "jump.example.com",
				ServerPort:    22,
				Username:      "ops",
				CredentialRef: "cred-ssh-key",
			},
			{
				ID:            "http-up",
				Name:          "HTTP Proxy",
				Type:          model.LineTypeHTTP,
				Server:        "http.example.com",
				ServerPort:    8443,
				Username:      "u",
				CredentialRef: "cred-http-pass",
				TLS:           &model.TLSOptions{Enabled: true, ServerName: "http.example.com"},
			},
			{
				ID:         "vless-upgrade",
				Name:       "VLESS HTTPUpgrade",
				Type:       model.LineTypeVLESS,
				Server:     "up.example.com",
				ServerPort: 443,
				UUID:       "11111111-2222-3333-4444-555555555555",
				TLS:        &model.TLSOptions{Enabled: true, ServerName: "up.example.com"},
				Transport: &model.TransportOptions{
					Type: "httpupgrade",
					Host: []string{"up.example.com"},
					Path: "/up",
				},
			},
		},
		RuleSets: []model.RuleSet{
			{ID: "rs-exact-regex", Name: "Exact+Regex", Kind: model.RuleSetInline, Domains: []string{"api.example.com"}, DomainRegexes: []string{`^svc-[0-9]+\.internal$`}},
			{ID: "rs-pure-ip", Name: "PureIP", Kind: model.RuleSetInline, IPCIDRs: []string{"192.168.0.0/16"}},
			{ID: "rs-cn-only", Name: "CN", Kind: model.RuleSetInline, DomainSuffixes: []string{"cn"}},
		},
		Scenarios: []model.Scenario{
			{
				ID:   "extra",
				Name: "Extra",
				Rules: []model.ScenarioRule{
					{RuleSetID: "rs-exact-regex", LineID: "ssh-jump"},
					{RuleSetID: "rs-pure-ip", LineID: model.LineDirect, Invert: true},
					{RuleSetID: "rs-cn-only", LineID: "http-up", Invert: true},
				},
				FinalLineID: "vless-upgrade",
			},
		},
	}

	privKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("GenerateKey failed: %v", err)
	}
	der, err := x509.MarshalECPrivateKey(privKey)
	if err != nil {
		t.Fatalf("MarshalECPrivateKey failed: %v", err)
	}
	pemKey := string(pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: der}))

	creds := model.Credentials{
		"cred-ssh-key":   pemKey,
		"cred-http-pass": "secret",
	}

	res, err := Compile(lib, CompileOptions{
		ScenarioID:  "extra",
		Credentials: creds,
		EnableTUN:   true,
	})
	if err != nil {
		t.Fatalf("Compile extra failed: %v", err)
	}
	if err := CheckSingBoxConfig(res.SingBoxJSON); err != nil {
		t.Fatalf("CheckSingBoxConfig extra failed: %v\n%s", err, string(res.SingBoxJSON))
	}

	// Exact + regex match
	e1, err := Explain(lib, "extra", "svc-42.internal")
	if err != nil {
		t.Fatalf("Explain regex failed: %v", err)
	}
	if e1.SelectedLineID != "ssh-jump" || e1.MatchedRuleIndex != 0 {
		t.Fatalf("expected ssh-jump for svc-42.internal, got %+v", e1)
	}

	// Domain target must NOT invert-match pure-IP rule index 1; should hit invert domain rule index 2 (http-up).
	e2, err := Explain(lib, "extra", "example.com")
	if err != nil {
		t.Fatalf("Explain invert domain failed: %v", err)
	}
	if e2.SelectedLineID != "http-up" || e2.MatchedRuleIndex != 2 {
		t.Fatalf("expected http-up via invert rule 2, got %+v", e2)
	}

	// IP target outside 192.168.0.0/16 invert-matches pure-IP rule index 1 (direct).
	e3, err := Explain(lib, "extra", "8.8.8.8")
	if err != nil {
		t.Fatalf("Explain invert IP failed: %v", err)
	}
	if e3.SelectedLineID != model.LineDirect || e3.MatchedRuleIndex != 1 {
		t.Fatalf("expected direct via invert pure-IP rule 1, got %+v", e3)
	}
}

func TestDataPlaneSmokeWithRealSingBox(t *testing.T) {
	// 1. Start a local TCP echo server on 127.0.0.1:0
	echoLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen echo: %v", err)
	}
	defer echoLn.Close()
	go func() {
		for {
			conn, err := echoLn.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				_, _ = io.Copy(c, c)
			}(conn)
		}
	}()
	echoPort := uint16(echoLn.Addr().(*net.TCPAddr).Port)

	// 2. Start an upstream sing-box socks inbound on a free port
	upstreamPort := reserveFreePort(t)
	upstreamJSON, _ := json.Marshal(map[string]any{
		"log": map[string]any{"level": "error"},
		"inbounds": []map[string]any{
			{
				"type":        "socks",
				"tag":         "upstream-socks-in",
				"listen":      "127.0.0.1",
				"listen_port": upstreamPort,
			},
		},
		"outbounds": []map[string]any{
			{"type": "direct", "tag": "direct"},
		},
		"route": map[string]any{
			"final": "direct",
		},
	})
	upstreamBox := startRealBox(t, upstreamJSON)
	defer upstreamBox.Close()

	// 3. Compile a Library using compiler.Compile targeting upstreamPort and mixed-in
	mixedPort := reserveFreePort(t)
	lib := &model.Library{
		SchemaVersion: model.CurrentSchemaVersion,
		Lines: []model.Line{
			{
				ID:         "local-socks",
				Name:       "Local Upstream SOCKS",
				Type:       model.LineTypeSOCKS,
				Server:     "127.0.0.1",
				ServerPort: upstreamPort,
			},
		},
		RuleSets: []model.RuleSet{
			{
				ID:    "rs-echo",
				Name:  "Echo Port",
				Kind:  model.RuleSetInline,
				Ports: []uint16{echoPort},
			},
		},
		Scenarios: []model.Scenario{
			{
				ID:   "smoke",
				Name: "Smoke",
				Rules: []model.ScenarioRule{
					{RuleSetID: "rs-echo", LineID: "local-socks"},
				},
				FinalLineID: model.LineDirect,
			},
		},
		Settings: model.Settings{
			LocalMixedPort: mixedPort,
		},
	}

	res, err := Compile(lib, CompileOptions{
		ScenarioID:       "smoke",
		EnableTUN:        false,
		IncludeLocalPort: true,
	})
	if err != nil {
		t.Fatalf("Compile smoke failed: %v", err)
	}
	if err := CheckSingBoxConfig(res.SingBoxJSON); err != nil {
		t.Fatalf("CheckSingBoxConfig smoke failed: %v", err)
	}

	// Remove auto_detect_interface if test environment has no default route; keep real compiled config as-is first.
	mainBox := startRealBox(t, res.SingBoxJSON)
	defer mainBox.Close()

	// 4. Send HTTP CONNECT through mixed-in to 127.0.0.1:echoPort and verify round-trip echo.
	proxyURL, _ := url.Parse("http://127.0.0.1:" + itoa(int(mixedPort)))
	conn, err := (&net.Dialer{Timeout: 3 * time.Second}).Dial("tcp", proxyURL.Host)
	if err != nil {
		t.Fatalf("dial mixed-in: %v", err)
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(5 * time.Second))

	target := net.JoinHostPort("127.0.0.1", itoa(int(echoPort)))
	req := "CONNECT " + target + " HTTP/1.1\r\nHost: " + target + "\r\n\r\n"
	if _, err := conn.Write([]byte(req)); err != nil {
		t.Fatalf("write CONNECT: %v", err)
	}
	br := bufio.NewReader(conn)
	resp, err := http.ReadResponse(br, nil)
	if err != nil {
		t.Fatalf("read CONNECT response: %v", err)
	}
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("CONNECT status = %d, want 200", resp.StatusCode)
	}

	payload := "xdial-v3-smoke-payload"
	if _, err := conn.Write([]byte(payload)); err != nil {
		t.Fatalf("write payload: %v", err)
	}
	buf := make([]byte, len(payload))
	if _, err := io.ReadFull(br, buf); err != nil {
		t.Fatalf("read echoed payload: %v", err)
	}
	if string(buf) != payload {
		t.Fatalf("echo mismatch: got %q, want %q", string(buf), payload)
	}
}

func TestCompiledAnyTLSLoopbackDataplane(t *testing.T) {
	echoLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("echo listen: %v", err)
	}
	defer echoLn.Close()
	echoPort := uint16(echoLn.Addr().(*net.TCPAddr).Port)
	go func() {
		for {
			c, acceptErr := echoLn.Accept()
			if acceptErr != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				_, _ = io.Copy(conn, conn)
			}(c)
		}
	}()

	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(1),
		Subject:      pkix.Name{CommonName: "v1-dy.ixigua.com"},
		DNSNames:     []string{"v1-dy.ixigua.com"},
		IPAddresses:  []net.IP{net.ParseIP("127.0.0.1")},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature | x509.KeyUsageKeyEncipherment,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	certDER, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &priv.PublicKey, priv)
	if err != nil {
		t.Fatal(err)
	}
	keyDER, err := x509.MarshalECPrivateKey(priv)
	if err != nil {
		t.Fatal(err)
	}
	certPEM := string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: certDER}))
	keyPEM := string(pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyDER}))

	anytlsPort := reserveFreePort(t)
	upstreamCfg := map[string]any{
		"log": map[string]any{"level": "error"},
		"inbounds": []map[string]any{
			{
				"type":        "anytls",
				"tag":         "anytls-in",
				"listen":      "127.0.0.1",
				"listen_port": anytlsPort,
				"users": []map[string]any{
					{"name": "u1", "password": "anytls-test-password"},
				},
				"tls": map[string]any{
					"enabled":     true,
					"server_name": "v1-dy.ixigua.com",
					"alpn":        []string{"h2", "http/1.1"},
					"certificate": []string{certPEM},
					"key":         []string{keyPEM},
				},
			},
		},
		"outbounds": []map[string]any{
			{"type": "direct", "tag": "direct"},
		},
	}
	upstreamJSON, _ := json.Marshal(upstreamCfg)
	upstreamBox := startRealBox(t, upstreamJSON)
	defer upstreamBox.Close()

	mixedPort := reserveFreePort(t)
	lib := &model.Library{
		SchemaVersion: model.CurrentSchemaVersion,
		Lines: []model.Line{
			{
				ID:            "anytls-node",
				Name:          "AnyTLS Node",
				Type:          model.LineTypeAnyTLS,
				Server:        "127.0.0.1",
				ServerPort:    anytlsPort,
				CredentialRef: "cred:anytls-node",
				TLS: &model.TLSOptions{
					Enabled:         true,
					ServerName:      "v1-dy.ixigua.com",
					Insecure:        true,
					ALPN:            []string{"h2"},
					UTLSFingerprint: "chrome",
				},
				Extra: map[string]any{
					"idle_session_check_interval": "30s",
					"idle_session_timeout":        "30s",
				},
			},
		},
		RuleSets: []model.RuleSet{
			{
				ID:      "rs-echo",
				Name:    "Echo",
				Kind:    model.RuleSetInline,
				IPCIDRs: []string{"127.0.0.1/32"},
				Ports:   []uint16{echoPort},
			},
		},
		Scenarios: []model.Scenario{
			{
				ID:   "anytls-smoke",
				Name: "AnyTLS Smoke",
				Rules: []model.ScenarioRule{
					{RuleSetID: "rs-echo", LineID: "anytls-node"},
				},
				FinalLineID: model.LineDirect,
			},
		},
		Settings: model.Settings{LocalMixedPort: mixedPort},
	}

	res, err := Compile(lib, CompileOptions{
		ScenarioID:       "anytls-smoke",
		Credentials:      model.Credentials{"cred:anytls-node": "anytls-test-password"},
		EnableTUN:        false,
		IncludeLocalPort: true,
	})
	if err != nil {
		t.Fatalf("Compile AnyTLS failed: %v", err)
	}
	clientBox := startRealBox(t, res.SingBoxJSON)
	defer clientBox.Close()

	conn, err := (&net.Dialer{Timeout: 3 * time.Second}).Dial("tcp", net.JoinHostPort("127.0.0.1", itoa(int(mixedPort))))
	if err != nil {
		t.Fatalf("dial mixed-in: %v", err)
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(5 * time.Second))

	target := net.JoinHostPort("127.0.0.1", itoa(int(echoPort)))
	if _, err := conn.Write([]byte("CONNECT " + target + " HTTP/1.1\r\nHost: " + target + "\r\n\r\n")); err != nil {
		t.Fatal(err)
	}
	br := bufio.NewReader(conn)
	resp, err := http.ReadResponse(br, nil)
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("CONNECT failed: resp=%v err=%v", resp, err)
	}
	want := "xdial-anytls-roundtrip-ok"
	if _, err := conn.Write([]byte(want)); err != nil {
		t.Fatal(err)
	}
	got := make([]byte, len(want))
	if _, err := io.ReadFull(br, got); err != nil {
		t.Fatal(err)
	}
	if string(got) != want {
		t.Fatalf("AnyTLS echo mismatch: got %q, want %q", string(got), want)
	}
}

func startRealBox(t *testing.T, rawJSON []byte) *box.Box {
	t.Helper()
	ctx := newCheckBaseContext()
	options, err := sjson.UnmarshalExtendedContext[option.Options](ctx, rawJSON)
	if err != nil {
		t.Fatalf("decode box options: %v\n%s", err, string(rawJSON))
	}
	instance, err := box.New(box.Options{
		Context: ctx,
		Options: options,
	})
	if err != nil {
		t.Fatalf("box.New: %v", err)
	}
	if err := instance.Start(); err != nil {
		_ = instance.Close()
		t.Fatalf("box.Start: %v", err)
	}
	return instance
}

func reserveFreePort(t *testing.T) uint16 {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("reserveFreePort: %v", err)
	}
	port := uint16(ln.Addr().(*net.TCPAddr).Port)
	_ = ln.Close()
	return port
}

func itoa(n int) string {
	if n == 0 {
		return "0"
	}
	var digits [20]byte
	i := len(digits)
	for n > 0 {
		i--
		digits[i] = byte('0' + n%10)
		n /= 10
	}
	return string(digits[i:])
}

func mustSliceMap(t *testing.T, v any) []map[string]any {
	t.Helper()
	s, ok := v.([]map[string]any)
	if ok {
		return s
	}
	t.Fatalf("expected []map[string]any, got %T", v)
	return nil
}

func TestMixedDomainIPRuleSetDoesNotPolluteDNSRulesAndAutoIPv6(t *testing.T) {
	lib := &model.Library{
		SchemaVersion: model.CurrentSchemaVersion,
		Lines: []model.Line{
			{
				ID:            "xdvpn",
				Name:          "XDVPN",
				Type:          model.LineTypeOpenConnect,
				Server:        "vpn.example.com",
				ServerPort:    8443,
				Username:      "alice",
				CredentialRef: "cred:xdvpn",
			},
			{
				ID:         "proxy-us",
				Name:       "US Proxy",
				Type:       model.LineTypeSOCKS,
				Server:     "127.0.0.1",
				ServerPort: 1080,
			},
		},
		RuleSets: []model.RuleSet{
			{
				ID:             "intranet-mixed",
				Name:           "内部域名与私网段",
				Kind:           model.RuleSetInline,
				DomainSuffixes: []string{"corp.example.internal", "cindy.com.cn"},
				IPCIDRs:        []string{"10.0.0.0/8", "172.16.0.0/12"},
			},
			{
				ID:   "remote-geoip-cn",
				Name: "GeoIP CN",
				Kind: model.RuleSetRemote,
				URL:  "https://example.com/geoip-cn.srs",
			},
			{
				ID:   "remote-geosite-proxy",
				Name: "Proxy Domains",
				Kind: model.RuleSetRemote,
				URL:  "https://example.com/geosite-proxy.srs",
			},
		},
		Scenarios: []model.Scenario{
			{
				ID:   "us",
				Name: "US",
				Rules: []model.ScenarioRule{
					{RuleSetID: "intranet-mixed", LineID: "xdvpn"},
					{RuleSetID: "remote-geoip-cn", LineID: model.LineDirect},
					{RuleSetID: "remote-geosite-proxy", LineID: "proxy-us"},
				},
				FinalLineID: model.LineDirect,
			},
		},
		Settings: model.Settings{
			ActiveScenarioID: "us",
			IPv6Mode:         "auto",
			RemoteDNSServer:  "1.1.1.1",
			RemoteDNSPath:    "/dns-query",
		},
	}
	creds := model.Credentials{"cred:xdvpn": "secret"}

	// 1. Host without global IPv6 => TUN is IPv4-only and DNS strategy is ipv4_only.
	noV6 := false
	resNoV6, err := Compile(lib, CompileOptions{
		ScenarioID:        "us",
		Credentials:       creds,
		EnableTUN:         true,
		HostHasGlobalIPv6: &noV6,
	})
	if err != nil {
		t.Fatalf("Compile (no IPv6) failed: %v", err)
	}
	if err := CheckSingBoxConfig(resNoV6.SingBoxJSON); err != nil {
		t.Fatalf("CheckSingBoxConfig (no IPv6) failed: %v\n%s", err, string(resNoV6.SingBoxJSON))
	}

	inboundsNoV6 := mustSliceMap(t, resNoV6.Config["inbounds"])
	addrsNoV6 := inboundsNoV6[0]["address"].([]string)
	if !slices.Equal(addrsNoV6, []string{"198.18.0.1/30"}) {
		t.Fatalf("expected IPv4-only TUN address when host lacks global IPv6, got %#v", addrsNoV6)
	}
	dnsNoV6 := resNoV6.Config["dns"].(map[string]any)
	if dnsNoV6["strategy"] != "ipv4_only" {
		t.Fatalf("expected ipv4_only DNS strategy when host lacks global IPv6, got %#v", dnsNoV6["strategy"])
	}

	dnsRules := mustSliceMap(t, dnsNoV6["rules"])
	// Expected DNS rules:
	// [0] preferred_by: [dns-oc-xdvpn]
	// [1] domain_suffix: [corp.example.internal, cindy.com.cn] => dns-via-xdvpn (NO rule_set reference to ip_cidr!)
	// [2] rule_set: [remote-geosite-proxy] with rule_set_ip_cidr_match_source: true (remote-geoip-cn skipped!)
	if len(dnsRules) != 3 {
		t.Fatalf("expected 3 DNS rules, got %d: %#v", len(dnsRules), dnsRules)
	}
	if _, hasRS := dnsRules[1]["rule_set"]; hasRS {
		t.Fatalf("mixed domain+IP inline ruleset must NOT emit rule_set in dns.rules: %#v", dnsRules[1])
	}
	if !slices.Equal(dnsRules[1]["domain_suffix"].([]string), []string{"corp.example.internal", "cindy.com.cn"}) {
		t.Fatalf("unexpected domain_suffix on mixed inline DNS rule: %#v", dnsRules[1])
	}
	if dnsRules[2]["rule_set_ip_cidr_match_source"] != true {
		t.Fatalf("expected rule_set_ip_cidr_match_source=true on remote DNS rule: %#v", dnsRules[2])
	}

	// 2. Host with global IPv6 => TUN includes IPv6 subnet and DNS strategy is prefer_ipv4.
	hasV6 := true
	resV6, err := Compile(lib, CompileOptions{
		ScenarioID:        "us",
		Credentials:       creds,
		EnableTUN:         true,
		HostHasGlobalIPv6: &hasV6,
	})
	if err != nil {
		t.Fatalf("Compile (with IPv6) failed: %v", err)
	}
	if err := CheckSingBoxConfig(resV6.SingBoxJSON); err != nil {
		t.Fatalf("CheckSingBoxConfig (with IPv6) failed: %v", err)
	}
	inboundsV6 := mustSliceMap(t, resV6.Config["inbounds"])
	addrsV6 := inboundsV6[0]["address"].([]string)
	if len(addrsV6) != 2 || addrsV6[1] != "fd00::1/126" {
		t.Fatalf("expected dual-stack TUN addresses when host has global IPv6, got %#v", addrsV6)
	}
	dnsV6 := resV6.Config["dns"].(map[string]any)
	if dnsV6["strategy"] != "prefer_ipv4" {
		t.Fatalf("expected prefer_ipv4 DNS strategy when host has global IPv6, got %#v", dnsV6["strategy"])
	}
}

func cloneTestLibrary(t *testing.T, lib *model.Library) *model.Library {
	t.Helper()
	raw, err := json.Marshal(lib)
	if err != nil {
		t.Fatalf("marshal library: %v", err)
	}
	var cloned model.Library
	if err := json.Unmarshal(raw, &cloned); err != nil {
		t.Fatalf("unmarshal library: %v", err)
	}
	return &cloned
}

func TestRuntimeFingerprintInvarianceAndSensitivity(t *testing.T) {
	noV6 := false
	baseLib := &model.Library{
		SchemaVersion: model.CurrentSchemaVersion,
		Sources: []model.Source{
			{ID: "src-1", Name: "Primary", Kind: model.SourceManual},
			{ID: "src-unused", Name: "Unused", Kind: model.SourceManual},
		},
		Lines: []model.Line{
			{
				ID:            "line-hk",
				Name:          "HK Node",
				SourceID:      "src-1",
				Type:          model.LineTypeTrojan,
				Server:        "hk.example.com",
				ServerPort:    443,
				CredentialRef: "cred:hk",
			},
			{
				ID:            "line-jp",
				Name:          "JP Node",
				SourceID:      "src-1",
				Type:          model.LineTypeTrojan,
				Server:        "jp.example.com",
				ServerPort:    443,
				CredentialRef: "cred:jp",
			},
			{
				ID:            "line-unused",
				Name:          "Unused Node",
				SourceID:      "src-unused",
				Type:          model.LineTypeTrojan,
				Server:        "unused.example.com",
				ServerPort:    443,
				CredentialRef: "cred:unused",
			},
		},
		Groups: []model.LineGroup{
			{
				ID:       "grp-auto",
				Name:     "Proxy Group",
				Mode:     model.GroupModeSelector,
				Members:  []string{"line-hk", "line-jp"},
				Selected: "line-hk",
			},
		},
		RuleSets: []model.RuleSet{
			{
				ID:             "rs-proxy",
				Name:           "Proxy Domains",
				Kind:           model.RuleSetInline,
				DomainSuffixes: []string{"example.org"},
			},
			{
				ID:             "rs-unused",
				Name:           "Unused Rules",
				Kind:           model.RuleSetInline,
				DomainSuffixes: []string{"unused.org"},
			},
		},
		Scenarios: []model.Scenario{
			{
				ID:          "work",
				Name:        "Work",
				Icon:        "briefcase",
				Rules:       []model.ScenarioRule{{RuleSetID: "rs-proxy", LineID: "grp-auto"}},
				FinalLineID: model.LineDirect,
			},
		},
		Settings: model.Settings{
			ActiveScenarioID: "work",
			IPv6Mode:         "auto",
			LocalMixedPort:   7890,
			RemoteDNSServer:  "1.1.1.1",
			RemoteDNSPath:    "/dns-query",
			LaunchAtLogin:    false,
		},
	}
	baseCreds := model.Credentials{
		"cred:hk":     "secret-hk",
		"cred:jp":     "secret-jp",
		"cred:unused": "secret-unused",
	}
	baseOpts := CompileOptions{
		ScenarioID:        "work",
		Credentials:       baseCreds,
		EnableTUN:         true,
		IncludeLocalPort:  true,
		HostHasGlobalIPv6: &noV6,
	}

	baseRes, err := Compile(baseLib, baseOpts)
	if err != nil {
		t.Fatalf("Compile base failed: %v", err)
	}
	if !strings.HasPrefix(baseRes.RuntimeFingerprint, RuntimeFingerprintPrefix) {
		t.Fatalf("expected fingerprint prefix %q, got %q", RuntimeFingerprintPrefix, baseRes.RuntimeFingerprint)
	}
	fpDirect, err := ComputeRuntimeFingerprint(baseLib, baseOpts)
	if err != nil {
		t.Fatalf("ComputeRuntimeFingerprint failed: %v", err)
	}
	if fpDirect != baseRes.RuntimeFingerprint {
		t.Fatalf("ComputeRuntimeFingerprint=%q != Compile().RuntimeFingerprint=%q", fpDirect, baseRes.RuntimeFingerprint)
	}

	// Cosmetic changes must keep the exact same RuntimeFingerprint.
	cosmeticLib := cloneTestLibrary(t, baseLib)
	cosmeticLib.Scenarios[0].Name = "Work Renamed"
	cosmeticLib.Scenarios[0].Icon = "globe"
	cosmeticLib.Settings.LaunchAtLogin = true
	cosmeticLib.Sources[1].Name = "Unused Updated"
	cosmeticLib.Lines[2].Server = "changed-unused.example.com"
	cosmeticLib.Lines[2].ServerPort = 8443
	cosmeticLib.RuleSets[1].DomainSuffixes = []string{"changed-unused.org"}
	cosmeticFP, err := ComputeRuntimeFingerprint(cosmeticLib, baseOpts)
	if err != nil {
		t.Fatalf("ComputeRuntimeFingerprint cosmetic failed: %v", err)
	}
	if cosmeticFP != baseRes.RuntimeFingerprint {
		t.Fatalf("cosmetic edits changed fingerprint: base=%q cosmetic=%q", baseRes.RuntimeFingerprint, cosmeticFP)
	}

	// Runtime-relevant changes must produce a different RuntimeFingerprint.
	assertChanged := func(name string, mutate func(l *model.Library, o *CompileOptions)) {
		t.Helper()
		l := cloneTestLibrary(t, baseLib)
		o := baseOpts
		o.Credentials = model.Credentials{
			"cred:hk":     "secret-hk",
			"cred:jp":     "secret-jp",
			"cred:unused": "secret-unused",
		}
		mutate(l, &o)
		fp, err := ComputeRuntimeFingerprint(l, o)
		if err != nil {
			t.Fatalf("%s: ComputeRuntimeFingerprint failed: %v", name, err)
		}
		if fp == baseRes.RuntimeFingerprint {
			t.Fatalf("%s: expected fingerprint to change, still %q", name, fp)
		}
	}

	assertChanged("active rules", func(l *model.Library, _ *CompileOptions) {
		l.Scenarios[0].Rules[0].Invert = true
	})
	assertChanged("FinalLineID", func(l *model.Library, _ *CompileOptions) {
		l.Scenarios[0].FinalLineID = "grp-auto"
	})
	assertChanged("active line server", func(l *model.Library, _ *CompileOptions) {
		l.Lines[0].Server = "hk2.example.com"
	})
	assertChanged("active line port", func(l *model.Library, _ *CompileOptions) {
		l.Lines[0].ServerPort = 8443
	})
	assertChanged("active line credential", func(_ *model.Library, o *CompileOptions) {
		o.Credentials["cred:hk"] = "rotated-secret-hk"
	})
	assertChanged("active group selected", func(l *model.Library, _ *CompileOptions) {
		l.Groups[0].Selected = "line-jp"
	})
	assertChanged("RemoteDNSServer", func(l *model.Library, _ *CompileOptions) {
		l.Settings.RemoteDNSServer = "8.8.8.8"
	})
	assertChanged("LocalMixedPort", func(l *model.Library, _ *CompileOptions) {
		l.Settings.LocalMixedPort = 7891
	})
	assertChanged("HostHasGlobalIPv6", func(_ *model.Library, o *CompileOptions) {
		hasV6 := true
		o.HostHasGlobalIPv6 = &hasV6
	})
}

func buildSRSBytes(t *testing.T, rules ...option.HeadlessRule) []byte {
	t.Helper()
	var buf bytes.Buffer
	plain := option.PlainRuleSet{Rules: rules}
	if err := srs.Write(&buf, plain, constant.RuleSetVersionCurrent); err != nil {
		t.Fatalf("srs.Write failed: %v", err)
	}
	return buf.Bytes()
}

func TestCacheRemoteRuleSetAndCompile(t *testing.T) {
	cacheDir := filepath.Join(t.TempDir(), "ruleset-cache")

	// Reject empty/oversized inputs.
	if _, err := CacheRemoteRuleSet("", "https://example.com/a.json", "", []byte("{}"), 0); err == nil {
		t.Fatal("expected error for empty cacheDir")
	}
	if _, err := CacheRemoteRuleSet(cacheDir, "", "", []byte("{}"), 0); err == nil {
		t.Fatal("expected error for empty URL")
	}
	if _, err := CacheRemoteRuleSet(cacheDir, "https://example.com/a.json", "", nil, 0); err == nil {
		t.Fatal("expected error for empty content")
	}
	if _, err := CacheRemoteRuleSet(cacheDir, "https://example.com/a.json", "", []byte("12345"), 4); err == nil {
		t.Fatal("expected error when content exceeds maxBytes")
	}

	// 1. Source JSON pure-domain ruleset (compiled into compact binary .srs on disk).
	domainURL := "https://example.com/domains.json"
	domainJSON := []byte(`{"version":2,"rules":[{"domain_suffix":["google.com","youtube.com"]}]}`)
	domainMeta, err := CacheRemoteRuleSet(cacheDir, domainURL, "", domainJSON, 0)
	if err != nil {
		t.Fatalf("CacheRemoteRuleSet (source domain) failed: %v", err)
	}
	if domainMeta.Format != "binary" || !domainMeta.HasDomain || domainMeta.HasIP || domainMeta.HasOther {
		t.Fatalf("unexpected domain meta: %#v", domainMeta)
	}
	if filepath.Ext(domainMeta.FilePath) != ".srs" {
		t.Fatalf("expected .srs cached file, got %q", domainMeta.FilePath)
	}

	// 2. Binary SRS pure-IP ruleset.
	ipURL := "https://example.com/china-ip.srs"
	ipSRS := buildSRSBytes(t, option.HeadlessRule{
		Type: constant.RuleTypeDefault,
		DefaultOptions: option.DefaultHeadlessRule{
			IPCIDR: []string{"1.1.1.0/24", "223.5.5.0/24"},
		},
	})
	ipMeta, err := CacheRemoteRuleSet(cacheDir, ipURL, "", ipSRS, 0)
	if err != nil {
		t.Fatalf("CacheRemoteRuleSet (binary ip) failed: %v", err)
	}
	if ipMeta.Format != "binary" || ipMeta.HasDomain || !ipMeta.HasIP || ipMeta.HasOther {
		t.Fatalf("unexpected ip meta: %#v", ipMeta)
	}
	if filepath.Ext(ipMeta.FilePath) != ".srs" {
		t.Fatalf("expected .srs cached file, got %q", ipMeta.FilePath)
	}

	// 3. Binary SRS mixed domain + IP ruleset.
	mixedURL := "https://example.com/mixed.srs"
	mixedSRS := buildSRSBytes(t,
		option.HeadlessRule{
			Type: constant.RuleTypeDefault,
			DefaultOptions: option.DefaultHeadlessRule{
				DomainSuffix: []string{"corp.example.com"},
			},
		},
		option.HeadlessRule{
			Type: constant.RuleTypeDefault,
			DefaultOptions: option.DefaultHeadlessRule{
				IPCIDR: []string{"10.20.0.0/16"},
			},
		},
	)
	mixedMeta, err := CacheRemoteRuleSet(cacheDir, mixedURL, "", mixedSRS, 0)
	if err != nil {
		t.Fatalf("CacheRemoteRuleSet (binary mixed) failed: %v", err)
	}
	if mixedMeta.Format != "binary" || !mixedMeta.HasDomain || !mixedMeta.HasIP || mixedMeta.HasOther {
		t.Fatalf("unexpected mixed meta: %#v", mixedMeta)
	}

	// 4. Fallback from binary to source when URL has no .json suffix and formatHint is empty (still stored as compact binary .srs).
	fallbackURL := "https://example.com/fallback-list"
	fallbackMeta, err := CacheRemoteRuleSet(cacheDir, fallbackURL, "", domainJSON, 0)
	if err != nil {
		t.Fatalf("CacheRemoteRuleSet (fallback source) failed: %v", err)
	}
	if fallbackMeta.Format != "binary" || filepath.Ext(fallbackMeta.FilePath) != ".srs" || !fallbackMeta.HasDomain || fallbackMeta.HasIP || fallbackMeta.HasOther {
		t.Fatalf("unexpected fallback meta: %#v", fallbackMeta)
	}

	// 5. Logical rule with port sets HasOther=true.
	logicalURL := "https://example.com/logical.json"
	logicalJSON := []byte(`{"version":2,"rules":[{"type":"logical","mode":"and","rules":[{"domain":["a.example.com"]},{"port":[443]}]}]}`)
	logicalMeta, err := CacheRemoteRuleSet(cacheDir, logicalURL, "", logicalJSON, 0)
	if err != nil {
		t.Fatalf("CacheRemoteRuleSet (logical) failed: %v", err)
	}
	if !logicalMeta.HasDomain || logicalMeta.HasIP || !logicalMeta.HasOther {
		t.Fatalf("unexpected logical meta: %#v", logicalMeta)
	}

	// Verify LookupCachedRuleSet detects missing data files.
	if _, ok := LookupCachedRuleSet(cacheDir, domainURL); !ok {
		t.Fatal("expected LookupCachedRuleSet to find cached domain ruleset")
	}
	if err := os.Remove(fallbackMeta.FilePath); err != nil {
		t.Fatalf("remove fallback cache file: %v", err)
	}
	if _, ok := LookupCachedRuleSet(cacheDir, fallbackURL); ok {
		t.Fatal("expected LookupCachedRuleSet to return false when cached file is missing")
	}

	// Compile scenario using cached remote rulesets and verify sing-box validation + DNS rules.
	noV6 := false
	lib := &model.Library{
		SchemaVersion: model.CurrentSchemaVersion,
		Sources: []model.Source{
			{ID: "src-1", Name: "Manual", Kind: model.SourceManual},
		},
		Lines: []model.Line{
			{
				ID:            "proxy-1",
				Name:          "Proxy",
				SourceID:      "src-1",
				Type:          model.LineTypeTrojan,
				Server:        "proxy.example.com",
				ServerPort:    443,
				CredentialRef: "cred:proxy",
			},
		},
		RuleSets: []model.RuleSet{
			{ID: "rs-domain", Name: "Domains", Kind: model.RuleSetRemote, URL: domainURL},
			{ID: "rs-ip", Name: "IPs", Kind: model.RuleSetRemote, URL: ipURL},
			{ID: "rs-mixed", Name: "Mixed", Kind: model.RuleSetRemote, URL: mixedURL},
			{ID: "rs-domain-inv", Name: "Inverted Domains", Kind: model.RuleSetRemote, URL: domainURL},
			{ID: "rs-uncached", Name: "Uncached", Kind: model.RuleSetRemote, URL: "https://example.com/uncached.srs"},
		},
		Scenarios: []model.Scenario{
			{
				ID:   "default",
				Name: "Default",
				Rules: []model.ScenarioRule{
					{RuleSetID: "rs-ip", LineID: model.LineDirect},
					{RuleSetID: "rs-domain", LineID: "proxy-1"},
					{RuleSetID: "rs-domain-inv", LineID: model.LineDirect, Invert: true},
					{RuleSetID: "rs-mixed", LineID: "proxy-1"},
					{RuleSetID: "rs-uncached", LineID: "proxy-1"},
				},
				FinalLineID: model.LineDirect,
			},
		},
		Settings: model.Settings{
			ActiveScenarioID: "default",
			IPv6Mode:         "auto",
			RemoteDNSServer:  "1.1.1.1",
			RemoteDNSPath:    "/dns-query",
		},
	}

	res, err := Compile(lib, CompileOptions{
		ScenarioID:        "default",
		Credentials:       model.Credentials{"cred:proxy": "secret"},
		RuleSetCacheDir:   cacheDir,
		EnableTUN:         true,
		HostHasGlobalIPv6: &noV6,
	})
	if err != nil {
		t.Fatalf("Compile with cache failed: %v", err)
	}
	if err := CheckSingBoxConfig(res.SingBoxJSON); err != nil {
		t.Fatalf("CheckSingBoxConfig with local cached rule-sets failed: %v\n%s", err, string(res.SingBoxJSON))
	}

	routeCfg := res.Config["route"].(map[string]any)
	compiledRS := mustSliceMap(t, routeCfg["rule_set"])
	rsByTag := map[string]map[string]any{}
	for _, entry := range compiledRS {
		rsByTag[entry["tag"].(string)] = entry
	}
	if rsByTag["rs-domain"]["type"] != "local" || rsByTag["rs-domain"]["format"] != "binary" || rsByTag["rs-domain"]["path"] != domainMeta.FilePath {
		t.Fatalf("expected rs-domain compiled as local binary .srs, got %#v", rsByTag["rs-domain"])
	}
	if rsByTag["rs-ip"]["type"] != "local" || rsByTag["rs-ip"]["format"] != "binary" || rsByTag["rs-ip"]["path"] != ipMeta.FilePath {
		t.Fatalf("expected rs-ip compiled as local binary, got %#v", rsByTag["rs-ip"])
	}
	if rsByTag["rs-mixed"]["type"] != "local" || rsByTag["rs-mixed"]["format"] != "binary" || rsByTag["rs-mixed"]["path"] != mixedMeta.FilePath {
		t.Fatalf("expected rs-mixed compiled as local binary, got %#v", rsByTag["rs-mixed"])
	}
	if rsByTag["rs-uncached"]["type"] != "remote" {
		t.Fatalf("expected rs-uncached compiled as remote, got %#v", rsByTag["rs-uncached"])
	}

	dnsCfg := res.Config["dns"].(map[string]any)
	dnsRules := mustSliceMap(t, dnsCfg["rules"])
	dnsRuleByTag := map[string]map[string]any{}
	for _, dr := range dnsRules {
		if tags, ok := dr["rule_set"].([]string); ok && len(tags) > 0 {
			dnsRuleByTag[tags[0]] = dr
		}
	}
	if _, exists := dnsRuleByTag["rs-ip"]; exists {
		t.Fatalf("pure-IP cached remote ruleset must be omitted from dns.rules: %#v", dnsRuleByTag["rs-ip"])
	}
	domDNS, ok := dnsRuleByTag["rs-domain"]
	if !ok {
		t.Fatal("expected pure-domain cached remote ruleset in dns.rules")
	}
	if _, hasMatchSource := domDNS["rule_set_ip_cidr_match_source"]; hasMatchSource {
		t.Fatalf("pure-domain cached remote ruleset must NOT emit rule_set_ip_cidr_match_source: %#v", domDNS)
	}
	domInvDNS, ok := dnsRuleByTag["rs-domain-inv"]
	if !ok || domInvDNS["invert"] != true {
		t.Fatalf("expected inverted pure-domain cached remote ruleset in dns.rules with invert=true: %#v", domInvDNS)
	}
	mixedDNS, ok := dnsRuleByTag["rs-mixed"]
	if !ok || mixedDNS["rule_set_ip_cidr_match_source"] != true {
		t.Fatalf("expected mixed cached remote ruleset in dns.rules with rule_set_ip_cidr_match_source=true: %#v", mixedDNS)
	}
}

func TestNormalizeRemoteDoHAndExplainSplitTunnelSubnetsAndRelocatedCache(t *testing.T) {
	lib := &model.Library{
		SchemaVersion: model.CurrentSchemaVersion,
		Lines: []model.Line{
			{
				ID:         "us-proxy",
				Name:       "US Proxy",
				Type:       model.LineTypeSOCKS,
				Server:     "1.2.3.4",
				ServerPort: 1080,
			},
			{
				ID:   "ts-corp",
				Name: "Tailscale",
				Type: model.LineTypeTailscale,
				Tailscale: &model.TailscaleOptions{
					Domains: []string{"corp.ts.net"},
				},
			},
			{
				ID:     "oc-corp",
				Name:   "Corp AnyConnect",
				Type:   model.LineTypeOpenConnect,
				Server: "vpn.corp.example.com",
				OpenConnect: &model.OpenConnectOptions{
					Domains: []string{"oa.corp.example.com"},
				},
			},
		},
		RuleSets: []model.RuleSet{
			{ID: "rs-ts", Name: "TS Trigger", Kind: model.RuleSetInline, DomainSuffixes: []string{"corp.ts.net"}},
			{ID: "rs-oc", Name: "OC Trigger", Kind: model.RuleSetInline, DomainSuffixes: []string{"oa.corp.example.com"}},
		},
		Scenarios: []model.Scenario{
			{
				ID:   "hybrid",
				Name: "Hybrid",
				Rules: []model.ScenarioRule{
					{RuleSetID: "rs-ts", LineID: "ts-corp"},
					{RuleSetID: "rs-oc", LineID: "oc-corp"},
				},
				FinalLineID: "us-proxy",
			},
		},
		Settings: model.Settings{
			ActiveScenarioID: "hybrid",
			IPv6Mode:         "ipv4_only",
			RemoteDNSServer:  "https://dns.alidns.com:8443/custom-dns",
			RemoteDNSPath:    "dns-query",
		},
	}

	res, err := Compile(lib, CompileOptions{ScenarioID: "hybrid", EnableTUN: true})
	if err != nil {
		t.Fatalf("Compile failed: %v", err)
	}
	if err := CheckSingBoxConfig(res.SingBoxJSON); err != nil {
		t.Fatalf("CheckSingBoxConfig failed: %v", err)
	}

	dnsCfg := res.Config["dns"].(map[string]any)
	servers := mustSliceMap(t, dnsCfg["servers"])
	var remoteSrv map[string]any
	for _, s := range servers {
		if s["tag"] == "dns-via-us-proxy" {
			remoteSrv = s
		}
	}
	if remoteSrv == nil || remoteSrv["server"] != "dns.alidns.com" || remoteSrv["server_port"] != 8443 || remoteSrv["path"] != "/dns-query" {
		t.Fatalf("unexpected normalized remote DoH server: %#v", remoteSrv)
	}

	// Explain Post-Layer 2 Tailscale CGNAT & OpenConnect private IP capture
	tsExp, err := Explain(lib, "hybrid", "100.88.1.5")
	if err != nil {
		t.Fatalf("Explain Tailscale IP failed: %v", err)
	}
	if tsExp.SelectedLineID != "ts-corp" {
		t.Fatalf("expected 100.88.1.5 routed to ts-corp, got %+v", tsExp)
	}

	ocExp, err := Explain(lib, "hybrid", "10.20.30.40")
	if err != nil {
		t.Fatalf("Explain OpenConnect IP failed: %v", err)
	}
	if ocExp.SelectedLineID != "oc-corp" {
		t.Fatalf("expected 10.20.30.40 routed to oc-corp, got %+v", ocExp)
	}

	// Verify LookupCachedRuleSet survives container directory relocation (e.g. App Group UUID rotation)
	origDir := filepath.Join(t.TempDir(), "old-container", "rule_sets")
	relocatedDir := filepath.Join(t.TempDir(), "new-container", "rule_sets")
	rawURL := "https://rules.example.com/domain.json"
	sourceJSON := []byte(`{"version":2,"rules":[{"domain_suffix":["example.com"]}]}`)
	if _, err := CacheRemoteRuleSet(origDir, rawURL, "source", sourceJSON, 0); err != nil {
		t.Fatalf("CacheRemoteRuleSet failed: %v", err)
	}
	if err := os.MkdirAll(filepath.Dir(relocatedDir), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(origDir, relocatedDir); err != nil {
		t.Fatal(err)
	}
	relocatedMeta, ok := LookupCachedRuleSet(relocatedDir, rawURL)
	if !ok {
		t.Fatal("expected LookupCachedRuleSet to succeed after directory relocation")
	}
	if filepath.Dir(relocatedMeta.FilePath) != filepath.Clean(relocatedDir) {
		t.Fatalf("expected relocated FilePath under %q, got %q", relocatedDir, relocatedMeta.FilePath)
	}
}

func TestLayer1TSRouteSymmetryDetourDirectInvertAndSOCKSWarn(t *testing.T) {
	cacheDir := t.TempDir()
	remoteDomURL := "https://rules.example.com/pure-dom.json"
	remoteIPURL := "https://rules.example.com/pure-ip.json"
	if _, err := CacheRemoteRuleSet(cacheDir, remoteDomURL, "source", []byte(`{"version":2,"rules":[{"domain_suffix":["google.com"]}]}`), 0); err != nil {
		t.Fatalf("CacheRemoteRuleSet domain: %v", err)
	}
	if _, err := CacheRemoteRuleSet(cacheDir, remoteIPURL, "source", []byte(`{"version":2,"rules":[{"ip_cidr":["10.0.0.0/8"]}]}`), 0); err != nil {
		t.Fatalf("CacheRemoteRuleSet ip: %v", err)
	}

	privKey := base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{7}, 32))
	lib := &model.Library{
		SchemaVersion: model.CurrentSchemaVersion,
		Lines: []model.Line{
			{
				ID:        "ts-default",
				Name:      "Tailscale No Domains",
				Type:      model.LineTypeTailscale,
				Tailscale: &model.TailscaleOptions{Hostname: "mac"},
			},
			{
				ID:         "socks-tls",
				Name:       "SOCKS TLS Direct Detour",
				Type:       model.LineTypeSOCKS,
				Server:     "1.2.3.4",
				ServerPort: 1080,
				TLS:        &model.TLSOptions{Enabled: true},
				Extra:      map[string]any{"detour": model.LineDirect},
			},
			{
				ID:   "wg-direct-detour",
				Name: "WG Direct Detour",
				Type: model.LineTypeWireGuard,
				WireGuard: &model.WireGuardOptions{
					LocalAddress:  []string{"10.10.0.2/32"},
					PrivateKeyRef: "wg-key",
					Peers: []model.WireGuardPeer{
						{Server: "5.6.7.8", ServerPort: 51820, PublicKey: privKey, AllowedIPs: []string{"0.0.0.0/0"}},
					},
				},
				Extra: map[string]any{"detour": model.LineDirect},
			},
		},
		RuleSets: []model.RuleSet{
			{ID: "rs-pure-dom", Name: "Pure Domain", Kind: model.RuleSetInline, DomainSuffixes: []string{"corp.com"}},
			{ID: "rs-pure-ip", Name: "Pure IP", Kind: model.RuleSetInline, IPCIDRs: []string{"192.168.0.0/16"}},
			{ID: "rs-remote-dom", Name: "Remote Domain", Kind: model.RuleSetRemote, URL: remoteDomURL, Format: "source"},
			{ID: "rs-remote-ip", Name: "Remote IP", Kind: model.RuleSetRemote, URL: remoteIPURL, Format: "source"},
		},
		Scenarios: []model.Scenario{
			{
				ID:   "sym",
				Name: "Symmetry",
				Rules: []model.ScenarioRule{
					{RuleSetID: "rs-pure-dom", LineID: "socks-tls", Invert: true},
					{RuleSetID: "rs-pure-ip", LineID: model.LineBlock, Invert: true},
					{RuleSetID: "rs-remote-dom", LineID: "wg-direct-detour", Invert: true},
					{RuleSetID: "rs-remote-ip", LineID: "ts-default", Invert: true},
				},
				FinalLineID: model.LineDirect,
			},
		},
	}

	res, err := Compile(lib, CompileOptions{
		ScenarioID:      "sym",
		Credentials:     model.Credentials{"wg-key": privKey},
		RuleSetCacheDir: cacheDir,
		EnableTUN:       true,
	})
	if err != nil {
		t.Fatalf("Compile failed: %v", err)
	}
	if err := CheckSingBoxConfig(res.SingBoxJSON); err != nil {
		t.Fatalf("CheckSingBoxConfig failed: %v\n%s", err, string(res.SingBoxJSON))
	}

	// 1. Fingerprint matches computeConfigFingerprint(res.Config)
	wantFP, err := computeConfigFingerprint(res.Config)
	if err != nil || res.RuntimeFingerprint != wantFP {
		t.Fatalf("fingerprint mismatch: got %q, want %q (err=%v)", res.RuntimeFingerprint, wantFP, err)
	}

	// 2. SOCKS TLS warning emitted, naming the line by its name rather than its ID
	if !slices.Contains(res.Warnings, `线路 "SOCKS TLS Direct Detour" (socks) 配置了 TLS，但上游 sing-box socks 出站不支持 TLS，已按明文 SOCKS 编译`) {
		t.Fatalf("expected SOCKS TLS warning by line name, got %v", res.Warnings)
	}

	// 3. direct detour stripped from both proxy outbound and endpoint
	for _, ob := range mustSliceMap(t, res.Config["outbounds"]) {
		if ob["tag"] == "socks-tls" {
			if _, hasDetour := ob["detour"]; hasDetour {
				t.Fatalf("expected direct detour stripped from proxy outbound, got %#v", ob)
			}
		}
	}
	for _, ep := range mustSliceMap(t, res.Config["endpoints"]) {
		if ep["tag"] == "wg-direct-detour" {
			if _, hasDetour := ep["detour"]; hasDetour {
				t.Fatalf("expected direct detour stripped from endpoint, got %#v", ep)
			}
		}
	}

	// 4. Layer 1 .ts.net route rule always emitted when tsLine != nil
	routeCfg := res.Config["route"].(map[string]any)
	routeRules := mustSliceMap(t, routeCfg["rules"])
	foundTSRoute := false
	logicalInvertCount := 0
	for _, rr := range routeRules {
		if rr["outbound"] == "ts-default" {
			if sufs, ok := rr["domain_suffix"].([]string); ok && len(sufs) == 1 && sufs[0] == ".ts.net" {
				foundTSRoute = true
			}
		}
		if rr["type"] == "logical" && rr["mode"] == "and" {
			logicalInvertCount++
		}
	}
	if !foundTSRoute {
		t.Fatalf("expected Layer 1 .ts.net route rule even without explicit Tailscale.Domains, got rules: %#v", routeRules)
	}
	if logicalInvertCount != 4 {
		t.Fatalf("expected 4 single-dimension invert logical AND route rules, got %d in %#v", logicalInvertCount, routeRules)
	}
}

func TestExplainDNSAlignmentWithCompiledDNSRules(t *testing.T) {
	lib := &model.Library{
		SchemaVersion: model.CurrentSchemaVersion,
		Lines: []model.Line{
			{
				ID:         "ssh-jump",
				Name:       "SSH Jump",
				Type:       model.LineTypeSOCKS,
				Server:     "10.0.0.1",
				ServerPort: 1080,
			},
			{
				ID:         "proxy-us",
				Name:       "US Proxy",
				Type:       model.LineTypeSOCKS,
				Server:     "1.2.3.4",
				ServerPort: 1080,
			},
		},
		RuleSets: []model.RuleSet{
			{
				ID:    "rs-ssh-port",
				Name:  "SSH Port",
				Kind:  model.RuleSetInline,
				Ports: []uint16{22},
			},
			{
				ID:             "rs-mixed-inv",
				Name:           "Mixed Domain+IP",
				Kind:           model.RuleSetInline,
				DomainSuffixes: []string{"corp.internal"},
				IPCIDRs:        []string{"10.0.0.0/8"},
			},
			{
				ID:             "rs-github",
				Name:           "GitHub",
				Kind:           model.RuleSetInline,
				DomainSuffixes: []string{"github.com"},
			},
		},
		Scenarios: []model.Scenario{
			{
				ID:   "port-vs-final",
				Name: "Port vs Final",
				Rules: []model.ScenarioRule{
					{RuleSetID: "rs-ssh-port", LineID: "ssh-jump"},
				},
				FinalLineID: model.LineDirect,
			},
			{
				ID:   "port-vs-domain-and-mixed-invert",
				Name: "Port vs Domain & Mixed Invert",
				Rules: []model.ScenarioRule{
					{RuleSetID: "rs-ssh-port", LineID: "ssh-jump"},
					{RuleSetID: "rs-github", LineID: "proxy-us"},
					{RuleSetID: "rs-mixed-inv", LineID: "proxy-us", Invert: true},
				},
				FinalLineID: model.LineDirect,
			},
		},
	}

	// 1. Domain/URL matching port-22 route rule must attribute DNS to dns.final (dns-direct), not dns-via-ssh-jump.
	sshExp, err := Explain(lib, "port-vs-final", "ssh://github.com")
	if err != nil {
		t.Fatalf("Explain ssh://github.com failed: %v", err)
	}
	if sshExp.SelectedLineID != "ssh-jump" {
		t.Fatalf("expected SelectedLineID=ssh-jump, got %+v", sshExp)
	}
	if sshExp.DNSServerTag != "dns-direct" {
		t.Fatalf("expected DNSServerTag=dns-direct (from dns.final, not dns-via-ssh-jump), got %+v", sshExp)
	}

	// 2. When a subsequent domain DNS rule matches github.com, DNS follows that domain rule even though route matched port 22.
	sshWithDomExp, err := Explain(lib, "port-vs-domain-and-mixed-invert", "ssh://github.com")
	if err != nil {
		t.Fatalf("Explain ssh://github.com (with domain rule) failed: %v", err)
	}
	if sshWithDomExp.SelectedLineID != "ssh-jump" {
		t.Fatalf("expected SelectedLineID=ssh-jump, got %+v", sshWithDomExp)
	}
	if sshWithDomExp.DNSServerTag != "dns-via-proxy-us" {
		t.Fatalf("expected DNSServerTag=dns-via-proxy-us from github.com DNS rule, got %+v", sshWithDomExp)
	}

	// 3. Mixed domain+IP Invert: true rule matches route for example.com, but compile.go omits it from dns.rules -> falls through to dns.final (dns-direct).
	invExp, err := Explain(lib, "port-vs-domain-and-mixed-invert", "example.com")
	if err != nil {
		t.Fatalf("Explain example.com failed: %v", err)
	}
	if invExp.SelectedLineID != "proxy-us" {
		t.Fatalf("expected SelectedLineID=proxy-us from inverted mixed rule, got %+v", invExp)
	}
	if invExp.DNSServerTag != "dns-direct" {
		t.Fatalf("expected DNSServerTag=dns-direct (mixed Invert=true omitted from dns.rules), got %+v", invExp)
	}

	// Cross-check against compiled sing-box dns.rules to ensure 100% alignment.
	compiled, err := Compile(lib, CompileOptions{ScenarioID: "port-vs-domain-and-mixed-invert", EnableTUN: true})
	if err != nil {
		t.Fatalf("Compile failed: %v", err)
	}
	dnsCfg := compiled.Config["dns"].(map[string]any)
	if dnsCfg["final"] != "dns-direct" {
		t.Fatalf("expected compiled dns.final=dns-direct, got %#v", dnsCfg["final"])
	}
	for _, dr := range mustSliceMap(t, dnsCfg["rules"]) {
		if dr["server"] == "dns-via-ssh-jump" {
			t.Fatalf("port-only rule must not appear in compiled dns.rules: %#v", dr)
		}
		if dr["invert"] == true {
			t.Fatalf("mixed Invert=true rule must not appear in compiled dns.rules: %#v", dr)
		}
	}
}

func TestLoopbackBindInterfaceNonTUNAutoDetectDisableMaterializationAndLANBypass(t *testing.T) {
	cacheDir := t.TempDir()
	remoteDomURL := "https://rules.example.com/sandbox-dom.json"
	if _, err := CacheRemoteRuleSet(cacheDir, remoteDomURL, "source", []byte(`{"version":2,"rules":[{"domain_suffix":["openai.com"]}]}`), 0); err != nil {
		t.Fatalf("CacheRemoteRuleSet failed: %v", err)
	}

	lib := &model.Library{
		SchemaVersion: model.CurrentSchemaVersion,
		Lines: []model.Line{
			{
				ID:         "local-proxy",
				Name:       "Local Proxy",
				Type:       model.LineTypeSOCKS,
				Server:     "127.0.0.1",
				ServerPort: 1080,
			},
			{
				ID:        "ts-routes",
				Name:      "Tailscale Subnet Router",
				Type:      model.LineTypeTailscale,
				Tailscale: &model.TailscaleOptions{AcceptRoutes: true},
			},
			{
				ID:     "oc-split",
				Name:   "OpenConnect Split",
				Type:   model.LineTypeOpenConnect,
				Server: "vpn.corp.example.internal",
			},
		},
		RuleSets: []model.RuleSet{
			{ID: "rs-remote-dom", Name: "Remote Dom", Kind: model.RuleSetRemote, URL: remoteDomURL, Format: "source"},
			{ID: "rs-ts-trigger", Name: "TS Trigger", Kind: model.RuleSetInline, DomainSuffixes: []string{"ts.corp.example.internal"}},
			{ID: "rs-oc-trigger", Name: "OC Trigger", Kind: model.RuleSetInline, DomainSuffixes: []string{"oc.corp.example.internal"}},
		},
		Scenarios: []model.Scenario{
			{
				ID:   "proxy-main",
				Name: "Proxy Main",
				Rules: []model.ScenarioRule{
					{RuleSetID: "rs-remote-dom", LineID: "local-proxy", Invert: true},
					{RuleSetID: "rs-ts-trigger", LineID: "ts-routes"},
					{RuleSetID: "rs-oc-trigger", LineID: "oc-split"},
				},
				FinalLineID: "local-proxy",
			},
		},
		Settings: model.Settings{
			ActiveScenarioID: "proxy-main",
			LocalMixedPort:   7890,
		},
	}

	// 1. EnableTUN=false omits auto_detect_interface and does not force bind_interface=lo0
	nonTUNRes, err := Compile(lib, CompileOptions{
		ScenarioID:       "proxy-main",
		RuleSetCacheDir:  cacheDir,
		EnableTUN:        false,
		IncludeLocalPort: true,
	})
	if err != nil {
		t.Fatalf("Compile non-TUN failed: %v", err)
	}
	if err := CheckSingBoxConfig(nonTUNRes.SingBoxJSON); err != nil {
		t.Fatalf("CheckSingBoxConfig non-TUN failed: %v\n%s", err, string(nonTUNRes.SingBoxJSON))
	}
	nonTUNRoute := nonTUNRes.Config["route"].(map[string]any)
	if _, hasAutoDetect := nonTUNRoute["auto_detect_interface"]; hasAutoDetect {
		t.Fatalf("expected auto_detect_interface omitted when EnableTUN=false, got %#v", nonTUNRoute)
	}
	defResolver := nonTUNRoute["default_domain_resolver"].(map[string]any)
	if defResolver["server"] != "dns-direct" {
		t.Fatalf("expected default_domain_resolver.server=dns-direct, got %#v", defResolver)
	}

	// 2. EnableTUN=true + DisableLocalRuleSetMaterialization=true emits type=remote while still using cache metadata for pure-domain invert classification, and sets bind_interface=lo0 on darwin.
	tunRes, err := Compile(lib, CompileOptions{
		ScenarioID:                         "proxy-main",
		RuleSetCacheDir:                    cacheDir,
		DisableLocalRuleSetMaterialization: true,
		EnableTUN:                          true,
		IncludeLocalPort:                   true,
	})
	if err != nil {
		t.Fatalf("Compile TUN failed: %v", err)
	}
	if err := CheckSingBoxConfig(tunRes.SingBoxJSON); err != nil {
		t.Fatalf("CheckSingBoxConfig TUN failed: %v\n%s", err, string(tunRes.SingBoxJSON))
	}
	tunRoute := tunRes.Config["route"].(map[string]any)
	if tunRoute["auto_detect_interface"] != true {
		t.Fatalf("expected auto_detect_interface=true when EnableTUN=true")
	}
	for _, rsEntry := range mustSliceMap(t, tunRoute["rule_set"]) {
		if rsEntry["tag"] == "rs-remote-dom" && rsEntry["type"] != "remote" {
			t.Fatalf("expected DisableLocalRuleSetMaterialization to emit remote rule_set, got %#v", rsEntry)
		}
	}
	// Cached pure-domain metadata must STILL allow inverted DNS rule emission!
	foundInvDNS := false
	foundLocalDNS := false
	for _, dr := range mustSliceMap(t, tunRes.Config["dns"].(map[string]any)["rules"]) {
		if dr["invert"] == true {
			foundInvDNS = true
		}
		if dr["server"] == "dns-direct" {
			if sufs, ok := dr["domain_suffix"].([]string); ok && slices.Contains(sufs, ".local") {
				foundLocalDNS = true
			}
		}
	}
	if !foundInvDNS {
		t.Fatal("expected cached pure-domain metadata to enable inverted DNS rule even with DisableLocalRuleSetMaterialization=true")
	}
	if !foundLocalDNS {
		t.Fatal("expected localhost/.local dns-direct bypass rule when finalLineID != direct")
	}

	// Verify mixed-in self-loop guard rule and private IP direct fallback rule
	foundMixedGuard := false
	foundPrivateDirect := false
	for _, rr := range mustSliceMap(t, tunRoute["rules"]) {
		if rr["action"] == "reject" {
			if inb, ok := rr["inbound"].([]string); ok && slices.Equal(inb, []string{"mixed-in"}) {
				foundMixedGuard = true
			}
		}
		if rr["ip_is_private"] == true && rr["outbound"] == model.LineDirect {
			foundPrivateDirect = true
		}
	}
	if !foundMixedGuard {
		t.Fatal("expected mixed-in self-loop reject rule in route.rules")
	}
	if !foundPrivateDirect {
		t.Fatal("expected ip_is_private -> direct rule in route.rules")
	}

	// Verify Explain parity for Tailscale AcceptRoutes RFC1918, .local, and link-local private IP
	expTSRFC1918, err := Explain(lib, "proxy-main", "192.168.50.10")
	if err != nil || expTSRFC1918.SelectedLineID != "ts-routes" {
		t.Fatalf("expected 192.168.50.10 captured by ts-routes (AcceptRoutes=true), got %+v err=%v", expTSRFC1918, err)
	}

	// Scenario without endpoints: LAN IP and .local bypass final proxy to direct
	lanLib := &model.Library{
		SchemaVersion: model.CurrentSchemaVersion,
		Lines: []model.Line{
			{ID: "proxy-1", Name: "Proxy", Type: model.LineTypeSOCKS, Server: "1.2.3.4", ServerPort: 1080},
		},
		Scenarios: []model.Scenario{
			{ID: "global-proxy", Name: "Global Proxy", FinalLineID: "proxy-1"},
		},
	}
	expLocal, err := Explain(lanLib, "global-proxy", "nas.local")
	if err != nil || expLocal.SelectedLineID != model.LineDirect || expLocal.DNSServerTag != "dns-direct" {
		t.Fatalf("expected nas.local -> direct/dns-direct, got %+v err=%v", expLocal, err)
	}
	expLAN, err := Explain(lanLib, "global-proxy", "192.168.50.20")
	if err != nil || expLAN.SelectedLineID != model.LineDirect {
		t.Fatalf("expected 192.168.50.20 -> direct, got %+v err=%v", expLAN, err)
	}

	// Verify DetectPhysicalGlobalIPv6 interface eligibility helper (cellular pdp_ip* allowed, virtual tunnels excluded)
	if !isEligiblePhysicalIPv6Interface("pdp_ip0", net.FlagUp|net.FlagPointToPoint) {
		t.Fatal("expected cellular pdp_ip0 point-to-point interface to be eligible for global IPv6 detection")
	}
	for _, excluded := range []string{"utun0", "gif0", "stf0", "xhc0", "ppp0", "ipsec0", "awdl0", "llw0", "anpi0", "lo0"} {
		if isEligiblePhysicalIPv6Interface(excluded, net.FlagUp) {
			t.Fatalf("expected virtual/tunnel interface %q to be excluded", excluded)
		}
	}
}
