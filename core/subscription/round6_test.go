package subscription

import (
	"fmt"
	"slices"
	"strings"
	"testing"

	"github.com/kafeifei/xdial/core/compiler"
	"github.com/kafeifei/xdial/core/model"
)

func trojanURI(password, server, sni, name string) string {
	return fmt.Sprintf("trojan://%s@%s:443?sni=%s#%s\n", password, server, sni, name)
}

// dupFixtureWithRefs imports content, applies the edits (by server) and gives every line a place the
// user cares about: a group of their own listing all of them and a scenario per enabled line.
func dupFixtureWithRefs(t *testing.T, content string, edits map[string]func(*model.Line)) (*model.Library, model.Credentials, string) {
	t.Helper()
	lib, creds, src := importDupFixture(t, content)
	for server, edit := range edits {
		editLine(lib, server, edit)
	}
	var members []string
	for i, ln := range lib.Lines {
		members = append(members, ln.ID)
		if ln.IsEnabled() {
			id := "to-" + ln.Server
			if slices.ContainsFunc(lib.Scenarios, func(sc model.Scenario) bool { return sc.ID == id }) {
				id = fmt.Sprintf("%s-%d", id, i)
			}
			lib.Scenarios = append(lib.Scenarios, model.Scenario{ID: id, Name: "场景->" + ln.Name, FinalLineID: ln.ID})
		}
	}
	lib.Groups = append(lib.Groups, model.LineGroup{ID: "pick", Name: "挑选", Mode: model.GroupModeSelector, Members: members, Selected: members[len(members)-1]})
	if err := lib.Validate(); err != nil {
		t.Fatal(err)
	}
	return lib, creds, src
}

func scenarioExit(t *testing.T, lib *model.Library, id string) string {
	t.Helper()
	for _, sc := range lib.Scenarios {
		if sc.ID == id {
			return sc.FinalLineID
		}
	}
	t.Fatalf("scenario %s not found", id)
	return ""
}

func expectNewNode(t *testing.T, label string, lib *model.Library, server string) {
	t.Helper()
	if ln := lineOnServer(t, lib, server); ln.Name != "HK" || !ln.IsEnabled() {
		t.Errorf("%s: %s is a new node: enabled, called like in the subscription, nothing inherited: %+v", label, server, ln)
	}
}

