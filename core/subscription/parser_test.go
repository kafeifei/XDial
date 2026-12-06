package subscription

import (
	"encoding/base64"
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

