package compiler

import (
	"encoding/base64"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/kafeifei/xdial/core/model"
	"github.com/sagernet/sing-box/option"
)

const (
	normalizeWGPrivateKey = "YNqHbfBQKaGvzefSSbufuIXQrZTBmIgwQBWO0xbd5FI="
	normalizeWGPublicKey  = "Z1XXLsKYkYxuiYjJIkRvtIKFepCYHTgON+GwPq7SOV4="
)

// compileNormalizeLibrary compiles lib's default scenario after routing every line through it (one
// rule per line, so every line is active), checks the result with a real sing-box instance and
// returns the outbounds and endpoints keyed by tag.
func compileNormalizeLibrary(t *testing.T, lib *model.Library, creds model.Credentials) map[string]map[string]any {
	t.Helper()
	noV6 := false
	res, err := Compile(lib, CompileOptions{ScenarioID: "default", Credentials: creds, HostHasGlobalIPv6: &noV6})
	if err != nil {
		t.Fatalf("compile: %v", err)
	}
	if err := CheckSingBoxConfig(res.SingBoxJSON); err != nil {
		t.Fatalf("the engine refuses the compiled configuration: %v\n%s", err, res.SingBoxJSON)
	}
	byTag := map[string]map[string]any{}
	for _, key := range []string{"outbounds", "endpoints"} {
		if v, ok := res.Config[key]; ok {
			for _, ob := range mustSliceMap(t, v) {
				byTag[ob["tag"].(string)] = ob
			}
		}
	}
	return byTag
}

func normalizeLibrary(lines []model.Line, groups ...model.LineGroup) *model.Library {
	lib := probeTestLibrary(lines...)
	lib.Groups = groups
	target := ""
	if len(groups) > 0 {
		target = groups[0].ID
	} else if len(lines) > 0 {
		target = lines[0].ID
	}
	lib.Scenarios[0].FinalLineID = target
	return lib
}

// A urltest group that tests less often than every 30 minutes (sing-box's default idle_timeout)
// made the engine refuse to start; the compiler now sets idle_timeout = max(30m, interval).
func TestURLTestLongIntervalGetsIdleTimeout(t *testing.T) {
	for _, tc := range []struct {
		interval string
		wantIdle any
	}{
		{"3600s", "3600s"},
		{"2h", "2h"},
		{"600s", nil},
		{"30m", nil},
	} {
		lines := []model.Line{probeGoodTrojan("a"), probeGoodTrojan("b")}
		grp := model.LineGroup{ID: "auto", Name: "Auto", Mode: model.GroupModeURLTest, Members: []string{"a", "b"}, Interval: tc.interval}
		obs := compileNormalizeLibrary(t, normalizeLibrary(lines, grp), probeCreds())
		g := obs["auto"]
		if g["interval"] != tc.interval || g["idle_timeout"] != tc.wantIdle {
			t.Errorf("interval %s: compiled interval=%v idle_timeout=%v, want idle_timeout=%v", tc.interval, g["interval"], g["idle_timeout"], tc.wantIdle)
		}
		if idle, ok := g["idle_timeout"].(string); ok {
			id, _ := parseEngineDuration(idle)
			iv, _ := parseEngineDuration(tc.interval)
			if id < iv || id < 30*time.Minute {
				t.Errorf("idle_timeout %s must be >= max(30m, interval %s)", idle, tc.interval)
			}
		}
	}
}

// The configuration check now also catches what sing-box only checks when the box starts.
func TestCheckSingBoxConfigRejectsURLTestIntervalAboveIdleTimeout(t *testing.T) {
	raw := `{"outbounds":[{"type":"direct","tag":"d"},{"type":"urltest","tag":"auto","outbounds":["d"],"interval":"1h"}]}`
	err := CheckSingBoxConfig([]byte(raw))
	if err == nil || !strings.Contains(err.Error(), "idle_timeout") {
		t.Fatalf("expected the interval/idle_timeout start-time error, got %v", err)
	}
	ok := `{"outbounds":[{"type":"direct","tag":"d"},{"type":"urltest","tag":"auto","outbounds":["d"],"interval":"1h","idle_timeout":"1h"}]}`
	if err := CheckSingBoxConfig([]byte(ok)); err != nil {
		t.Fatalf("interval == idle_timeout must pass: %v", err)
	}
}

