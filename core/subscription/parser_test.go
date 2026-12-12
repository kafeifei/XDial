package subscription

import (
	"encoding/base64"
	"fmt"
	"slices"
	"strings"
	"testing"

	"github.com/kafeifei/xdial/core/model"
)

func TestParseClashYAMLFull(t *testing.T) {
	clashYAML := `
proxies:
  - name: "香港 SS"
    type: ss
    server: hk-ss.example.com
    port: 8388
    cipher: chacha20-ietf-poly1305
    password: "ss/pass:word"
    udp-over-tcp: true
    plugin: obfs
    plugin-opts:
      mode: tls
      host: cdn.hk.example.com

  - name: "美国 VMess WS"
    type: vmess
    server: us-ws.example.com
    port: 443
    uuid: 11111111-1111-1111-1111-111111111111
    alterId: 0
    cipher: auto
    tls: true
    servername: ws.us.example.com
    skip-cert-verify: true
    client-fingerprint: chrome
    network: ws
    ws-opts:
      path: /v2ws
      headers:
        Host: ws.us.example.com

  - name: "日本 VLESS Reality"
    type: vless
    server: jp-vless.example.com
    port: 443
    uuid: 22222222-2222-2222-2222-222222222222
    flow: xtls-rprx-vision
    tls: true
    servername: www.apple.com
    client-fingerprint: safari
    reality-opts:
      public-key: pubkey_123456
      short-id: abcd1234
    network: httpupgrade
    httpupgrade-opts:
      path: /upgrade
      host: jp-vless.example.com

  - name: "新加坡 Hysteria2"
    type: hysteria2
    server: sg-hy2.example.com
    port: 443
    password: hy2-password
    up: 100 Mbps
    down: 1 Gbps
    obfs: salamander
    obfs-password: salamander-secret
    sni: sg-hy2.example.com
    skip-cert-verify: false

  - name: "德国 TUIC"
    type: tuic
    server: de-tuic.example.com
    port: 8443
    uuid: 33333333-3333-3333-3333-333333333333
    password: tuic-password
    congestion-controller: bbr
    udp-relay-mode: quic
    reduce-rtt: true
    sni: de-tuic.example.com

  - name: "韩国 AnyTLS"
    type: anytls
    server: kr-any.example.com
    port: 443
    password: anytls-password
    sni: kr-any.example.com
    client-fingerprint: chrome

proxy-groups:
  - name: "代理选择"
    type: select
    proxies:
      - "自动选择"
      - "香港 SS"
      - "美国 VMess WS"
      - "日本 VLESS Reality"
      - "新加坡 Hysteria2"
      - "德国 TUIC"
      - "韩国 AnyTLS"
      - DIRECT
      - REJECT

  - name: "自动选择"
    type: url-test
    proxies:
      - "香港 SS"
      - "日本 VLESS Reality"
      - DIRECT
    url: https://www.gstatic.com/generate_204
    interval: 300
    tolerance: 50

  - name: "广告拦截"
    type: select
    proxies:
      - REJECT
      - REJECT-DROP

rule-providers:
  ai-list:
    type: http
    behavior: domain
    format: mrs
    url: https://example.com/rules/ai.srs

rules:
  - DOMAIN,ads.example.com,广告拦截
  - DOMAIN-SUFFIX,doubleclick.net,广告拦截
  - DOMAIN-KEYWORD,tracking,广告拦截
  - GEOSITE,category-ads-all,广告拦截
  - PROCESS-NAME,curl,DIRECT
  - USER-AGENT,MicroMessenger*,DIRECT
  - DOMAIN-SUFFIX,google.com,代理选择
  - DOMAIN-REGEX,^chatgpt\..*\.com$,代理选择
  - DST-PORT,443,代理选择
  - RULE-SET,ai-list,代理选择
  - GEOIP,LAN,DIRECT,no-resolve
  - IP-CIDR,192.168.50.0/24,DIRECT,no-resolve
  - GEOIP,CN,DIRECT
  - MATCH,代理选择
`

	res, err := Parse([]byte(clashYAML), ParseOptions{
		SourceID:   "sub-clash",
		SourceName: "测试机场",
		SourceURL:  "https://sub.example.com/clash.yaml",
	})
	if err != nil {
		t.Fatalf("Parse Clash failed: %v", err)
	}

	if len(res.Lines) != 6 {
		t.Fatalf("expected 6 lines, got %d", len(res.Lines))
	}

	lineByName := map[string]model.Line{}
	for _, ln := range res.Lines {
		lineByName[ln.Name] = ln
		if ln.CredentialRef == "" {
			t.Errorf("line %q missing CredentialRef", ln.Name)
		}
		if res.Credentials[ln.CredentialRef] == "" {
			t.Errorf("line %q missing secret in Credentials for %q", ln.Name, ln.CredentialRef)
		}
	}

	ss := lineByName["香港 SS"]
	if ss.Method != "chacha20-ietf-poly1305" || !ss.UDPOverTCP || ss.Plugin != "obfs-local" || !strings.Contains(ss.PluginOpts, "obfs=tls") {
		t.Errorf("unexpected SS line: %+v", ss)
	}
	if res.Credentials[ss.CredentialRef] != "ss/pass:word" {
		t.Errorf("SS password mismatch: %q", res.Credentials[ss.CredentialRef])
	}

	vm := lineByName["美国 VMess WS"]
	if vm.TLS == nil || !vm.TLS.Enabled || !vm.TLS.Insecure || vm.TLS.UTLSFingerprint != "chrome" || vm.Transport == nil || vm.Transport.Type != "ws" || vm.Transport.Path != "/v2ws" || vm.Transport.Headers["Host"] != "ws.us.example.com" {
		t.Errorf("unexpected VMess WS line: %+v", vm)
	}

	vl := lineByName["日本 VLESS Reality"]
	if vl.Flow != "xtls-rprx-vision" || vl.TLS == nil || vl.TLS.Reality == nil || !vl.TLS.Reality.Enabled || vl.TLS.Reality.PublicKey != "pubkey_123456" || vl.TLS.Reality.ShortID != "abcd1234" {
		t.Errorf("unexpected VLESS Reality line: %+v", vl)
	}
	if vl.Transport == nil || vl.Transport.Type != "httpupgrade" || vl.Transport.Path != "/upgrade" {
		t.Errorf("unexpected VLESS transport: %+v", vl.Transport)
	}

	hy2 := lineByName["新加坡 Hysteria2"]
	if hy2.UpMbps != 100 || hy2.DownMbps != 1000 || hy2.ObfsType != "salamander" || res.Credentials[hy2.ObfsPasswordRef] != "salamander-secret" {
		t.Errorf("unexpected Hysteria2 line: %+v", hy2)
	}

	// Verify groups: "广告拦截" (reject-only) was not emitted as a LineGroup, and "自动选择" filtered out DIRECT.
	if len(res.Groups) != 2 {
		t.Fatalf("expected 2 surviving groups, got %d: %+v", len(res.Groups), res.Groups)
	}
	for _, g := range res.Groups {
		if g.Mode == model.GroupModeURLTest {
			for _, m := range g.Members {
				if m == model.LineDirect || m == model.LineBlock {
					t.Errorf("urltest group should not contain %q", m)
				}
			}
		}
	}

	// Verify rules merged adjacent same-target inline rules, mapped reject-only group to block,
	// expanded GEOIP,LAN to private CIDRs, and mapped GEOIP,CN / GEOSITE / RULE-SET to remote RuleSets.
	if res.Scenario == nil {
		t.Fatal("expected Scenario to be created")
	}
	if res.Scenario.FinalLineID != res.Groups[0].ID {
		t.Errorf("expected FinalLineID=%q, got %q", res.Groups[0].ID, res.Scenario.FinalLineID)
	}
	if len(res.Scenario.Rules) == 0 {
		t.Fatal("expected scenario rules")
	}
	if res.Scenario.Rules[0].LineID != model.LineBlock {
		t.Errorf("expected first rule target to be 'block' (from reject-only group), got %q", res.Scenario.Rules[0].LineID)
	}

	hasGeoipCN, hasGeositeAds, hasAIProvider, hasLAN := false, false, false, false
	for _, rs := range res.RuleSets {
		if rs.Kind == model.RuleSetRemote {
			switch rs.URL {
			case "https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set/geoip-cn.srs":
				hasGeoipCN = true
			case "https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set/geosite-category-ads-all.srs":
				hasGeositeAds = true
			case "https://example.com/rules/ai.srs":
				hasAIProvider = true
			}
		}
		if rs.Kind == model.RuleSetInline {
			for _, cidr := range rs.IPCIDRs {
				if cidr == "10.0.0.0/8" {
					hasLAN = true
				}
			}
		}
	}
	if !hasGeoipCN || !hasGeositeAds || !hasAIProvider || !hasLAN {
		t.Errorf("missing expected rule sets: geoipCN=%v geositeAds=%v aiProvider=%v lan=%v", hasGeoipCN, hasGeositeAds, hasAIProvider, hasLAN)
	}

	// Verify PROCESS-NAME and USER-AGENT generated warnings instead of failing.
	warnings := strings.Join(res.Source.ImportWarnings, "\n")
	if !strings.Contains(warnings, "PROCESS-NAME") || !strings.Contains(warnings, "USER-AGENT") {
		t.Errorf("expected ImportWarnings for PROCESS-NAME and USER-AGENT, got: %v", res.Source.ImportWarnings)
	}

	// Apply to library and validate
	lib, creds, err := ApplyToLibrary(nil, nil, res)
	if err != nil {
		t.Fatalf("ApplyToLibrary failed: %v", err)
	}
	if err := lib.Validate(); err != nil {
		t.Fatalf("Library.Validate failed: %v", err)
	}
	if len(creds) < 6 {
		t.Errorf("expected credentials preserved, got %d", len(creds))
	}
}