// Three nodes called HK, renamed by the user, B disabled. The provider changes one of them in part
// while inserting, removing or reordering others: every node that can be recognized by one property
// that is unique among them keeps the user's name, disabled state and references.
func TestDuplicateNamesPartlyChangedNodesAreRecognized(t *testing.T) {
	sub := trojanURI("pw", "a.example.com", "a.example.com", "HK") + trojanURI("pw", "b.example.com", "b.example.com", "HK") + trojanURI("pw", "c.example.com", "c.example.com", "HK")
	edits := map[string]func(*model.Line){
		"a.example.com": func(l *model.Line) { l.Name = "我的A" },
		"b.example.com": func(l *model.Line) { l.Name = "我的B"; l.Enabled = model.BoolPtr(false) },
		"c.example.com": func(l *model.Line) { l.Name = "我的C" },
	}
	lib, creds, src := dupFixtureWithRefs(t, sub, edits)

	// A node is inserted in front and B's SNI changes: B is recognized by its server.
	out, outCreds, report, err := RefreshWithNotes(lib, creds, src, []byte(trojanURI("pw", "n.example.com", "n.example.com", "HK")+
		trojanURI("pw", "a.example.com", "a.example.com", "HK")+trojanURI("pw", "b.example.com", "b-new.example.com", "HK")+trojanURI("pw", "c.example.com", "c.example.com", "HK")))
	if err != nil {
		t.Fatal(err)
	}
	if b := lineOnServer(t, out, "b.example.com"); b.Name != "我的B" || b.IsEnabled() || b.TLS.ServerName != "b-new.example.com" {
		t.Errorf("insert + SNI: B keeps its state and takes the new SNI: %+v", b)
	}
	if a, c := lineOnServer(t, out, "a.example.com"), lineOnServer(t, out, "c.example.com"); a.Name != "我的A" || c.Name != "我的C" ||
		scenarioExit(t, out, "to-a.example.com") != a.ID || scenarioExit(t, out, "to-c.example.com") != c.ID {
		t.Errorf("insert + SNI: A and C keep their names and scenarios: %+v %+v", a, c)
	}
	expectNewNode(t, "insert + SNI", out, "n.example.com")
	if pick := groupByID(t, out, "pick"); slices.Contains(pick.Members, lineOnServer(t, out, "n.example.com").ID) || len(pick.Members) != 3 {
		t.Errorf("insert + SNI: the user's group keeps exactly A, B and C: %+v", pick)
	}
	if len(report.Warnings) != 0 {
		t.Errorf("insert + SNI: nothing was lost: %v", report.Warnings)
	}
	compileEveryScenario(t, out, outCreds)

	// B leaves and C's SNI changes: C is recognized; B's place goes to C, named as the user knows it.
	out, _, report, err = RefreshWithNotes(lib, creds, src, []byte(trojanURI("pw", "a.example.com", "a.example.com", "HK")+trojanURI("pw", "c.example.com", "c-new.example.com", "HK")))
	if err != nil {
		t.Fatal(err)
	}
	c := lineOnServer(t, out, "c.example.com")
	if c.Name != "我的C" || !c.IsEnabled() || scenarioExit(t, out, "to-c.example.com") != c.ID {
		t.Errorf("remove + SNI: C keeps its name and scenario: %+v", c)
	}
	if containsWarning(report.Warnings, "我的C」在订阅里已不存在") {
		t.Errorf("remove + SNI: C is still there: %v", report.Warnings)
	}
	if !containsWarning(report.Warnings, "节点「我的B」（b.example.com:443）已从订阅中移除；订阅里同名的另一个节点「我的C」（c.example.com:443）接替了它") ||
		!containsWarning(report.Warnings, "它保持自己原来的设置") {
		t.Errorf("remove + SNI: the takeover must name C as the user knows it: %v", report.Warnings)
	}

	// The list is reversed: every node keeps its own state.
	out, _, report, err = RefreshWithNotes(lib, creds, src, []byte(trojanURI("pw", "c.example.com", "c.example.com", "HK")+
		trojanURI("pw", "b.example.com", "b.example.com", "HK")+trojanURI("pw", "a.example.com", "a.example.com", "HK")))
	if err != nil {
		t.Fatal(err)
	}
	for server, name := range map[string]string{"a.example.com": "我的A", "b.example.com": "我的B", "c.example.com": "我的C"} {
		if ln := lineOnServer(t, out, server); ln.Name != name || ln.IsEnabled() == (server == "b.example.com") {
			t.Errorf("reversed: %s keeps its state: %+v", server, ln)
		}
	}
	if len(report.Warnings) != 0 {
		t.Errorf("reversed: nothing was lost: %v", report.Warnings)
	}
}

// One HK leaves and another one comes in: whether the newcomer is appended or prepended, it is a new
// node and inherits nothing of the one that left.
func TestDuplicateNamesNewcomerInheritsNothing(t *testing.T) {
	sub := trojanURI("pw", "a.example.com", "a.example.com", "HK") + trojanURI("pw", "b.example.com", "b.example.com", "HK")
	lib, creds, src := dupFixtureWithRefs(t, sub, map[string]func(*model.Line){
		"b.example.com": func(l *model.Line) { l.Name = "我的B"; l.Enabled = model.BoolPtr(false) },
	})
	for label, content := range map[string]string{
		"appended":  trojanURI("pw", "a.example.com", "a.example.com", "HK") + trojanURI("pw", "n.example.com", "n.example.com", "HK"),
		"prepended": trojanURI("pw", "n.example.com", "n.example.com", "HK") + trojanURI("pw", "a.example.com", "a.example.com", "HK"),
	} {
		out, _, report, err := RefreshWithNotes(lib, creds, src, []byte(content))
		if err != nil {
			t.Fatal(err)
		}
		expectNewNode(t, label, out, "n.example.com")
		if a := lineOnServer(t, out, "a.example.com"); a.Name != "HK" || !a.IsEnabled() || scenarioExit(t, out, "to-a.example.com") != a.ID {
			t.Errorf("%s: A is unchanged: %+v", label, a)
		}
		if !containsWarning(report.Warnings, "节点「我的B」（b.example.com:443）已从订阅中移除") {
			t.Errorf("%s: B's removal must be reported: %v", label, report.Warnings)
		}
	}
}