func TestCheckSingBoxConfigNegativeIntervals(t *testing.T) {
	const group = `{"outbounds":[{"type":"direct","tag":"d"},{"type":"urltest","tag":"auto","outbounds":["d"],"interval":"-1s"}]}`
	if err := CheckSingBoxConfig([]byte(group)); err == nil || !strings.Contains(err.Error(), "测速间隔不能为负数") {
		t.Fatalf("negative URLTest interval must be rejected before the first connection: %v", err)
	}
	for _, interval := range []string{"0", "0s", "3m"} {
		if err := CheckSingBoxConfig([]byte(strings.Replace(group, "-1s", interval, 1))); err != nil {
			t.Errorf("URLTest interval %q must remain valid: %v", interval, err)
		}
	}
	// NewRemoteRuleSet maps every non-positive interval to 24 hours.
	const remote = `{"route":{"rule_set":[{"type":"remote","tag":"r","url":"https://example.org/test.srs","update_interval":"-1s"}]}}`
	if err := CheckSingBoxConfig([]byte(remote)); err != nil {
		t.Fatalf("remote ruleset must retain its default update interval: %v", err)
	}
}

// WireGuard local addresses and allowed IPs may be bare addresses in the library; sing-box only
// reads prefixes.
func TestWireGuardBareAddressesBecomeHostPrefixes(t *testing.T) {
	wg := model.Line{
		ID: "wg", Type: model.LineTypeWireGuard,
		WireGuard: &model.WireGuardOptions{
			LocalAddress:  []string{"10.0.0.2", "fd00::2", "10.9.0.1/24"},
			PrivateKeyRef: "wgkey",
			Peers: []model.WireGuardPeer{{
				Server: "wg.example.com", ServerPort: 51820, PublicKey: normalizeWGPublicKey,
				AllowedIPs: []string{"192.168.1.1", "10.0.0.0/8", "2001:db8::1"},
			}},
		},
	}
	creds := model.Credentials{"wgkey": normalizeWGPrivateKey}
	ep := compileNormalizeLibrary(t, normalizeLibrary([]model.Line{wg}), creds)["wg"]
	if got, want := ep["address"], []string{"10.0.0.2/32", "fd00::2/128", "10.9.0.1/24"}; !slices.Equal(got.([]string), want) {
		t.Errorf("address = %v, want %v", got, want)
	}
	peers := mustSliceMap(t, ep["peers"])
	if got, want := peers[0]["allowed_ips"], []string{"192.168.1.1/32", "10.0.0.0/8", "2001:db8::1/128"}; !slices.Equal(got.([]string), want) {
		t.Errorf("allowed_ips = %v, want %v", got, want)
	}
}

// Shadowsocks ciphers and the TUIC UDP relay mode are matched case-sensitively by sing-box.
func TestShadowsocksMethodAndTUICRelayModeAreLowerCased(t *testing.T) {
	lines := []model.Line{
		{ID: "ss", Type: model.LineTypeShadowsocks, Server: "ss.example.com", ServerPort: 8388, Method: "AES-256-GCM", CredentialRef: "pw"},
		{ID: "tuic", Type: model.LineTypeTUIC, Server: "tuic.example.com", ServerPort: 443, UUID: probeTestUUID, CredentialRef: "pw", UDPRelayMode: "QUIC", TLS: &model.TLSOptions{Enabled: true, ALPN: []string{"h3"}}},
	}
	lib := normalizeLibrary(lines)
	lib.Scenarios[0].FinalLineID = model.LineDirect
	lib.RuleSets = []model.RuleSet{{ID: "rs", Name: "RS", Kind: model.RuleSetInline, Domains: []string{"a.example.com"}}}
	lib.Scenarios[0].Rules = []model.ScenarioRule{{RuleSetID: "rs", LineID: "ss"}, {RuleSetID: "rs", LineID: "tuic"}}
	obs := compileNormalizeLibrary(t, lib, probeCreds())
	if got := obs["ss"]["method"]; got != "aes-256-gcm" {
		t.Errorf("ss method = %v, want aes-256-gcm", got)
	}
	if got := obs["tuic"]["udp_relay_mode"]; got != "quic" {
		t.Errorf("tuic udp_relay_mode = %v, want quic", got)
	}
}