func TestParseClashLinesOnly(t *testing.T) {
	clashYAML := `
proxies:
  - name: "Node A"
    type: trojan
    server: a.example.com
    port: 443
    password: pw1
rules:
  - DOMAIN-SUFFIX,example.com,DIRECT
`
	res, err := Parse([]byte(clashYAML), ParseOptions{
		SourceID:   "sub-lines-only",
		SourceName: "仅节点",
		LinesOnly:  true,
	})
	if err != nil {
		t.Fatalf("Parse failed: %v", err)
	}
	if len(res.Lines) != 1 || len(res.RuleSets) != 0 || res.Scenario != nil {
		t.Fatalf("unexpected LinesOnly output: lines=%d rulesets=%d scenario=%v", len(res.Lines), len(res.RuleSets), res.Scenario)
	}
	if len(res.Groups) == 0 || res.Groups[0].Mode != model.GroupModeSelector {
		t.Fatalf("expected default selector group in LinesOnly mode, got %+v", res.Groups)
	}
}

func TestParseSurgeConfig(t *testing.T) {
	surgeConf := `
[General]
loglevel = notify

[Proxy]
DIRECT = direct
HK-SS = ss, hk.example.com, 8388, encrypt-method=aes-256-gcm, password=surge-ss-pass, udp-relay=true, obfs=http, obfs-host=bing.com
JP-Trojan = trojan, jp.example.com, 443, password=surge-tr-pass, sni=jp.example.com, ws=true, ws-path=/ws, ws-headers="Host:cdn.jp.example.com|X-Test:1"
SG-Hy2 = hysteria2, sg.example.com, 443, password=surge-hy2-pass, up=50 Mbps, down=200 Mbps, sni=sg.example.com

[Proxy Group]
Proxy = select, Auto, HK-SS, JP-Trojan, SG-Hy2, DIRECT, REJECT
Auto = url-test, HK-SS, JP-Trojan, SG-Hy2, url=http://www.gstatic.com/generate_204, interval=600, tolerance=50

[Rule]
DOMAIN,ad.example.com,REJECT
DOMAIN-SUFFIX,google.com,Proxy
DOMAIN-KEYWORD,openai,Proxy
IP-CIDR,10.0.0.0/8,DIRECT,no-resolve
GEOIP,LAN,DIRECT
GEOIP,CN,DIRECT
RULE-SET,https://example.com/surge/apple.srs,DIRECT
PROCESS-NAME,curl,DIRECT
FINAL,Proxy,dns-failed
`
	res, err := Parse([]byte(surgeConf), ParseOptions{
		SourceID:   "sub-surge",
		SourceName: "Surge 订阅",
		SourceURL:  "https://sub.example.com/surge.conf",
	})
	if err != nil {
		t.Fatalf("Parse Surge failed: %v", err)
	}
	if len(res.Lines) != 3 {
		t.Fatalf("expected 3 Surge lines, got %d", len(res.Lines))
	}
	if len(res.Groups) != 2 {
		t.Fatalf("expected 2 Surge groups, got %d", len(res.Groups))
	}
	if res.Scenario == nil || res.Scenario.FinalLineID != res.Groups[0].ID {
		t.Fatalf("unexpected Surge scenario: %+v", res.Scenario)
	}
	if !strings.Contains(strings.Join(res.Source.ImportWarnings, "\n"), "PROCESS-NAME") {
		t.Errorf("expected PROCESS-NAME warning in Surge parse")
	}

	lib, _, err := ApplyToLibrary(nil, nil, res)
	if err != nil {
		t.Fatalf("ApplyToLibrary Surge failed: %v", err)
	}
	if err := lib.Validate(); err != nil {
		t.Fatalf("Validate Surge failed: %v", err)
	}
}

func TestParseURIAndBase64SpecialPasswords(t *testing.T) {
	// SS SIP002 with '/' and ':' in password
	ssUserInfo := base64.RawURLEncoding.EncodeToString([]byte("aes-256-gcm:my/pass:word+1"))
	ssSIP002 := "ss://" + ssUserInfo + "@ss1.example.com:8388/?plugin=obfs-local%3Bobfs%3Dtls#HK%20SS1"

	// Legacy whole-URI base64 SS with '/' and ':' in password
	ssLegacy := "ss://" + base64.RawStdEncoding.EncodeToString([]byte("chacha20-ietf-poly1305:legacy/p:w@2@ss2.example.com:8389")) + "#HK%20SS2"

	// V2RayN VMess JSON
	vmessJSON := `{"ps":"VMess Node","add":"vm.example.com","port":"443","id":"44444444-4444-4444-4444-444444444444","aid":"0","scy":"auto","net":"ws","host":"vm.example.com","path":"/vm","tls":"tls","sni":"vm.example.com","fp":"chrome"}`
	vmessURI := "vmess://" + base64.StdEncoding.EncodeToString([]byte(vmessJSON))

	// VLESS Reality gRPC
	vlessURI := "vless://55555555-5555-5555-5555-555555555555@vl.example.com:443?security=reality&sni=www.apple.com&pbk=pk_abc&sid=01ab&fp=ios&flow=xtls-rprx-vision&type=grpc&serviceName=mygrpc#JP%20Reality"

	// Trojan, Hysteria2, TUIC, AnyTLS
	trojanURI := "trojan://tr%2Fpass%3A1@tr.example.com:443?sni=tr.example.com&allowInsecure=1#Trojan%201"
	hy2URI := "hy2://hy2pass@hy.example.com:443?sni=hy.example.com&obfs=salamander&obfs-password=opw&upmbps=100&downmbps=500#Hy2%201"
	tuicURI := "tuic://66666666-6666-6666-6666-666666666666:tuicpw@tuic.example.com:8443?congestion_control=bbr&udp_relay_mode=native&alpn=h3#TUIC%201"
	anytlsURI := "anytls://anypw@any.example.com:443?sni=any.example.com&fp=chrome#AnyTLS%201"

	rawList := strings.Join([]string{ssSIP002, ssLegacy, vmessURI, vlessURI, trojanURI, hy2URI, tuicURI, anytlsURI}, "\n")
	// Wrap the entire URI list in unpadded URL-safe Base64 to test outer Base64 decoding too!
	encodedSub := base64.RawURLEncoding.EncodeToString([]byte(rawList))

	res, err := Parse([]byte(encodedSub), ParseOptions{
		SourceID:   "sub-uri",
		SourceName: "URI 订阅",
		SourceURL:  "https://sub.example.com/list",
	})
	if err != nil {
		t.Fatalf("Parse Base64 URI list failed: %v", err)
	}
	if len(res.Lines) != 8 {
		t.Fatalf("expected 8 parsed URI lines, got %d (warnings: %v)", len(res.Lines), res.Source.ImportWarnings)
	}

	byName := map[string]model.Line{}
	for _, ln := range res.Lines {
		byName[ln.Name] = ln
	}

	if pw := res.Credentials[byName["HK SS1"].CredentialRef]; pw != "my/pass:word+1" {
		t.Errorf("SIP002 password mismatch: got %q", pw)
	}
	if pw := res.Credentials[byName["HK SS2"].CredentialRef]; pw != "legacy/p:w@2" {
		t.Errorf("Legacy SS password mismatch: got %q", pw)
	}
	if pw := res.Credentials[byName["Trojan 1"].CredentialRef]; pw != "tr/pass:1" {
		t.Errorf("Trojan password mismatch: got %q", pw)
	}

	vl := byName["JP Reality"]
	if vl.TLS == nil || vl.TLS.Reality == nil || vl.TLS.Reality.PublicKey != "pk_abc" || vl.TLS.Reality.ShortID != "01ab" || vl.Transport == nil || vl.Transport.Type != "grpc" || vl.Transport.ServiceName != "mygrpc" {
		t.Errorf("unexpected VLESS Reality gRPC line: %+v", vl)
	}

	if len(res.Groups) != 2 || res.Groups[0].Mode != model.GroupModeSelector || res.Groups[1].Mode != model.GroupModeURLTest {
		t.Fatalf("expected selector + urltest default groups, got %+v", res.Groups)
	}
	if res.Scenario == nil {
		t.Fatal("expected default scenario for URI subscription")
	}

	lib, _, err := ApplyToLibrary(nil, nil, res)
	if err != nil {
		t.Fatalf("ApplyToLibrary failed: %v", err)
	}
	if err := lib.Validate(); err != nil {
		t.Fatalf("Validate failed: %v", err)
	}
}

