package subscription

import (
	"slices"
	"testing"

	"github.com/kafeifei/xdial/core/model"
)

// A renamed migrated node is only matched by its endpoint when that is unique both ways; otherwise
// nothing is guessed and the user is told which node lost its settings.
func TestLegacyLineRemapByEndpointOnlyWhenUnique(t *testing.T) {
	ss := model.LineTypeShadowsocks
	old := []model.Line{
		{ID: "mine", Name: "我的香港", Type: ss, Server: "hk.example.com", ServerPort: 1},
		// Two renamed nodes on one endpoint: neither can be told apart.
		{ID: "a", Name: "甲", Type: ss, Server: "twin.example.com", ServerPort: 1},
		{ID: "b", Name: "乙", Type: ss, Server: "twin.example.com", ServerPort: 1},
		// One renamed node, two subscription nodes on its endpoint.
		{ID: "c", Name: "丙", Type: ss, Server: "shared.example.com", ServerPort: 1},
		// Same endpoint, other type: not the same node.
		{ID: "d", Name: "丁", Type: model.LineTypeTrojan, Server: "jp.example.com", ServerPort: 1},
	}
	fresh := []model.Line{
		{ID: "src-hk", Name: "HK-01", Type: ss, Server: "HK.example.com", ServerPort: 1},
		{ID: "src-twin", Name: "Twin", Type: ss, Server: "twin.example.com", ServerPort: 1},
		{ID: "src-s1", Name: "S1", Type: ss, Server: "shared.example.com", ServerPort: 1},
		{ID: "src-s2", Name: "S2", Type: ss, Server: "shared.example.com", ServerPort: 1},
		{ID: "src-jp", Name: "JP-01", Type: ss, Server: "jp.example.com", ServerPort: 1},
	}
	plan := planLegacyLineRemap("src", old, fresh)
	if !plan.legacy || len(plan.lines) != 1 || plan.lines["mine"] != "src-hk" {
		t.Fatalf("only the unique renamed node may be matched: %+v", plan)
	}
	for _, name := range []string{"甲", "乙", "丙"} {
		if !containsWarning(plan.warnings, "节点「"+name+"」在订阅里没有同名节点") {
			t.Errorf("expected a warning for %s, got %v", name, plan.warnings)
		}
	}
	if containsWarning(plan.warnings, "丁") {
		t.Errorf("a node that is gone is not a problem: %v", plan.warnings)
	}
	// A pair found by server and port only is for the user to check.
	if !containsWarning(plan.warnings, "从旧版迁移来的节点「我的香港」在订阅里没有同名节点，已按类型、服务器、端口（hk.example.com:1）和传输设置对应到订阅里的「HK-01」") {
		t.Errorf("the pair matched by endpoint must be reported: %v", plan.warnings)
	}
}

// A subscription node the user renamed in XDial keeps that name when the subscription is refreshed
// or imported again (its stable ID comes from the subscription's name, which did not change).
func TestRefreshKeepsNameUserGaveSubscriptionNode(t *testing.T) {
	const subURL = "https://sub.example.com/rename.yaml"
	const sub = `proxies:
  - {name: "HK-01", type: ss, server: 1.1.1.1, port: 8388, cipher: aes-256-gcm, password: pw1}
  - {name: "JP-01", type: ss, server: 1.1.1.2, port: 8388, cipher: aes-256-gcm, password: pw2}
`
	lib, creds, res, _, err := ImportAndApply(nil, nil, []byte(sub), ParseOptions{SourceName: "机场", SourceURL: subURL})
	if err != nil {
		t.Fatal(err)
	}
	hk := mustLine(t, lib, "HK-01")
	for i := range lib.Lines {
		if lib.Lines[i].ID == hk.ID {
			lib.Lines[i].Name = "香港主力"
		}
	}
	refreshed, _, report, err := RefreshWithNotes(lib, creds, res.Source.ID, []byte(sub))
	if err != nil {
		t.Fatal(err)
	}
	if got := mustLine(t, refreshed, "香港主力"); got.ID != hk.ID {
		t.Errorf("refresh: the renamed node must keep its ID and name: %+v", got)
	}
	if len(report.Warnings) != 0 {
		t.Errorf("refresh: nothing to warn about: %v", report.Warnings)
	}
	reimported, _, _, _, err := ImportAndApply(lib, creds, []byte(sub), ParseOptions{SourceURL: subURL})
	if err != nil {
		t.Fatal(err)
	}
	if got := mustLine(t, reimported, "香港主力"); got.ID != hk.ID {
		t.Errorf("re-import: the renamed node must keep its ID and name: %+v", got)
	}
}