// Same-named nodes that differ only in their password: when one leaves, the other keeps its own
// name and scenario, and nothing claims the one that is still there is gone.
func TestDuplicateNamesToldApartBySecret(t *testing.T) {
	lib, creds, src := dupFixtureWithRefs(t, trojanURI("pw1", "a.example.com", "a.example.com", "HK")+trojanURI("pw2", "a.example.com", "a.example.com", "HK"), nil)
	second := lib.Lines[1]
	lib.Lines[1].Name = "我的第二个"
	lib.Groups = append(lib.Groups, model.LineGroup{ID: "only-second", Name: "第二个", Mode: model.GroupModeSelector, Members: []string{second.ID}, Selected: second.ID})

	out, _, report, err := RefreshWithNotes(lib, creds, src, []byte(trojanURI("pw2", "a.example.com", "a.example.com", "HK")))
	if err != nil {
		t.Fatal(err)
	}
	if len(out.Lines) != 1 || out.Lines[0].Name != "我的第二个" {
		t.Fatalf("the second node keeps its name: %+v", out.Lines)
	}
	if g := groupByID(t, out, "only-second"); len(g.Members) != 1 || g.Members[0] != out.Lines[0].ID {
		t.Errorf("what pointed at the second node still does: %+v", g)
	}
	if containsWarning(report.Warnings, "我的第二个」在订阅里已不存在") || !containsWarning(report.Warnings, "接替了它") || !containsWarning(report.Warnings, "「我的第二个」（a.example.com:443）接替") {
		t.Errorf("only the first node left: %v", report.Warnings)
	}
}

// Nodes the provider moved to new addresses are still recognized when one property stays unique:
// the SNI behind rotated IPs, or a password of their own.
func TestDuplicateNamesRecognizedByIdentityOrSecretAfterMove(t *testing.T) {
	lib, creds, src := dupFixtureWithRefs(t, trojanURI("pw", "1.1.1.1", "a.cdn.example.com", "HK")+trojanURI("pw", "1.1.1.2", "b.cdn.example.com", "HK"), map[string]func(*model.Line){
		"1.1.1.1": func(l *model.Line) { l.Name = "我的A" },
		"1.1.1.2": func(l *model.Line) { l.Name = "我的B"; l.Enabled = model.BoolPtr(false) },
	})
	out, _, report, err := RefreshWithNotes(lib, creds, src, []byte(trojanURI("pw", "2.2.2.2", "b.cdn.example.com", "HK")+trojanURI("pw", "2.2.2.1", "a.cdn.example.com", "HK")))
	if err != nil {
		t.Fatal(err)
	}
	if a, b := lineOnServer(t, out, "2.2.2.1"), lineOnServer(t, out, "2.2.2.2"); a.Name != "我的A" || !a.IsEnabled() || b.Name != "我的B" || b.IsEnabled() {
		t.Errorf("by SNI: %+v %+v", a, b)
	}
	if len(report.Warnings) != 0 {
		t.Errorf("by SNI: nothing was lost: %v", report.Warnings)
	}

	lib, creds, src = dupFixtureWithRefs(t, trojanURI("pwa", "a.example.com", "a.example.com", "HK")+trojanURI("pwb", "b.example.com", "b.example.com", "HK"), map[string]func(*model.Line){
		"a.example.com": func(l *model.Line) { l.Name = "我的A" },
		"b.example.com": func(l *model.Line) { l.Name = "我的B"; l.Enabled = model.BoolPtr(false) },
	})
	out, _, report, err = RefreshWithNotes(lib, creds, src, []byte(trojanURI("pwb", "b2.example.com", "b2.example.com", "HK")+trojanURI("pwa", "a2.example.com", "a2.example.com", "HK")))
	if err != nil {
		t.Fatal(err)
	}
	if a, b := lineOnServer(t, out, "a2.example.com"), lineOnServer(t, out, "b2.example.com"); a.Name != "我的A" || !a.IsEnabled() || b.Name != "我的B" || b.IsEnabled() {
		t.Errorf("by secret: %+v %+v", a, b)
	}
	if len(report.Warnings) != 0 {
		t.Errorf("by secret: nothing was lost: %v", report.Warnings)
	}
	// Without the old secrets (a CLI run without a credentials file) nothing is guessed.
	out, _, report, err = RefreshWithNotes(lib, nil, src, []byte(trojanURI("pwb", "b2.example.com", "b2.example.com", "HK")+trojanURI("pwa", "a2.example.com", "a2.example.com", "HK")))
	if err != nil {
		t.Fatal(err)
	}
	expectNewNode(t, "no old secrets", out, "a2.example.com")
	expectNewNode(t, "no old secrets", out, "b2.example.com")
	if !containsWarning(report.Warnings, "节点「我的B」（b.example.com:443）已从订阅中移除") {
		t.Errorf("no old secrets: the dropped nodes must be reported: %v", report.Warnings)
	}
}