func TestRefreshPreservesSelectionAndPrunesRemovedNodes(t *testing.T) {
	initialSub := `
proxies:
  - name: "香港 01"
    type: ss
    server: hk1.example.com
    port: 8388
    cipher: aes-256-gcm
    password: pass-hk1
  - name: "日本 01"
    type: trojan
    server: jp1.example.com
    port: 443
    password: pass-jp1
`
	res1, err := Parse([]byte(initialSub), ParseOptions{
		SourceID:   "my-airport",
		SourceName: "我的机场",
		SourceURL:  "https://sub.example.com/clash",
		LinesOnly:  true,
	})
	if err != nil {
		t.Fatalf("initial Parse failed: %v", err)
	}

	var hk1ID, jp1ID, hk1CredRef, jp1CredRef string
	for _, ln := range res1.Lines {
		if ln.Name == "香港 01" {
			hk1ID = ln.ID
			hk1CredRef = ln.CredentialRef
		} else if ln.Name == "日本 01" {
			jp1ID = ln.ID
			jp1CredRef = ln.CredentialRef
		}
	}

	// Build initial library with two manual groups and a custom user scenario
	lib := &model.Library{
		SchemaVersion: model.CurrentSchemaVersion,
		Groups: []model.LineGroup{
			{
				ID:       "manual-keep",
				Name:     "保留选线",
				Mode:     model.GroupModeSelector,
				Members:  []string{hk1ID, jp1ID, model.LineDirect},
				Selected: hk1ID, // hk1 survives refresh
			},
			{
				ID:       "manual-fallback",
				Name:     "下架回退",
				Mode:     model.GroupModeSelector,
				Members:  []string{jp1ID, hk1ID},
				Selected: jp1ID, // jp1 will be removed in refresh
			},
		},
		RuleSets: []model.RuleSet{
			{ID: "rs-work", Name: "Work", Kind: model.RuleSetInline, DomainSuffixes: []string{"example.org"}},
		},
		Scenarios: []model.Scenario{
			{
				ID:          "user-custom",
				Name:        "用户自定义场景",
				Rules:       []model.ScenarioRule{{RuleSetID: "rs-work", LineID: "manual-keep"}},
				FinalLineID: model.LineDirect,
			},
		},
		Settings: model.Settings{ActiveScenarioID: "user-custom"},
	}

	lib, creds, err := ApplyToLibrary(lib, nil, res1)
	if err != nil {
		t.Fatalf("initial ApplyToLibrary failed: %v", err)
	}

	// Refreshed subscription: "香港 01" kept (with updated password), "日本 01" removed, "新加坡 01" added.
	refreshedSub := `
proxies:
  - name: "香港 01"
    type: ss
    server: hk1-new.example.com
    port: 8388
    cipher: aes-256-gcm
    password: pass-hk1-updated
  - name: "新加坡 01"
    type: vless
    server: sg1.example.com
    port: 443
    uuid: 77777777-7777-7777-7777-777777777777
`
	lib2, creds2, err := Refresh(lib, creds, "my-airport", []byte(refreshedSub))
	if err != nil {
		t.Fatalf("Refresh failed: %v", err)
	}
	if err := lib2.Validate(); err != nil {
		t.Fatalf("Refreshed library Validate() failed: %v", err)
	}

	// Verify stable ID for "香港 01" and updated server/credential
	var foundHK1 bool
	for _, ln := range lib2.Lines {
		if ln.Name == "香港 01" {
			foundHK1 = true
			if ln.ID != hk1ID {
				t.Errorf("expected stable line ID %q after refresh, got %q", hk1ID, ln.ID)
			}
			if ln.Server != "hk1-new.example.com" {
				t.Errorf("expected updated server, got %q", ln.Server)
			}
			if creds2[hk1CredRef] != "pass-hk1-updated" {
				t.Errorf("expected updated credential, got %q", creds2[hk1CredRef])
			}
		}
		if ln.Name == "日本 01" {
			t.Error("removed node '日本 01' should not remain after refresh")
		}
	}
	if !foundHK1 {
		t.Fatal("missing '香港 01' after refresh")
	}

	// Verify old credential for removed node was cleaned up
	if _, exists := creds2[jp1CredRef]; exists {
		t.Errorf("expected stale credential %q to be deleted", jp1CredRef)
	}

	// Verify manual groups preserved selection or fell back cleanly
	for _, g := range lib2.Groups {
		switch g.ID {
		case "manual-keep":
			if g.Selected != hk1ID {
				t.Errorf("expected 'manual-keep' Selected=%q preserved, got %q", hk1ID, g.Selected)
			}
			if len(g.Members) != 2 { // hk1ID, direct (jp1ID pruned)
				t.Errorf("expected 2 remaining members in 'manual-keep', got %+v", g.Members)
			}
		case "manual-fallback":
			if g.Selected != hk1ID {
				t.Errorf("expected 'manual-fallback' Selected to fall back to %q after %q removed, got %q", hk1ID, jp1ID, g.Selected)
			}
			if len(g.Members) != 1 || g.Members[0] != hk1ID {
				t.Errorf("expected only [%q] in 'manual-fallback', got %+v", hk1ID, g.Members)
			}
		}
	}

	// Verify user custom scenario is completely preserved
	if len(lib2.Scenarios) != 1 || lib2.Scenarios[0].ID != "user-custom" {
		t.Errorf("expected user scenario preserved, got %+v", lib2.Scenarios)
	}
}

func TestParseClashWireGuardAndRefreshAllRemoved(t *testing.T) {
	clashWG := `
proxies:
  - name: "WG Peer"
    type: wireguard
    server: wg.example.com
    port: 51820
    ip: 10.0.0.2
    ipv6: fd00::2
    private-key: priv-key-secret
    public-key: pub-key-123
    pre-shared-key: psk-secret
    mtu: 1420
    reserved: [1, 2, 3]
`
	res, err := Parse([]byte(clashWG), ParseOptions{
		SourceID:   "sub-wg",
		SourceName: "WG 节点",
	})
	if err != nil {
		t.Fatalf("Parse WG failed: %v", err)
	}
	if len(res.Lines) != 1 || res.Lines[0].Type != model.LineTypeWireGuard {
		t.Fatalf("expected 1 wireguard line, got %+v", res.Lines)
	}
	wg := res.Lines[0].WireGuard
	if wg == nil || len(wg.LocalAddress) != 2 || wg.LocalAddress[0] != "10.0.0.2/32" || wg.LocalAddress[1] != "fd00::2/128" {
		t.Fatalf("unexpected WG local addresses: %+v", wg)
	}
	if res.Credentials[wg.PrivateKeyRef] != "priv-key-secret" {
		t.Errorf("missing WG private key credential")
	}
	if len(wg.Peers) != 1 || res.Credentials[wg.Peers[0].PreSharedKeyRef] != "psk-secret" {
		t.Errorf("unexpected WG peers: %+v", wg.Peers)
	}

	lib, creds, err := ApplyToLibrary(nil, nil, res)
	if err != nil {
		t.Fatalf("ApplyToLibrary WG failed: %v", err)
	}

	// Refresh with a different node so the old node in any manual group is removed cleanly
	manualLib := &model.Library{
		SchemaVersion: model.CurrentSchemaVersion,
		Sources:       lib.Sources,
		Lines:         lib.Lines,
		Groups: []model.LineGroup{
			{
				ID:       "only-wg",
				Name:     "Only WG",
				Mode:     model.GroupModeSelector,
				Members:  []string{res.Lines[0].ID},
				Selected: res.Lines[0].ID,
			},
		},
		Scenarios: lib.Scenarios,
	}
	refreshed, credsAfter, err := Refresh(manualLib, creds, "sub-wg", []byte("ss://YWVzLTI1Ni1nY206cGFzc0AxLjIuMy40OjgzODg#NewNode"))
	if err != nil {
		t.Fatalf("Refresh failed: %v", err)
	}
	if err := refreshed.Validate(); err != nil {
		t.Fatalf("Validate failed: %v", err)
	}
	if refreshed.Groups[0].Selected != "" || len(refreshed.Groups[0].Members) != 0 {
		t.Errorf("expected empty group after its sole member was removed, got %+v", refreshed.Groups[0])
	}
	if _, ok := credsAfter[wg.PrivateKeyRef]; ok {
		t.Errorf("expected old WG private key to be pruned from credentials")
	}
}