// A switched-off rule whose exit the refresh removed is kept switched off and pointed at the
// source's own group; one whose exit is still there is not touched even though that node is off.
func TestRefreshRepairsSwitchedOffRuleOnlyWhenItsExitIsGone(t *testing.T) {
	const subURL = "https://sub.example.com/off.yaml"
	const v1 = `proxies:
  - {name: "HK-01", type: ss, server: 1.1.1.1, port: 8388, cipher: aes-256-gcm, password: pw1}
  - {name: "JP-01", type: ss, server: 1.1.1.2, port: 8388, cipher: aes-256-gcm, password: pw2}
  - {name: "US-01", type: ss, server: 1.1.1.3, port: 8388, cipher: aes-256-gcm, password: pw3}
`
	const v2 = `proxies:
  - {name: "HK-01", type: ss, server: 1.1.1.1, port: 8388, cipher: aes-256-gcm, password: pw1}
  - {name: "US-01", type: ss, server: 1.1.1.3, port: 8388, cipher: aes-256-gcm, password: pw3}
`
	lib, creds, res, _, err := ImportAndApply(nil, nil, []byte(v1), ParseOptions{SourceName: "机场", SourceURL: subURL})
	if err != nil {
		t.Fatal(err)
	}
	jp := mustLine(t, lib, "JP-01")
	us := mustLine(t, lib, "US-01")
	for i := range lib.Lines {
		if lib.Lines[i].ID == us.ID {
			lib.Lines[i].Enabled = model.BoolPtr(false)
		}
	}
	lib.RuleSets = append(lib.RuleSets,
		model.RuleSet{ID: "work", Name: "工作", Kind: model.RuleSetInline, Domains: []string{"work.example.com"}},
		model.RuleSet{ID: "home", Name: "家里", Kind: model.RuleSetInline, Domains: []string{"home.example.com"}})
	sc := &lib.Scenarios[0]
	sc.Rules = append([]model.ScenarioRule{
		{RuleSetID: "work", LineID: jp.ID, Enabled: model.BoolPtr(false)},
		{RuleSetID: "home", LineID: us.ID, Enabled: model.BoolPtr(false)},
	}, sc.Rules...)
	if err := lib.Validate(); err != nil {
		t.Fatalf("fixture invalid: %v", err)
	}

	out, outCreds, report, err := RefreshWithNotes(lib, creds, res.Source.ID, []byte(v2))
	if err != nil {
		t.Fatal(err)
	}
	follow := map[string]bool{}
	for _, g := range out.Groups {
		if g.FollowSourceID == res.Source.ID {
			follow[g.ID] = true
		}
	}
	rules := out.Scenarios[0].Rules
	work := rules[slices.IndexFunc(rules, func(r model.ScenarioRule) bool { return r.RuleSetID == "work" })]
	home := rules[slices.IndexFunc(rules, func(r model.ScenarioRule) bool { return r.RuleSetID == "home" })]
	if work.IsEnabled() || !follow[work.LineID] {
		t.Errorf("the rule whose exit is gone must stay off and move to a group of the source %v: %+v", follow, work)
	}
	if home.IsEnabled() || home.LineID != us.ID {
		t.Errorf("the rule whose exit still exists must not change: %+v", home)
	}
	if !containsWarning(report.Warnings, "已关闭的规则「工作」原出口「JP-01」") || !containsWarning(report.Warnings, "规则仍保持关闭") {
		t.Errorf("the redirected switched-off rule must be reported: %v", report.Warnings)
	}
	if containsWarning(report.Warnings, "家里") {
		t.Errorf("the untouched rule must not be reported: %v", report.Warnings)
	}
	compileEveryScenario(t, out, outCreds)
}

func hysteria2Extra(t *testing.T, ln model.Line) (ports []string, interval, intervalMax string) {
	t.Helper()
	if ln.Type != model.LineTypeHysteria2 {
		t.Fatalf("%s is not Hysteria2: %+v", ln.Name, ln)
	}
	ports, _ = ln.Extra["server_ports"].([]string)
	interval, _ = ln.Extra["hop_interval"].(string)
	intervalMax, _ = ln.Extra["hop_interval_max"].(string)
	return
}