// A migrated node the user renamed whose Host the provider changed since: it shares type, server and
// port with nodes of the subscription but nothing confirms which one it is. It is dropped and the user
// is told exactly that, the group whose selection it was says so too, and the summary no longer
// claims everything was kept.
func TestLegacyRenamedNodeWithChangedTransportIsReported(t *testing.T) {
	const legacy = `{
  "schema_version": 1,
  "sources": [{"id": "airport", "name": "机场", "kind": "imported"}],
  "lines": [
    {"id": "hk-01", "name": "HK-01", "source_id": "airport", "type": "vmess", "server": "cdn.example.com", "server_port": 443, "credential_ref": "cred:hk-01", "security": "auto", "tls": {"enabled": true}, "transport": {"type": "ws", "path": "/hk", "headers": {"Host": "hk.example.com"}}},
    {"id": "sg-01", "name": "我的新加坡", "source_id": "airport", "type": "vmess", "server": "cdn.example.com", "server_port": 443, "credential_ref": "cred:sg-01", "security": "auto", "enabled": false, "tls": {"enabled": true}, "transport": {"type": "ws", "path": "/sg", "headers": {"Host": "sg.example.com"}}}
  ],
  "groups": [{"id": "proxy", "name": "Proxy", "mode": "selector", "members": ["hk-01", "sg-01"], "selected": "sg-01"}],
  "scenarios": [{"id": "sc", "name": "日常", "final_line_id": "hk-01"}, {"id": "sc2", "name": "新加坡", "final_line_id": "proxy"}],
  "settings": {"active_scenario_id": "sc"}
}`
	const sub = `proxies:
  - {name: HK-01, type: vmess, server: cdn.example.com, port: 443, uuid: 11111111-1111-1111-1111-111111111111, alterId: 0, cipher: auto, tls: true, network: ws, ws-opts: {path: /hk, headers: {Host: hk.example.com}}}
  - {name: SG-01, type: vmess, server: cdn.example.com, port: 443, uuid: 11111111-1111-1111-1111-111111111111, alterId: 0, cipher: auto, tls: true, network: ws, ws-opts: {path: /sg, headers: {Host: sg2.example.com}}}
proxy-groups:
  - {name: Proxy, type: select, proxies: [HK-01, SG-01]}
`
	out, outCreds, report, err := RefreshWithNotes(parseLibForTest(t, legacy), model.Credentials{"cred:hk-01": "u", "cred:sg-01": "u"}, "airport", []byte(sub))
	if err != nil {
		t.Fatal(err)
	}
	if sg := mustLine(t, out, "SG-01"); !sg.IsEnabled() {
		t.Errorf("SG-01 comes in as a new node: %+v", sg)
	}
	if !containsWarning(report.Warnings, "从旧版迁移来的节点「我的新加坡」（cdn.example.com:443）在订阅里找不到可以确认的对应节点") ||
		!containsWarning(report.Warnings, "已按移除处理") || !containsWarning(report.Warnings, "上的「SG-01」作为新节点加入") {
		t.Errorf("the dropped node must be reported: %v", report.Warnings)
	}
	if !containsWarning(report.Warnings, "线路组「Proxy」原来选中的「我的新加坡」在订阅里已不存在，已改选「HK-01」") {
		t.Errorf("the changed selection must be reported: %v", report.Warnings)
	}
	if containsWarning(report.Notes, "均已保留") || !containsWarning(report.Notes, "另有 1 个旧版节点在订阅里没有对应的节点，已按移除处理") {
		t.Errorf("the summary must not claim everything was kept: %v", report.Notes)
	}
	compileEveryScenario(t, out, outCreds)
}