func TestFilterInformationalNodesAcrossFormats(t *testing.T) {
	// 1. Clash YAML with informational nodes + real nodes (including loopback test node)
	clashYAML := `
proxies:
  - name: "剩余流量：88.5 GB"
    type: ss
    server: 127.0.0.1
    port: 80
    cipher: aes-256-gcm
    password: fake-pw-1
  - name: "套餐到期：2027-01-01"
    type: trojan
    server: 0.0.0.0
    port: 443
    password: fake-pw-2
  - name: "官网：https://example.com"
    type: vless
    server: example.com
    port: 443
    uuid: 11111111-1111-1111-1111-111111111111
  - name: "HK 01"
    type: ss
    server: hk01.example.com
    port: 8388
    cipher: aes-256-gcm
    password: real-hk-pw
  - name: "Local SOCKS"
    type: socks5
    server: 127.0.0.1
    port: 1080

proxy-groups:
  - name: "Proxy"
    type: select
    proxies:
      - "剩余流量：88.5 GB"
      - "套餐到期：2027-01-01"
      - "HK 01"
      - "Local SOCKS"

rules:
  - DOMAIN-SUFFIX,notice.example.com,官网：https://example.com
  - MATCH,Proxy
`
	clashRes, err := Parse([]byte(clashYAML), ParseOptions{
		SourceID:   "sub-info-clash",
		SourceName: "机场测试",
	})
	if err != nil {
		t.Fatalf("Parse Clash with informational nodes failed: %v", err)
	}
	if len(clashRes.Lines) != 2 {
		t.Fatalf("expected 2 real Clash lines, got %d: %+v", len(clashRes.Lines), clashRes.Lines)
	}
	if clashRes.Lines[0].Name != "HK 01" || clashRes.Lines[1].Name != "Local SOCKS" {
		t.Fatalf("unexpected remaining Clash lines: %+v", clashRes.Lines)
	}
	if len(clashRes.Credentials) != 1 {
		t.Fatalf("expected fake credentials cleaned up (only 1 real credential), got %+v", clashRes.Credentials)
	}
	// The information entries are the subscription's own information: notes, not warnings.
	clashWarns := strings.Join(clashRes.Source.ImportWarnings, "\n")
	infoNotes := []string{
		"已过滤订阅提示项：剩余流量 88.5 GB",
		"已过滤订阅提示项：套餐到期 2027-01-01",
		"已过滤订阅提示项：官网 https://example.com",
	}
	if !slices.Equal(clashRes.Notes(), infoNotes) {
		t.Errorf("expected Clash notes %q, got %q", infoNotes, clashRes.Notes())
	}
	if strings.Contains(clashWarns, "提示项") {
		t.Errorf("filtered information entries must not be warnings, got:\n%s", clashWarns)
	}
	if strings.Contains(clashWarns, "不存在的出口") {
		t.Errorf("filtered node rule reference should be skipped silently without missing-target warning, got:\n%s", clashWarns)
	}

	// 2. URI list with informational nodes + real nodes (including loopback SOCKS)
	uriList := strings.Join([]string{
		"ss://YWVzLTI1Ni1nY206ZmFrZS1wdw@127.0.0.1:80#%E5%89%A9%E4%BD%99%E6%B5%81%E9%87%8F%EF%BC%9A88.5%20GB",
		"trojan://fake-pw@0.0.0.0:443#%E5%A5%97%E9%A4%90%E5%88%B0%E6%9C%9F%EF%BC%9A2027-01-01",
		"vless://11111111-1111-1111-1111-111111111111@example.com:443#%E5%AE%98%E7%BD%91%EF%BC%9Ahttps%3A%2F%2Fexample.com",
		"ss://YWVzLTI1Ni1nY206cmVhbC1wdw@jp01.example.com:8388#JP%20IPLC%201.5x",
		"socks5://user:localpw@127.0.0.1:1080#Local%20SOCKS",
	}, "\n")
	uriRes, err := Parse([]byte(uriList), ParseOptions{
		SourceID:   "sub-info-uri",
		SourceName: "URI机场",
	})
	if err != nil {
		t.Fatalf("Parse URI with informational nodes failed: %v", err)
	}
	if len(uriRes.Lines) != 2 {
		t.Fatalf("expected 2 real URI lines, got %d: %+v", len(uriRes.Lines), uriRes.Lines)
	}
	if uriRes.Lines[0].Name != "JP IPLC 1.5x" || uriRes.Lines[1].Name != "Local SOCKS" {
		t.Fatalf("unexpected remaining URI lines: %+v", uriRes.Lines)
	}
	if len(uriRes.Credentials) != 2 {
		t.Fatalf("expected fake URI credentials removed (only 2 real credentials), got %+v", uriRes.Credentials)
	}
	if !slices.Equal(uriRes.Notes(), infoNotes) {
		t.Errorf("expected URI notes %q, got %q", infoNotes, uriRes.Notes())
	}
	if len(uriRes.Source.ImportWarnings) != 0 {
		t.Errorf("filtered information entries must not be warnings, got %q", uriRes.Source.ImportWarnings)
	}

	// 3. Surge config with informational node + real node
	surgeConf := `
[Proxy]
剩余流量：88.5 GB = ss, 127.0.0.1, 80, encrypt-method=aes-256-gcm, password=fake-pw
US BGP = trojan, us.example.com, 443, password=real-pw

[Proxy Group]
Proxy = select, 剩余流量：88.5 GB, US BGP

[Rule]
FINAL,Proxy
`
	surgeRes, err := Parse([]byte(surgeConf), ParseOptions{
		SourceID:   "sub-info-surge",
		SourceName: "Surge机场",
	})
	if err != nil {
		t.Fatalf("Parse Surge with informational nodes failed: %v", err)
	}
	if len(surgeRes.Lines) != 1 || surgeRes.Lines[0].Name != "US BGP" {
		t.Fatalf("expected only 'US BGP' line, got %+v", surgeRes.Lines)
	}
	if len(surgeRes.Credentials) != 1 {
		t.Fatalf("expected fake Surge credentials removed, got %+v", surgeRes.Credentials)
	}
	if !slices.Equal(surgeRes.Notes(), []string{"已过滤订阅提示项：剩余流量 88.5 GB"}) || len(surgeRes.Source.ImportWarnings) != 0 {
		t.Errorf("expected the filtered Surge entry as a note only, got notes %q, warnings %q", surgeRes.Notes(), surgeRes.Source.ImportWarnings)
	}

	// 4. Fail parse when 0 valid lines remain after filtering
	onlyInfoURI := "ss://YWVzLTI1Ni1nY206ZmFrZS1wdw@127.0.0.1:80#%E5%89%A9%E4%BD%99%E6%B5%81%E9%87%8F%EF%BC%9A88.5%20GB"
	if _, err := Parse([]byte(onlyInfoURI), ParseOptions{SourceName: "全提示"}); err == nil {
		t.Fatal("expected parse error when 0 valid lines remain")
	}
}