// sing-box refuses a REALITY client without uTLS; a REALITY line without a fingerprint gets Chrome,
// like Xray-core. An explicit fingerprint is kept and plain TLS is left alone.
func TestRealityWithoutFingerprintDefaultsToChrome(t *testing.T) {
	raw, _ := base64.StdEncoding.DecodeString(normalizeWGPublicKey)
	publicKey := base64.RawURLEncoding.EncodeToString(raw)
	reality := func(fp string) *model.TLSOptions {
		return &model.TLSOptions{Enabled: true, ServerName: "www.apple.com", UTLSFingerprint: fp, Reality: &model.RealityOptions{Enabled: true, PublicKey: publicKey, ShortID: "01ab"}}
	}
	lines := []model.Line{
		{ID: "r-none", Type: model.LineTypeVLESS, Server: "r.example.com", ServerPort: 443, CredentialRef: "uuid", TLS: reality("")},
		{ID: "r-firefox", Type: model.LineTypeVLESS, Server: "r.example.com", ServerPort: 443, CredentialRef: "uuid", TLS: reality("firefox")},
		{ID: "plain", Type: model.LineTypeVLESS, Server: "p.example.com", ServerPort: 443, CredentialRef: "uuid", TLS: &model.TLSOptions{Enabled: true}},
	}
	lib := normalizeLibrary(lines)
	lib.Scenarios[0].FinalLineID = model.LineDirect
	lib.RuleSets = []model.RuleSet{{ID: "rs", Name: "RS", Kind: model.RuleSetInline, Domains: []string{"a.example.com"}}}
	for _, ln := range lines {
		lib.Scenarios[0].Rules = append(lib.Scenarios[0].Rules, model.ScenarioRule{RuleSetID: "rs", LineID: ln.ID})
	}
	obs := compileNormalizeLibrary(t, lib, probeCreds())
	fingerprint := func(tag string) any {
		tlsCfg, _ := obs[tag]["tls"].(map[string]any)
		utls, _ := tlsCfg["utls"].(map[string]any)
		return utls["fingerprint"]
	}
	if got := fingerprint("r-none"); got != "chrome" {
		t.Errorf("REALITY without fingerprint: utls = %v, want chrome", got)
	}
	if got := fingerprint("r-firefox"); got != "firefox" {
		t.Errorf("explicit fingerprint must be kept, got %v", got)
	}
	if got := fingerprint("plain"); got != nil {
		t.Errorf("plain TLS must not get uTLS, got %v", got)
	}
}

func TestRealityShortIDBoundAppliesOnlyToEnabledClients(t *testing.T) {
	// Exercise the preflight directly, independently of the engine's TLS decoder.
	reality := &option.OutboundRealityOptions{Enabled: true}
	tls := &option.OutboundTLSOptions{Enabled: true, Reality: reality}
	out := &option.TrojanOutboundOptions{}
	out.ReplaceOutboundTLSOptions(tls)
	options := option.Options{Outbounds: []option.Outbound{{Type: "trojan", Options: out}}}
	for _, id := range []string{"", "01", "0123456789ABCDEF"} {
		reality.ShortID = id
		if err := checkStartTimeConstraints(options); err != nil {
			t.Fatalf("valid %d-character short ID rejected: %v", len(id), err)
		}
	}
	reality.ShortID = strings.Repeat("ab", 9)
	if err := checkStartTimeConstraints(options); err == nil || !strings.Contains(err.Error(), "Short ID") {
		t.Fatalf("expected a short ID length error, got %v", err)
	}
	reality.Enabled = false
	if err := checkStartTimeConstraints(options); err != nil {
		t.Fatalf("disabled REALITY must ignore its short ID: %v", err)
	}
	reality.Enabled, tls.Enabled = true, false
	if err := checkStartTimeConstraints(options); err != nil {
		t.Fatalf("disabled TLS must ignore REALITY options: %v", err)
	}
}

func TestNormalizeWireGuardPrefixesKeepsUnknownValues(t *testing.T) {
	got := NormalizeWireGuardPrefixes([]string{" 1.2.3.4 ", "fe80::1%en0", "not-an-ip"})
	want := []string{"1.2.3.4/32", "fe80::1%en0", "not-an-ip"}
	if !slices.Equal(got, want) {
		t.Errorf("NormalizeWireGuardPrefixes = %v, want %v", got, want)
	}
}