// Port hopping is imported wherever sing-box can do it (Hysteria2 from Surge, Clash and URIs) and
// named in a warning where it cannot (Surge TUIC); the settings of a Surge WireGuard section sing-box
// has no counterpart for are named too. The result must be accepted by the engine.
func TestPortHoppingAndWireGuardDNSImport(t *testing.T) {
	surge := `
[Proxy]
Hy Hop = hysteria2, hy.example.com, 443, password=pw, port-hopping="5000-6000;7000", port-hopping-interval=3, download-bandwidth=200, salamander-password=salt
Hy Gecko = hysteria2, hy2.example.com, 443, password=pw, gecko-password=gk
Hy Bad = hysteria2, hy3.example.com, 443, password=pw, port-hopping=abc
TUIC Hop = tuic-v5, tuic.example.com, 443, uuid=1233d11c-15a4-47d3-ade3-48ffca0ce119, password=pw2, port-hopping=5000-6000
WG = wireguard, section-name=wg

[WireGuard wg]
private-key = ` + surgeWGPrivateKey + `
self-ip = 10.0.0.2
dns-server = 10.0.0.1, 1.1.1.1
prefer-ipv6 = true
peer = (public-key = ` + surgeWGPublicKey + `, allowed-ips = 0.0.0.0/0, endpoint = wg.example.com:51820)
`
	lib, creds, res, warnings, err := ImportAndApply(nil, nil, []byte(surge), ParseOptions{SourceName: "Surge"})
	if err != nil {
		t.Fatal(err)
	}
	hop := surgeLineByName(t, res.Lines, "Hy Hop")
	if ports, iv, ivMax := hysteria2Extra(t, hop); !slices.Equal(ports, []string{"5000:6000", "7000:7000"}) || iv != "5s" || ivMax != "" {
		t.Errorf("Surge port-hopping: ports=%v interval=%q max=%q", ports, iv, ivMax)
	}
	if hop.DownMbps != 200 || hop.ObfsType != "salamander" || res.Credentials[hop.ObfsPasswordRef] != "salt" {
		t.Errorf("Surge download-bandwidth / salamander-password: %+v", hop)
	}
	if gecko := surgeLineByName(t, res.Lines, "Hy Gecko"); gecko.ObfsType != "gecko" || res.Credentials[gecko.ObfsPasswordRef] != "gk" {
		t.Errorf("Surge gecko-password: %+v", gecko)
	}
	if bad := surgeLineByName(t, res.Lines, "Hy Bad"); bad.Extra != nil || !containsWarning(warnings, `"Hy Bad" 的端口跳跃设置 "abc" 无法识别`) {
		t.Errorf("an unreadable port-hopping must be named: %+v %v", bad.Extra, warnings)
	}
	if tuic := surgeLineByName(t, res.Lines, "TUIC Hop"); tuic.Extra != nil || !containsWarning(warnings, `Surge TUIC 节点 "TUIC Hop" 设置了端口跳跃（port-hopping=5000-6000），sing-box 的 TUIC 不支持`) {
		t.Errorf("TUIC port hopping must be named: %+v %v", tuic.Extra, warnings)
	}
	if !containsWarning(warnings, `Surge WireGuard 节点 "WG" 的隧道内 DNS（dns-server = 10.0.0.1, 1.1.1.1）sing-box 的 WireGuard 不支持`) ||
		!containsWarning(warnings, `Surge WireGuard 节点 "WG" 的 prefer-ipv6 设置 sing-box 的 WireGuard 不支持`) {
		t.Errorf("ignored WireGuard settings must be named: %v", warnings)
	}
	compileEveryScenario(t, lib, creds)

	clash := `proxies:
  - {name: "Hy Clash", type: hysteria2, server: hy.example.com, ports: "443,20000-30000", hop-interval: "15-45", password: pw}
  - {name: "Hy Clash Int", type: hysteria2, server: hy.example.com, port: 443, ports: "20000-30000", hop-interval: 20, password: pw}
`
	lib, creds, res, warnings, err = ImportAndApply(nil, nil, []byte(clash), ParseOptions{SourceName: "Clash"})
	if err != nil {
		t.Fatal(err)
	}
	c1 := surgeLineByName(t, res.Lines, "Hy Clash")
	if ports, iv, ivMax := hysteria2Extra(t, c1); c1.ServerPort != 443 || !slices.Equal(ports, []string{"443:443", "20000:30000"}) || iv != "15s" || ivMax != "45s" {
		t.Errorf("Clash ports without port / hop-interval range: port=%d ports=%v interval=%q max=%q", c1.ServerPort, ports, iv, ivMax)
	}
	if ports, iv, ivMax := hysteria2Extra(t, surgeLineByName(t, res.Lines, "Hy Clash Int")); !slices.Equal(ports, []string{"20000:30000"}) || iv != "20s" || ivMax != "" {
		t.Errorf("Clash hop-interval number: ports=%v interval=%q max=%q", ports, iv, ivMax)
	}
	if len(warnings) != 0 {
		t.Errorf("nothing to warn about: %v", warnings)
	}
	compileEveryScenario(t, lib, creds)

	uris := "hysteria2://pw@hy.example.com:443,5000-6000/?sni=hy.example.com#Hy%20URI\n" +
		"hy2://pw@hy.example.com:8443?mport=20000-30000&sni=hy.example.com#Hy%20MPort\n"
	lib, creds, res, _, err = ImportAndApply(nil, nil, []byte(uris), ParseOptions{SourceName: "URI"})
	if err != nil {
		t.Fatal(err)
	}
	u1 := surgeLineByName(t, res.Lines, "Hy URI")
	if ports, _, _ := hysteria2Extra(t, u1); u1.ServerPort != 443 || !slices.Equal(ports, []string{"443:443", "5000:6000"}) {
		t.Errorf("URI port list: port=%d ports=%v", u1.ServerPort, ports)
	}
	u2 := surgeLineByName(t, res.Lines, "Hy MPort")
	if ports, _, _ := hysteria2Extra(t, u2); u2.ServerPort != 8443 || !slices.Equal(ports, []string{"20000:30000"}) {
		t.Errorf("URI mport: port=%d ports=%v", u2.ServerPort, ports)
	}
	compileEveryScenario(t, lib, creds)
}