func TestImportAndApplyDeduplicatesBySourceURL(t *testing.T) {
	subURL := "https://sub.example.com/dedup.yaml"
	subV1 := `
proxies:
  - name: "剩余流量：100 GB"
    type: ss
    server: 127.0.0.1
    port: 80
    cipher: aes-256-gcm
    password: fake
  - name: "HK 01"
    type: ss
    server: hk1.example.com
    port: 8388
    cipher: aes-256-gcm
    password: pw1
  - name: "SG 01"
    type: trojan
    server: sg1.example.com
    port: 443
    password: pw2
rules:
  - DOMAIN-SUFFIX,google.com,HK 01
  - MATCH,SG 01
`
	lib, creds, res1, report1, err := ImportAndApplyWithNotes(nil, nil, []byte(subV1), ParseOptions{
		SourceName: "主机场",
		SourceURL:  subURL,
	})
	if err != nil {
		t.Fatalf("first ImportAndApply failed: %v", err)
	}
	if len(lib.Sources) != 1 || len(lib.Lines) != 2 || len(lib.Scenarios) != 2 { // default + imported scenario
		t.Fatalf("unexpected initial library counts: sources=%d lines=%d scenarios=%d", len(lib.Sources), len(lib.Lines), len(lib.Scenarios))
	}
	if !slices.Contains(report1.Notes, "已过滤订阅提示项：剩余流量 100 GB") || slices.ContainsFunc(report1.Warnings, func(w string) bool { return strings.Contains(w, "提示项") }) {
		t.Errorf("expected the information entry as a note of the first import, got notes %q, warnings %q", report1.Notes, report1.Warnings)
	}
	firstSourceID := res1.Source.ID

	// Re-import same URL (with whitespace padding and empty SourceID/SourceName) with updated nodes
	subV2 := `
proxies:
  - name: "HK 01"
    type: ss
    server: hk1-v2.example.com
    port: 8388
    cipher: aes-256-gcm
    password: pw1-new
  - name: "JP 01"
    type: vless
    server: jp1.example.com
    port: 443
    uuid: 22222222-2222-2222-2222-222222222222
rules:
  - DOMAIN-SUFFIX,google.com,HK 01
  - MATCH,JP 01
`
	lib2, creds2, res2, _, err := ImportAndApply(lib, creds, []byte(subV2), ParseOptions{
		SourceURL: "  " + subURL + "  ",
	})
	if err != nil {
		t.Fatalf("second ImportAndApply failed: %v", err)
	}
	if res2.Source.ID != firstSourceID || res2.Source.Name != "主机场" {
		t.Fatalf("expected reused SourceID=%q and SourceName='主机场', got id=%q name=%q", firstSourceID, res2.Source.ID, res2.Source.Name)
	}
	if len(lib2.Sources) != 1 {
		t.Fatalf("expected 1 deduplicated source, got %d", len(lib2.Sources))
	}
	if len(lib2.Lines) != 2 {
		t.Fatalf("expected 2 lines after in-place update, got %d", len(lib2.Lines))
	}
	if len(lib2.Scenarios) != 2 {
		t.Fatalf("expected scenarios preserved without duplication (count=2), got %d", len(lib2.Scenarios))
	}
	var foundHK1 bool
	for _, ln := range lib2.Lines {
		if ln.Name == "HK 01" {
			foundHK1 = true
			if ln.Server != "hk1-v2.example.com" || creds2[ln.CredentialRef] != "pw1-new" {
				t.Errorf("expected HK 01 updated in-place, got line=%+v cred=%q", ln, creds2[ln.CredentialRef])
			}
		}
		if ln.Name == "SG 01" {
			t.Errorf("removed node SG 01 should not remain after re-import")
		}
	}
	if !foundHK1 {
		t.Fatal("expected HK 01 to exist after re-import")
	}
}

func TestRefreshWithWarningsEmitsScenarioFallbackWarnings(t *testing.T) {
	initialSub := `
proxies:
  - name: "香港 01"
    type: ss
    server: hk1.example.com
    port: 8388
    cipher: aes-256-gcm
    password: pass1
  - name: "日本 01"
    type: trojan
    server: jp1.example.com
    port: 443
    password: pass2
`
	res1, err := Parse([]byte(initialSub), ParseOptions{
		SourceID:   "sub-warn",
		SourceName: "告警测试",
		LinesOnly:  true,
	})
	if err != nil {
		t.Fatalf("initial Parse failed: %v", err)
	}
	var hkID, jpID string
	for _, ln := range res1.Lines {
		if ln.Name == "香港 01" {
			hkID = ln.ID
		} else if ln.Name == "日本 01" {
			jpID = ln.ID
		}
	}

	// Case 1: Scenario FinalLineID & Rule point to jpID, and a FollowSourceID group exists as fallback.
	libWithGroup := &model.Library{
		SchemaVersion: model.CurrentSchemaVersion,
		Groups:        res1.Groups,
		RuleSets: []model.RuleSet{
			{ID: "rs-jp", Name: "JP Rules", Kind: model.RuleSetInline, DomainSuffixes: []string{"jp.example.com"}},
		},
		Scenarios: []model.Scenario{
			{
				ID:   "sc-1",
				Name: "日常场景",
				Rules: []model.ScenarioRule{
					{RuleSetID: "rs-jp", LineID: jpID},
				},
				FinalLineID: jpID,
			},
		},
		Settings: model.Settings{ActiveScenarioID: "sc-1"},
	}
	lib1, creds1, _, err := ApplyToLibraryWithWarnings(libWithGroup, nil, res1)
	if err != nil {
		t.Fatalf("ApplyToLibraryWithWarnings failed: %v", err)
	}

	// Refresh removing jpID, keeping hkID
	refreshedSub := `
proxies:
  - name: "剩余流量：50 GB"
    type: ss
    server: 127.0.0.1
    port: 80
    cipher: aes-256-gcm
    password: fake
  - name: "香港 01"
    type: ss
    server: hk1.example.com
    port: 8388
    cipher: aes-256-gcm
    password: pass1
`
	libAfter, _, report, err := RefreshWithNotes(lib1, creds1, "sub-warn", []byte(refreshedSub))
	if err != nil {
		t.Fatalf("RefreshWithNotes failed: %v", err)
	}
	warns := report.Warnings
	fallbackID := res1.Groups[0].ID
	if libAfter.Scenarios[0].FinalLineID != fallbackID {
		t.Errorf("expected FinalLineID fallback to %q, got %q", fallbackID, libAfter.Scenarios[0].FinalLineID)
	}
	if len(libAfter.Scenarios[0].Rules) != 1 || libAfter.Scenarios[0].Rules[0].LineID != fallbackID {
		t.Errorf("expected rule LineID fallback to %q, got %+v", fallbackID, libAfter.Scenarios[0].Rules)
	}
	joined := strings.Join(warns, "\n")
	if !slices.Contains(report.Notes, "已过滤订阅提示项：剩余流量 50 GB") || strings.Contains(joined, "提示项") {
		t.Errorf("expected the filtered entry as a note of the refresh, got notes %q, warnings:\n%s", report.Notes, joined)
	}
	if !strings.Contains(joined, "原兜底出口") || !strings.Contains(joined, "已自动切换至") {
		t.Errorf("expected explicit FinalLineID switch warning, got:\n%s", joined)
	}
	if !strings.Contains(joined, "规则「JP Rules」原出口「日本 01」在订阅里已不存在") {
		t.Errorf("expected explicit rule fallback warning by name, got:\n%s", joined)
	}
	if strings.Contains(joined, "rs-jp") || strings.Contains(joined, res1.Groups[0].ID) {
		t.Errorf("warnings must name objects, not show their IDs:\n%s", joined)
	}

	// Case 2: No FollowSourceID group and another source has no fallback for sourceID -> fallback to direct
	libDirectFallback := &model.Library{
		SchemaVersion: model.CurrentSchemaVersion,
		Sources: []model.Source{
			{ID: "sub-other", Name: "Other", Kind: model.SourceSubscription},
		},
		Lines: []model.Line{
			{
				ID:         "other-node",
				Name:       "Other Node",
				SourceID:   "sub-other",
				Type:       model.LineTypeShadowsocks,
				Server:     "other.example.com",
				ServerPort: 8388,
				Method:     "aes-256-gcm",
			},
			{
				ID:         hkID,
				Name:       "香港 01",
				SourceID:   "sub-warn",
				Type:       model.LineTypeShadowsocks,
				Server:     "hk1.example.com",
				ServerPort: 8388,
				Method:     "aes-256-gcm",
			},
		},
		Scenarios: []model.Scenario{
			{
				ID:          "sc-direct",
				Name:        "无备选场景",
				FinalLineID: "other-node",
			},
		},
	}
	// Refresh sub-other with a disabled line so sourceFallback for sub-other is empty?
	// Even simpler: pruneStaleReferences directly when sourceFallback == ""
	pruneWarns, _ := pruneStaleReferences(&model.Library{
		SchemaVersion: model.CurrentSchemaVersion,
		Scenarios: []model.Scenario{
			{
				ID:          "sc-direct",
				Name:        "无备选场景",
				FinalLineID: "deleted-node",
			},
		},
	}, &mergeState{sourceID: "sub-empty"})
	if len(pruneWarns) != 1 || !strings.Contains(pruneWarns[0], "已回退为直连") || strings.Contains(pruneWarns[0], "(direct)") {
		t.Errorf("expected direct fallback warning, got %v", pruneWarns)
	}
	_ = libDirectFallback
}