// Clash tfo / mptcp / udp: false and Surge tfo / udp-relay=false reach the engine as tcp_fast_open,
// tcp_multi_path and network "tcp"; protocols they do not concern are left alone.
func TestNodeSwitchesImport(t *testing.T) {
	clash := `proxies:
  - {name: T, type: trojan, server: t.example.com, port: 443, password: pw, tfo: true, mptcp: true, udp: false}
  - {name: S, type: ss, server: s.example.com, port: 8388, cipher: aes-256-gcm, password: pw, udp: false}
  - {name: S-UDP, type: ss, server: s2.example.com, port: 8388, cipher: aes-256-gcm, password: pw}
  - {name: V, type: vmess, server: v.example.com, port: 443, uuid: 11111111-1111-1111-1111-111111111111, alterId: 0, cipher: auto, tfo: "true", udp: "false"}
  - {name: A, type: anytls, server: a.example.com, port: 443, password: pw, tfo: true, mptcp: true}
  - {name: H, type: hysteria2, server: h.example.com, port: 443, password: pw, tfo: true, mptcp: true}
`
	lib, creds, res, warnings, err := ImportAndApply(nil, nil, []byte(clash), ParseOptions{SourceName: "Clash"})
	if err != nil {
		t.Fatal(err)
	}
	check := func(label string, ln model.Line, tfo, mptcp bool, network string) {
		t.Helper()
		if gotTFO, _ := ln.Extra["tcp_fast_open"].(bool); gotTFO != tfo {
			t.Errorf("%s: tcp_fast_open = %v, want %v", label, gotTFO, tfo)
		}
		if gotMPTCP, _ := ln.Extra["tcp_multi_path"].(bool); gotMPTCP != mptcp {
			t.Errorf("%s: tcp_multi_path = %v, want %v", label, gotMPTCP, mptcp)
		}
		if ln.Network != network {
			t.Errorf("%s: network = %q, want %q", label, ln.Network, network)
		}
	}
	check("Clash trojan", surgeLineByName(t, res.Lines, "T"), true, true, "tcp")
	check("Clash ss udp:false", surgeLineByName(t, res.Lines, "S"), false, false, "tcp")
	check("Clash ss without udp", surgeLineByName(t, res.Lines, "S-UDP"), false, false, "")
	check("Clash vmess", surgeLineByName(t, res.Lines, "V"), true, false, "tcp")
	check("Clash anytls", surgeLineByName(t, res.Lines, "A"), false, true, "")
	check("Clash hysteria2", surgeLineByName(t, res.Lines, "H"), false, false, "")
	if !containsWarning(warnings, `Clash 节点 "A" 开启了 TCP 快速打开（TFO），AnyTLS 与它不兼容，已忽略这一项`) {
		t.Errorf("AnyTLS tfo must be reported: %v", warnings)
	}
	compileEveryScenario(t, lib, creds)

	surge := `
[Proxy]
T = trojan, t.example.com, 443, password=pw, tfo=true
S = ss, s.example.com, 8388, encrypt-method=aes-256-gcm, password=pw, udp-relay=false, tfo=true
K = socks5, k.example.com, 1080, user, pass, udp-relay=false
V = vmess, v.example.com, 443, username=11111111-1111-1111-1111-111111111111, udp-relay=false
`
	lib, creds, res, _, err = ImportAndApply(nil, nil, []byte(surge), ParseOptions{SourceName: "Surge"})
	if err != nil {
		t.Fatal(err)
	}
	check("Surge trojan", surgeLineByName(t, res.Lines, "T"), true, false, "")
	check("Surge ss", surgeLineByName(t, res.Lines, "S"), true, false, "tcp")
	check("Surge socks5", surgeLineByName(t, res.Lines, "K"), false, false, "tcp")
	// Surge relays VMess UDP whatever udp-relay says.
	check("Surge vmess", surgeLineByName(t, res.Lines, "V"), false, false, "")
	compileEveryScenario(t, lib, creds)
}

// sing-box (sing-quic's ParsePorts) only takes "start:end" entries in server_ports: a single port is
// stored as "443:443" because the engine refuses a bare "443".
func TestHysteria2SinglePortStaysARange(t *testing.T) {
	lib, creds, res, _, err := ImportAndApply(nil, nil, []byte("proxies:\n  - {name: Hy, type: hysteria2, server: hy.example.com, port: 443, ports: \"443,5000-6000\", password: pw}\n"), ParseOptions{SourceName: "P"})
	if err != nil {
		t.Fatal(err)
	}
	if ports, _ := res.Lines[0].Extra["server_ports"].([]string); !slices.Equal(ports, []string{"443:443", "5000:6000"}) {
		t.Fatalf("server_ports = %v", ports)
	}
	compileEveryScenario(t, lib, creds)

	for i := range lib.Lines {
		lib.Lines[i].Extra["server_ports"] = []string{"443"}
	}
	noV6 := false
	refused := false
	for _, sc := range lib.Scenarios {
		out, err := compiler.Compile(lib, compiler.CompileOptions{ScenarioID: sc.ID, Credentials: creds, HostHasGlobalIPv6: &noV6})
		if err != nil {
			t.Fatal(err)
		}
		if err := compiler.CheckCompiledConfigIsolated(out); err != nil && strings.Contains(err.Error(), "bad port range") {
			refused = true
		}
	}
	if !refused {
		t.Errorf("the engine now takes a bare port; the range form is no longer needed")
	}
}