func TestRefreshClashWhenAllNodesRenamedAndHysteria2PortHopping(t *testing.T) {
	initialYAML := []byte(`
proxies:
  - name: "HK Old 01"
    type: hysteria2
    server: hk1.example.com
    port: 443
    ports: "20000-30000, 443"
    password: "pw1"
proxy-groups:
  - name: "主力选择"
    type: select
    proxies:
      - "HK Old 01"
rules:
  - MATCH,主力选择
`)
	lib, creds, parsed, _, err := ImportAndApply(model.DefaultLibrary(), nil, initialYAML, ParseOptions{
		SourceName: "Airport",
		SourceURL:  "https://sub.example.com/clash.yaml",
	})
	if err != nil {
		t.Fatalf("ImportAndApply failed: %v", err)
	}
	if len(parsed.Lines) != 1 {
		t.Fatalf("expected 1 line, got %d", len(parsed.Lines))
	}
	portsExtra, _ := parsed.Lines[0].Extra["server_ports"].([]string)
	if len(portsExtra) != 2 || portsExtra[0] != "20000:30000" || portsExtra[1] != "443:443" {
		t.Fatalf("expected hysteria2 server_ports normalized to colon ranges, got %#v", parsed.Lines[0].Extra["server_ports"])
	}

	refreshedYAML := []byte(`
proxies:
  - name: "HK IPLC New 01"
    type: trojan
    server: hk-new.example.com
    port: 443
    password: "pw2"
`)
	updatedLib, updatedCreds, warnings, err := RefreshWithWarnings(lib, creds, parsed.Source.ID, refreshedYAML)
	if err != nil {
		t.Fatalf("RefreshWithWarnings failed when all static group nodes were renamed: %v", err)
	}
	if len(updatedLib.Groups) != 1 || len(updatedLib.Groups[0].Members) != 1 {
		t.Fatalf("expected static group repopulated with renamed node, got %+v", updatedLib.Groups)
	}
	if len(updatedCreds) != 1 {
		t.Fatalf("expected stale credential pruned and new credential retained, got %v", updatedCreds)
	}
	if len(warnings) == 0 {
		t.Fatalf("expected group repopulation warning, got empty warnings")
	}
}

func TestURIEdgeCasesSOCKSTLSWarningsAndPerfSafety(t *testing.T) {
	// 1. Case-insensitive VMESS://, VLESS with /path & partial invalid query, HTTP/HTTPS default ports, SIP002 % password, SOCKS TLS warning
	vmessJSON := `{"ps":"Upper VMess","add":"vm.example.com","port":"443","id":"11111111-1111-1111-1111-111111111111","net":"ws","path":"/ws","tls":"tls"}`
	vmessUpper := "VMESS://" + base64.StdEncoding.EncodeToString([]byte(vmessJSON))
	vlessPath := "vless://22222222-2222-2222-2222-222222222222@vl.example.com:443/ws?type=ws&bad=%ZZ&security=tls#VL%20Path"
	httpDefault := "http://user:pw@http.example.com/pac#HTTP%2080"
	httpsDefault := "https://https.example.com#HTTPS%20443"
	ssB64Pct := "ss://" + base64.RawURLEncoding.EncodeToString([]byte("aes-256-gcm:pw%25ok")) + "@ss.example.com:8388#SS%20Pct"
	socksTLS := "socks5://u:p@socks.example.com:1080?tls=true#SOCKS%20TLS"

	res, err := Parse([]byte(strings.Join([]string{vmessUpper, vlessPath, httpDefault, httpsDefault, ssB64Pct, socksTLS}, "\n")), ParseOptions{
		SourceID:   "uri-edge",
		SourceName: "URI Edge",
	})
	if err != nil {
		t.Fatalf("Parse URI edge cases failed: %v", err)
	}
	if len(res.Lines) != 6 {
		t.Fatalf("expected 6 lines, got %d (warnings: %v)", len(res.Lines), res.Source.ImportWarnings)
	}
	byName := map[string]model.Line{}
	for _, ln := range res.Lines {
		byName[ln.Name] = ln
	}
	if byName["VL Path"].Server != "vl.example.com" || byName["VL Path"].ServerPort != 443 || byName["VL Path"].Transport == nil || byName["VL Path"].Transport.Type != "ws" || byName["VL Path"].TLS == nil || !byName["VL Path"].TLS.Enabled {
		t.Fatalf("unexpected VLESS path/partial query parse: %+v", byName["VL Path"])
	}
	if byName["HTTP 80"].ServerPort != 80 || byName["HTTPS 443"].ServerPort != 443 {
		t.Fatalf("unexpected HTTP/HTTPS default ports: http=%d https=%d", byName["HTTP 80"].ServerPort, byName["HTTPS 443"].ServerPort)
	}
	if gotPW := res.Credentials[byName["SS Pct"].CredentialRef]; gotPW != "pw%25ok" {
		t.Fatalf("expected SIP002 base64 %% password preserved verbatim as pw%%25ok, got %q", gotPW)
	}
	if !strings.Contains(strings.Join(res.Source.ImportWarnings, "\n"), "是 SOCKS 节点，不支持 TLS，已按不加密导入") {
		t.Fatalf("expected SOCKS TLS warning in URI parse, got %v", res.Source.ImportWarnings)
	}

	// 2. Clash & Surge SOCKS TLS warnings
	clashSocks := `
proxies:
  - name: "Clash SOCKS TLS"
    type: socks5
    server: 1.2.3.4
    port: 1080
    tls: true
`
	clashRes, err := Parse([]byte(clashSocks), ParseOptions{SourceID: "clash-socks", SourceName: "ClashSocks"})
	if err != nil {
		t.Fatalf("Parse Clash SOCKS TLS failed: %v", err)
	}
	if !slices.Contains(clashRes.Source.ImportWarnings, "「Clash SOCKS TLS」是 SOCKS 节点，不支持 TLS，已按不加密导入") {
		t.Fatalf("expected Clash SOCKS TLS warning, got %v", clashRes.Source.ImportWarnings)
	}

	surgeSocks := `
[Proxy]
Surge SOCKS TLS = socks5-tls, 1.2.3.4, 1080, username=u, password=p
`
	surgeRes, err := Parse([]byte(surgeSocks), ParseOptions{SourceID: "surge-socks", SourceName: "SurgeSocks"})
	if err != nil {
		t.Fatalf("Parse Surge SOCKS TLS failed: %v", err)
	}
	if !strings.Contains(strings.Join(surgeRes.Source.ImportWarnings, "\n"), "是 SOCKS 节点，不支持 TLS，已按不加密导入") {
		t.Fatalf("expected Surge SOCKS TLS warning, got %v", surgeRes.Source.ImportWarnings)
	}

	// 3. pruneStaleReferences strips direct/block/missing/disabled extra.detour
	libDetour := &model.Library{
		SchemaVersion: model.CurrentSchemaVersion,
		Lines: []model.Line{
			{ID: "l-direct", Name: "DirectDetour", Type: model.LineTypeSOCKS, Server: "1.1.1.1", ServerPort: 1080, Extra: map[string]any{"detour": model.LineDirect}},
			{ID: "l-block", Name: "BlockDetour", Type: model.LineTypeSOCKS, Server: "1.1.1.2", ServerPort: 1080, Extra: map[string]any{"detour": model.LineBlock}},
			{ID: "l-missing", Name: "MissingDetour", Type: model.LineTypeSOCKS, Server: "1.1.1.3", ServerPort: 1080, Extra: map[string]any{"detour": "gone"}},
			{ID: "l-disabled-target", Name: "DisabledTarget", SourceID: "sub-x", Type: model.LineTypeSOCKS, Enabled: model.BoolPtr(false), Server: "1.1.1.4", ServerPort: 1080},
			{ID: "l-disabled-detour", Name: "DisabledDetour", Type: model.LineTypeSOCKS, Server: "1.1.1.5", ServerPort: 1080, Extra: map[string]any{"detour": "l-disabled-target"}},
			{ID: "l-ok-target", Name: "OKTarget", Type: model.LineTypeSOCKS, Server: "1.1.1.6", ServerPort: 1080},
			{ID: "l-ok-detour", Name: "OKDetour", Type: model.LineTypeSOCKS, Server: "1.1.1.7", ServerPort: 1080, Extra: map[string]any{"detour": "l-ok-target"}},
			// A manual line the user switched off is not the merge's business: the detour to it stays.
			{ID: "l-manual-off", Name: "ManualOff", SourceID: "manual", Type: model.LineTypeSOCKS, Enabled: model.BoolPtr(false), Server: "1.1.1.8", ServerPort: 1080},
			{ID: "l-manual-detour", Name: "ManualDetour", Type: model.LineTypeSOCKS, Server: "1.1.1.9", ServerPort: 1080, Extra: map[string]any{"detour": "l-manual-off"}},
		},
		Scenarios: []model.Scenario{{ID: "s1", Name: "S1", FinalLineID: model.LineDirect}},
	}
	pruneStaleReferences(libDetour, &mergeState{sourceID: "sub-x"})
	for _, ln := range libDetour.Lines {
		_, hasDetour := ln.Extra["detour"]
		if ln.ID == "l-ok-detour" || ln.ID == "l-manual-detour" {
			if !hasDetour {
				t.Errorf("expected valid detour preserved on %s", ln.ID)
			}
		} else if hasDetour {
			t.Errorf("expected invalid/direct/disabled detour stripped on %s, got %#v", ln.ID, ln.Extra["detour"])
		}
	}

	// 4. ruleAggregator O(1) dedup preserves domain vs domain-suffix while deduplicating repeats
	agg := newRuleAggregator("sub-perf", "", newStableIDTracker("sub-perf"))
	for i := 0; i < 2000; i++ {
		agg.addInlineRule("DOMAIN", "dup.example.com", model.LineDirect, func(string) {})
		agg.addInlineRule("DOMAIN-SUFFIX", "dup.example.com", model.LineDirect, func(string) {})
		agg.addInlineRule("DST-PORT", "443", model.LineDirect, func(string) {})
	}
	rss, _ := agg.finish()
	if len(rss) != 1 || len(rss[0].Domains) != 1 || len(rss[0].DomainSuffixes) != 1 || len(rss[0].Ports) != 1 {
		t.Fatalf("unexpected ruleAggregator dedup result: %+v", rss)
	}
}

func TestNoFalseSOCKSWarningsAndGroupCyclePruning(t *testing.T) {
	// 1. Clash trojan + http(tls: true) emit ZERO false SOCKS TLS warnings
	clashNoFalseWarn := `
proxies:
  - name: "Trojan TLS"
    type: trojan
    server: tr.example.com
    port: 443
    password: pw1
  - name: "HTTPS Proxy"
    type: http
    server: https.example.com
    port: 443
    tls: true
    username: u
    password: p
`
	clashRes, err := Parse([]byte(clashNoFalseWarn), ParseOptions{
		SourceID:   "clash-tls-ok",
		SourceName: "ClashTLS",
	})
	if err != nil {
		t.Fatalf("Parse Clash trojan+http failed: %v", err)
	}
	if warns := strings.Join(clashRes.Source.ImportWarnings, "\n"); strings.Contains(warns, "是 SOCKS 节点，不支持 TLS，已按不加密导入") {
		t.Fatalf("expected ZERO false SOCKS TLS warnings for Clash trojan/http, got: %v", clashRes.Source.ImportWarnings)
	}

	// 2. Surge https emits ZERO false SOCKS TLS warnings, while socks5-tls still emits it
	surgeMix := `
[Proxy]
Surge HTTPS = https, https.example.com, 443, username=u, password=p
Surge SOCKS TLS = socks5-tls, socks.example.com, 1080, username=u, password=p
`
	surgeRes, err := Parse([]byte(surgeMix), ParseOptions{
		SourceID:   "surge-tls-mix",
		SourceName: "SurgeTLS",
	})
	if err != nil {
		t.Fatalf("Parse Surge https+socks5-tls failed: %v", err)
	}
	if len(surgeRes.Source.ImportWarnings) != 1 || !strings.Contains(surgeRes.Source.ImportWarnings[0], "Surge SOCKS TLS") || !strings.Contains(surgeRes.Source.ImportWarnings[0], "是 SOCKS 节点，不支持 TLS，已按不加密导入") {
		t.Fatalf("expected exactly 1 SOCKS TLS warning only for socks5-tls, got: %v", surgeRes.Source.ImportWarnings)
	}

	// 3. 2-group pure cycle G1 -> G2 -> G1 sanitizes cleanly (drops empty G2 & G1, falls back to valid default group)
	clashPureCycle := `
proxies:
  - name: "Node 1"
    type: ss
    server: node1.example.com
    port: 8388
    cipher: aes-256-gcm
    password: pw1
proxy-groups:
  - name: "G1"
    type: select
    proxies:
      - "G2"
  - name: "G2"
    type: select
    proxies:
      - "G1"
rules:
  - MATCH,G1
`
	pureRes, err := Parse([]byte(clashPureCycle), ParseOptions{
		SourceID:   "clash-pure-cycle",
		SourceName: "PureCycle",
	})
	if err != nil {
		t.Fatalf("Parse Clash 2-group pure cycle failed: %v", err)
	}
	pureLib, _, err := ApplyToLibrary(nil, nil, pureRes)
	if err != nil {
		t.Fatalf("ApplyToLibrary pure cycle failed: %v", err)
	}
	if err := pureLib.Validate(); err != nil {
		t.Fatalf("Library.Validate pure cycle failed: %v", err)
	}

	// 4. 2-group cycle G1 -> [G2, Node 1], G2 -> [G1] prunes G2 from G1 so G1 survives with [Node 1] and validates
	clashPartialCycle := `
proxies:
  - name: "Node 1"
    type: ss
    server: node1.example.com
    port: 8388
    cipher: aes-256-gcm
    password: pw1
proxy-groups:
  - name: "G1"
    type: select
    proxies:
      - "G2"
      - "Node 1"
  - name: "G2"
    type: select
    proxies:
      - "G1"
rules:
  - MATCH,G1
`
	partRes, err := Parse([]byte(clashPartialCycle), ParseOptions{
		SourceID:   "clash-partial-cycle",
		SourceName: "PartialCycle",
	})
	if err != nil {
		t.Fatalf("Parse Clash partial cycle failed: %v", err)
	}
	if len(partRes.Groups) != 1 || partRes.Groups[0].Name != "G1" || len(partRes.Groups[0].Members) != 1 || partRes.Groups[0].Selected != partRes.Lines[0].ID {
		t.Fatalf("expected G1 to survive with [Node 1] and Selected=%q, got %+v", partRes.Lines[0].ID, partRes.Groups)
	}
	// The warning names the groups as the subscription calls them, not by their generated IDs.
	if !slices.Contains(partRes.Source.ImportWarnings, "已自动打破线路组循环引用：「G2」不再包含「G1」") {
		t.Fatalf("expected the cycle warning to name the groups, got %q", partRes.Source.ImportWarnings)
	}
	partLib, _, err := ApplyToLibrary(nil, nil, partRes)
	if err != nil {
		t.Fatalf("ApplyToLibrary partial cycle failed: %v", err)
	}
	if err := partLib.Validate(); err != nil {
		t.Fatalf("Library.Validate partial cycle failed: %v", err)
	}
}

func TestInlineRuleSetNameUsesTargetDisplayName(t *testing.T) {
	// 1. Clash: inline rules targeting a group and a direct line use display names in RuleSet.Name
	// while preserving deterministic RuleSet.ID and ScenarioRule.LineID.
	clashSrcID := "sub-1b02e58a"
	clashYAML := `
proxies:
  - name: "HK Node 1"
    type: ss
    server: hk1.example.com
    port: 8388
    cipher: aes-256-gcm
    password: pw1
proxy-groups:
  - name: "AutoSelect"
    type: url-test
    proxies:
      - "HK Node 1"
rules:
  - DOMAIN-SUFFIX,google.com,AutoSelect
  - DOMAIN,hk.example.com,HK Node 1
  - DOMAIN-SUFFIX,direct.example.com,DIRECT
  - MATCH,AutoSelect
`
	clashRes, err := Parse([]byte(clashYAML), ParseOptions{
		SourceID:   clashSrcID,
		SourceName: "ClashNames",
	})
	if err != nil {
		t.Fatalf("Parse Clash failed: %v", err)
	}
	if len(clashRes.Groups) != 1 || len(clashRes.Lines) != 1 {
		t.Fatalf("expected 1 group and 1 line, got groups=%d lines=%d", len(clashRes.Groups), len(clashRes.Lines))
	}
	clashGroup := clashRes.Groups[0]
	clashLine := clashRes.Lines[0]

	expectedTracker := newStableIDTracker(clashSrcID)
	_ = expectedTracker.lineID(clashLine.Name, string(clashLine.Type))
	_ = expectedTracker.groupID(clashGroup.Name)
	wantRS1ID := expectedTracker.ruleSetID(fmt.Sprintf("%s-1", clashGroup.ID))
	wantRS2ID := expectedTracker.ruleSetID(fmt.Sprintf("%s-2", clashLine.ID))
	wantRS3ID := expectedTracker.ruleSetID(fmt.Sprintf("%s-3", model.LineDirect))

	if len(clashRes.RuleSets) != 3 || len(clashRes.Scenario.Rules) != 3 {
		t.Fatalf("expected 3 inline rule sets and 3 scenario rules, got rs=%d rules=%d", len(clashRes.RuleSets), len(clashRes.Scenario.Rules))
	}
	if clashRes.RuleSets[0].Name != "ClashNames · AutoSelect" || clashRes.RuleSets[0].ID != wantRS1ID || clashRes.Scenario.Rules[0].LineID != clashGroup.ID {
		t.Fatalf("unexpected Clash group rule set: rs=%+v scenRule=%+v wantID=%s wantLineID=%s",
			clashRes.RuleSets[0], clashRes.Scenario.Rules[0], wantRS1ID, clashGroup.ID)
	}
	if clashRes.RuleSets[1].Name != "ClashNames · HK Node 1" || clashRes.RuleSets[1].ID != wantRS2ID || clashRes.Scenario.Rules[1].LineID != clashLine.ID {
		t.Fatalf("unexpected Clash line rule set: rs=%+v scenRule=%+v wantID=%s wantLineID=%s",
			clashRes.RuleSets[1], clashRes.Scenario.Rules[1], wantRS2ID, clashLine.ID)
	}
	if clashRes.RuleSets[2].Name != "ClashNames · 直连" || clashRes.RuleSets[2].ID != wantRS3ID || clashRes.Scenario.Rules[2].LineID != model.LineDirect {
		t.Fatalf("unexpected Clash direct rule set: rs=%+v scenRule=%+v wantID=%s",
			clashRes.RuleSets[2], clashRes.Scenario.Rules[2], wantRS3ID)
	}

	// 2. Surge: inline rules targeting a [Proxy Group] and a [Proxy] use display names in RuleSet.Name
	// while preserving deterministic RuleSet.ID and ScenarioRule.LineID.
	surgeSrcID := "sub-surge-names"
	surgeConf := `
[Proxy]
US Edge = ss, us.example.com, 8388, encrypt-method=aes-256-gcm, password=pw2

[Proxy Group]
ProxyGroup = select, US Edge

[Rule]
DOMAIN-SUFFIX,openai.com,ProxyGroup
DOMAIN,us.example.com,US Edge
FINAL,ProxyGroup
`
	surgeRes, err := Parse([]byte(surgeConf), ParseOptions{
		SourceID:   surgeSrcID,
		SourceName: "SurgeNames",
	})
	if err != nil {
		t.Fatalf("Parse Surge failed: %v", err)
	}
	if len(surgeRes.Groups) != 1 || len(surgeRes.Lines) != 1 {
		t.Fatalf("expected 1 group and 1 line, got groups=%d lines=%d", len(surgeRes.Groups), len(surgeRes.Lines))
	}
	surgeGroup := surgeRes.Groups[0]
	surgeLine := surgeRes.Lines[0]

	surgeTracker := newStableIDTracker(surgeSrcID)
	_ = surgeTracker.lineID(surgeLine.Name, string(surgeLine.Type))
	_ = surgeTracker.groupID(surgeGroup.Name)
	wantSurgeRS1ID := surgeTracker.ruleSetID(fmt.Sprintf("%s-1", surgeGroup.ID))
	wantSurgeRS2ID := surgeTracker.ruleSetID(fmt.Sprintf("%s-2", surgeLine.ID))

	if len(surgeRes.RuleSets) != 2 || len(surgeRes.Scenario.Rules) != 2 {
		t.Fatalf("expected 2 inline rule sets and 2 scenario rules, got rs=%d rules=%d", len(surgeRes.RuleSets), len(surgeRes.Scenario.Rules))
	}
	if surgeRes.RuleSets[0].Name != "SurgeNames · ProxyGroup" || surgeRes.RuleSets[0].ID != wantSurgeRS1ID || surgeRes.Scenario.Rules[0].LineID != surgeGroup.ID {
		t.Fatalf("unexpected Surge group rule set: rs=%+v scenRule=%+v wantID=%s wantLineID=%s",
			surgeRes.RuleSets[0], surgeRes.Scenario.Rules[0], wantSurgeRS1ID, surgeGroup.ID)
	}
	if surgeRes.RuleSets[1].Name != "SurgeNames · US Edge" || surgeRes.RuleSets[1].ID != wantSurgeRS2ID || surgeRes.Scenario.Rules[1].LineID != surgeLine.ID {
		t.Fatalf("unexpected Surge line rule set: rs=%+v scenRule=%+v wantID=%s wantLineID=%s",
			surgeRes.RuleSets[1], surgeRes.Scenario.Rules[1], wantSurgeRS2ID, surgeLine.ID)
	}
}

func TestRefreshRefillsMigratedPureSubscriptionGroupWithoutOwnedPrefix(t *testing.T) {
	// Simulate a library migrated from legacy v2 where line IDs ("line-old-hk", "line-old-jp")
	// and group ID ("group-migrated-proxy", without "<srcSlug>-grp-" prefix) belong 100% to source "legacy-airport".
	lib := &model.Library{
		SchemaVersion: model.CurrentSchemaVersion,
		Sources: []model.Source{
			{ID: "legacy-airport", Name: "Airport", Kind: model.SourceSubscription, URL: "https://sub.example.com/nodes"},
		},
		Lines: []model.Line{
			{ID: "line-old-hk", Name: "Old HK", SourceID: "legacy-airport", Type: model.LineTypeTrojan, Server: "hk1.example.com", ServerPort: 443, CredentialRef: "cred:line-old-hk"},
			{ID: "line-old-jp", Name: "Old JP", SourceID: "legacy-airport", Type: model.LineTypeTrojan, Server: "jp1.example.com", ServerPort: 443, CredentialRef: "cred:line-old-jp"},
		},
		Groups: []model.LineGroup{
			{
				ID:       "group-migrated-proxy",
				Name:     "代理节点",
				Mode:     model.GroupModeSelector,
				Members:  []string{"line-old-hk", "line-old-jp"},
				Selected: "line-old-jp",
			},
		},
		Scenarios: []model.Scenario{
			{
				ID:          "sc-work",
				Name:        "办公",
				FinalLineID: "group-migrated-proxy",
			},
		},
		Settings: model.Settings{
			ActiveScenarioID: "sc-work",
		},
	}
	creds := model.Credentials{
		"cred:line-old-hk": "pw1",
		"cred:line-old-jp": "pw2",
	}

	newSub := []byte(strings.Join([]string{
		"trojan://newpw1@hk2.example.com:443?sni=hk2.example.com#New-HK",
		"trojan://newpw2@sg1.example.com:443?sni=sg1.example.com#New-SG",
	}, "\n"))

	updatedLib, updatedCreds, warnings, err := RefreshWithWarnings(lib, creds, "legacy-airport", newSub)
	if err != nil {
		t.Fatalf("RefreshWithWarnings failed on migrated pure-subscription group: %v", err)
	}
	if len(updatedLib.Groups) != 1 || len(updatedLib.Groups[0].Members) != 2 {
		t.Fatalf("expected group-migrated-proxy refilled with 2 new lines, got %+v", updatedLib.Groups)
	}
	if updatedLib.Scenarios[0].FinalLineID != "group-migrated-proxy" {
		t.Fatalf("expected FinalLineID preserved as group-migrated-proxy, got %q", updatedLib.Scenarios[0].FinalLineID)
	}
	if len(warnings) == 0 {
		t.Fatal("expected warning noting group members were refreshed to latest source nodes")
	}
	if len(updatedCreds) != 2 {
		t.Fatalf("expected 2 refreshed credentials and old ones pruned, got %+v", updatedCreds)
	}
}
