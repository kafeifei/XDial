package subscription

import (
	"slices"
	"strings"
	"testing"

	"github.com/kafeifei/xdial/core/model"
)

func lineOnServer(t *testing.T, lib *model.Library, server string) model.Line {
	t.Helper()
	for _, ln := range lib.Lines {
		if ln.Server == server {
			return ln
		}
	}
	t.Fatalf("no line on %s: %+v", server, lib.Lines)
	return model.Line{}
}

func noRenameClaims(t *testing.T, label string, report MergeReport) {
	t.Helper()
	for _, s := range append(slices.Clone(report.Warnings), report.Notes...) {
		if strings.Contains(s, "改过名") || strings.Contains(s, "你起的名字") {
			t.Errorf("%s: only a node the user renamed may be called renamed: %q", label, s)
		}
	}
}

// Nodes behind one CDN entrance share type, server and port and differ in their transport. A
// migrated node the subscription no longer lists must not be taken for a new node at the same
// entrance; one whose transport matches too is paired, and the user is asked to check.
func TestLegacyEndpointMatchComparesTransportIdentity(t *testing.T) {
	const legacy = `{
  "schema_version": 1,
  "sources": [{"id": "airport", "name": "机场", "kind": "imported"}],
  "lines": [
    {"id": "hk-01", "name": "HK-01", "source_id": "airport", "type": "vmess", "server": "cdn.example.com", "server_port": 443, "credential_ref": "cred:hk-01", "security": "auto", "tls": {"enabled": true}, "transport": {"type": "ws", "path": "/hk", "headers": {"Host": "hk.example.com"}}},
    {"id": "us-01", "name": "US-01", "source_id": "airport", "type": "vmess", "server": "cdn.example.com", "server_port": 443, "credential_ref": "cred:us-01", "security": "auto", "tls": {"enabled": true}, "transport": {"type": "ws", "path": "/us", "headers": {"Host": "us.example.com"}}},
    {"id": "sg-01", "name": "我的新加坡", "source_id": "airport", "type": "vmess", "server": "cdn.example.com", "server_port": 443, "credential_ref": "cred:sg-01", "security": "auto", "enabled": false, "tls": {"enabled": true}, "transport": {"type": "ws", "path": "/sg", "headers": {"Host": "sg.example.com"}}}
  ],
  "groups": [{"id": "proxy", "name": "Proxy", "mode": "selector", "members": ["hk-01", "us-01", "sg-01"], "selected": "hk-01"}],
  "scenarios": [{"id": "sc", "name": "日常", "final_line_id": "us-01"}],
  "settings": {"active_scenario_id": "sc"}
}`
	const sub = `proxies:
  - {name: HK-01, type: vmess, server: cdn.example.com, port: 443, uuid: 11111111-1111-1111-1111-111111111111, alterId: 0, cipher: auto, tls: true, network: ws, ws-opts: {path: /hk, headers: {Host: hk.example.com}}}
  - {name: JP-05, type: vmess, server: cdn.example.com, port: 443, uuid: 11111111-1111-1111-1111-111111111111, alterId: 0, cipher: auto, tls: true, network: ws, ws-opts: {path: /jp, headers: {Host: jp.example.com}}}
  - {name: SG-01, type: vmess, server: cdn.example.com, port: 443, uuid: 11111111-1111-1111-1111-111111111111, alterId: 0, cipher: auto, tls: true, network: ws, ws-opts: {path: /sg, headers: {Host: sg.example.com}}}
proxy-groups:
  - {name: Proxy, type: select, proxies: [HK-01, JP-05, SG-01]}
`
	lib := parseLibForTest(t, legacy)
	creds := model.Credentials{"cred:hk-01": "u", "cred:us-01": "u", "cred:sg-01": "u"}
	out, outCreds, report, err := RefreshWithNotes(lib, creds, "airport", []byte(sub))
	if err != nil {
		t.Fatal(err)
	}
	jp := mustLine(t, out, "JP-05")
	if !jp.IsEnabled() || jp.ID != stableLineIDForTest("airport", "JP-05", model.LineTypeVMess) {
		t.Errorf("JP-05 is a new node: %+v", jp)
	}
	if out.Scenarios[0].FinalLineID == jp.ID {
		t.Errorf("the fallback exit of the removed US-01 must not move to JP-05")
	}
	if !containsWarning(report.Warnings, "原兜底出口「US-01」在订阅里已不存在") {
		t.Errorf("the removed US-01 must be reported: %v", report.Warnings)
	}
	// SG-01: renamed in XDial, same entrance, same transport: paired, kept, and to be checked.
	sg := lineOnServer(t, out, "cdn.example.com")
	for _, ln := range out.Lines {
		if ln.Transport != nil && ln.Transport.Path == "/sg" {
			sg = ln
		}
	}
	if sg.Name != "我的新加坡" || sg.IsEnabled() || sg.ID != stableLineIDForTest("airport", "SG-01", model.LineTypeVMess) {
		t.Errorf("SG-01 must continue 我的新加坡: %+v", sg)
	}
	if !containsWarning(report.Warnings, "从旧版迁移来的节点「我的新加坡」在订阅里没有同名节点，已按类型、服务器、端口（cdn.example.com:443）和传输设置对应到订阅里的「SG-01」") {
		t.Errorf("the endpoint pair must be a warning: %v", report.Warnings)
	}
	if containsWarning(report.Warnings, "US-01」在订阅里没有同名节点") || containsWarning(report.Warnings, "JP-05」，沿用") {
		t.Errorf("US-01 must not be paired with anything: %v", report.Warnings)
	}
	noRenameClaims(t, "cdn", report)
	compileEveryScenario(t, out, outCreds)
}

// The settings lineIdentity compares, and the spellings of one setting it treats alike.
func TestLineIdentityTellsApartNodesBehindOneEntrance(t *testing.T) {
	base := model.Line{Type: model.LineTypeVLESS, Server: "edge.example.com", ServerPort: 443,
		TLS:       &model.TLSOptions{Enabled: true},
		Transport: &model.TransportOptions{Type: "ws"}}
	with := func(edit func(*model.Line)) model.Line {
		ln := base
		tls := *base.TLS
		tr := *base.Transport
		ln.TLS, ln.Transport = &tls, &tr
		edit(&ln)
		return ln
	}
	same := []model.Line{
		with(func(l *model.Line) { l.TLS.ServerName = "EDGE.example.com" }),
		with(func(l *model.Line) { l.Transport.Path = "/" }),
		with(func(l *model.Line) { l.Transport.Headers = map[string]string{"host": "edge.example.com"} }),
		with(func(l *model.Line) { l.Server = "Edge.Example.com" }),
	}
	for i, ln := range same {
		if !sameNode(base, ln) {
			t.Errorf("same[%d] spells the same node differently: %+v", i, ln)
		}
	}
	differ := []model.Line{
		with(func(l *model.Line) { l.TLS.ServerName = "other.example.com" }),
		with(func(l *model.Line) { l.Transport.Path = "/b" }),
		with(func(l *model.Line) { l.Transport.Headers = map[string]string{"Host": "b.example.com"} }),
		with(func(l *model.Line) { l.Transport = &model.TransportOptions{Type: "grpc", ServiceName: "b"} }),
		with(func(l *model.Line) { l.Transport = nil }),
		with(func(l *model.Line) {
			l.TLS.Reality = &model.RealityOptions{Enabled: true, PublicKey: "k", ShortID: "01"}
		}),
		with(func(l *model.Line) { l.Username = "bob" }),
		with(func(l *model.Line) { l.ServerPort = 8443 }),
		with(func(l *model.Line) { l.Type = model.LineTypeVMess }),
	}
	for i, ln := range differ {
		if sameNode(base, ln) {
			t.Errorf("differ[%d] is another node: %+v", i, ln)
		}
	}
	wg := func(addr, key string) model.Line {
		return model.Line{Type: model.LineTypeWireGuard, WireGuard: &model.WireGuardOptions{
			LocalAddress: []string{addr}, Peers: []model.WireGuardPeer{{Server: "wg.example.com", ServerPort: 51820, PublicKey: key}}}}
	}
	if !sameNode(wg("10.0.0.2", "k1"), wg("10.0.0.2/32", "k1")) || sameNode(wg("10.0.0.2", "k1"), wg("10.0.0.3", "k1")) || sameNode(wg("10.0.0.2", "k1"), wg("10.0.0.2", "k2")) {
		t.Errorf("WireGuard nodes are told apart by local address and peer key")
	}
}

const dupNameSubAB = "trojan://pw@a.example.com:443?sni=a.example.com#HK\ntrojan://pw@b.example.com:443?sni=b.example.com#HK\n"

func importDupFixture(t *testing.T, content string) (*model.Library, model.Credentials, string) {
	t.Helper()
	lib, creds, res, _, err := ImportAndApply(nil, nil, []byte(content), ParseOptions{SourceName: "订阅", SourceID: "u"})
	if err != nil {
		t.Fatal(err)
	}
	return lib, creds, res.Source.ID
}

func editLine(lib *model.Library, server string, edit func(*model.Line)) {
	for i := range lib.Lines {
		if lib.Lines[i].Server == server {
			edit(&lib.Lines[i])
		}
	}
}

// Two nodes called HK: the user renamed and disabled the first one, which the provider then removed.
// The second one moves up to the ID the first one had; it must neither get the first one's name nor
// its disabled state, and the user is told that it took the first one's place.
func TestDuplicateNameRemovalDoesNotPassStateToTheOtherNode(t *testing.T) {
	lib, creds, src := importDupFixture(t, dupNameSubAB)
	editLine(lib, "a.example.com", func(ln *model.Line) {
		ln.Name = "HK-A 我改的"
		ln.Enabled = model.BoolPtr(false)
	})
	b := lineOnServer(t, lib, "b.example.com")
	lib.Scenarios = append(lib.Scenarios, model.Scenario{ID: "mine", Name: "我的场景", FinalLineID: b.ID})
	if err := lib.Validate(); err != nil {
		t.Fatal(err)
	}

	out, outCreds, report, err := RefreshWithNotes(lib, creds, src, []byte("trojan://pw@b.example.com:443?sni=b.example.com#HK\n"))
	if err != nil {
		t.Fatal(err)
	}
	if len(out.Lines) != 1 {
		t.Fatalf("one node is left: %+v", out.Lines)
	}
	got := out.Lines[0]
	if got.Server != "b.example.com" || got.Name != "HK" || !got.IsEnabled() {
		t.Errorf("the remaining node keeps its own name and state: %+v", got)
	}
	if out.Scenarios[len(out.Scenarios)-1].FinalLineID != got.ID {
		t.Errorf("what pointed at the remaining node must still point at it: %+v", out.Scenarios)
	}
	for _, sc := range out.Scenarios {
		if sc.FinalLineID == model.LineDirect && sc.ID != "default" {
			t.Errorf("scenario %q fell back to direct although its node is still there", sc.Name)
		}
	}
	if !containsWarning(report.Warnings, "节点「HK-A 我改的」（a.example.com:443）已从订阅中移除；订阅里同名的另一个节点「HK」（b.example.com:443）接替了它在线路组和场景里的位置") ||
		!containsWarning(report.Warnings, "原节点的名字「HK-A 我改的」和停用状态没有转给它，它保持自己原来的设置") {
		t.Errorf("the takeover must be reported: %v", report.Warnings)
	}
	noRenameClaims(t, "removal", report)
	compileEveryScenario(t, out, outCreds)
}

// A node called like an existing one is inserted before it: the existing node keeps its name, its
// disabled state and what points at it, and the inserted one is a new node.
func TestDuplicateNameInsertionKeepsStateWithItsNode(t *testing.T) {
	lib, creds, src := importDupFixture(t, "trojan://pw@a.example.com:443?sni=a.example.com#HK\ntrojan://pw@z.example.com:443?sni=z.example.com#JP\n")
	editLine(lib, "a.example.com", func(ln *model.Line) {
		ln.Name = "我的A"
		ln.Enabled = model.BoolPtr(false)
	})
	a := lineOnServer(t, lib, "a.example.com")
	lib.Groups = append(lib.Groups, model.LineGroup{ID: "pick", Name: "挑选", Mode: model.GroupModeSelector,
		Members: []string{a.ID, lineOnServer(t, lib, "z.example.com").ID}, Selected: lineOnServer(t, lib, "z.example.com").ID})
	if err := lib.Validate(); err != nil {
		t.Fatal(err)
	}

	out, _, report, err := RefreshWithNotes(lib, creds, src, []byte("trojan://pw@c.example.com:443?sni=c.example.com#HK\n"+
		"trojan://pw@a.example.com:443?sni=a.example.com#HK\ntrojan://pw@z.example.com:443?sni=z.example.com#JP\n"))
	if err != nil {
		t.Fatal(err)
	}
	gotA, gotC := lineOnServer(t, out, "a.example.com"), lineOnServer(t, out, "c.example.com")
	if gotA.Name != "我的A" || gotA.IsEnabled() || gotA.ID == a.ID {
		t.Errorf("the existing node keeps its name and state under its shifted ID: %+v", gotA)
	}
	if gotC.Name != "HK" || !gotC.IsEnabled() || gotC.ID != a.ID {
		t.Errorf("the inserted node is new: %+v", gotC)
	}
	pick := groupByID(t, out, "pick")
	if !slices.Contains(pick.Members, gotA.ID) || slices.Contains(pick.Members, gotC.ID) {
		t.Errorf("the user's group must keep pointing at the existing node: %+v", pick)
	}
	if len(report.Warnings) != 0 {
		t.Errorf("nothing was lost: %v", report.Warnings)
	}
	noRenameClaims(t, "insertion", report)
}

// Same-named nodes that swap places keep the user's names and disabled states without a warning; so
// does a node whose name the subscription lists only once when it moves to another server. Same-named
// nodes that all moved to other servers with nothing else to recognize them by are not matched by
// their position: they come in as new nodes and the user is told what was dropped.
func TestDuplicateNameSwapAndMoveKeepState(t *testing.T) {
	lib, creds, src := importDupFixture(t, dupNameSubAB+"trojan://pw@s.example.com:443?sni=s.example.com#SG\n")
	editLine(lib, "a.example.com", func(ln *model.Line) { ln.Name = "我的A"; ln.Enabled = model.BoolPtr(false) })
	editLine(lib, "b.example.com", func(ln *model.Line) { ln.Name = "我的B" })
	editLine(lib, "s.example.com", func(ln *model.Line) { ln.Name = "我的新加坡"; ln.Enabled = model.BoolPtr(false) })

	swapped, _, report, err := RefreshWithNotes(lib, creds, src, []byte(
		"trojan://pw@b.example.com:443?sni=b.example.com#HK\ntrojan://pw@a.example.com:443?sni=a.example.com#HK\ntrojan://pw@s2.example.com:443?sni=s2.example.com#SG\n"))
	if err != nil {
		t.Fatal(err)
	}
	if a := lineOnServer(t, swapped, "a.example.com"); a.Name != "我的A" || a.IsEnabled() {
		t.Errorf("swap: a keeps its state: %+v", a)
	}
	if b := lineOnServer(t, swapped, "b.example.com"); b.Name != "我的B" || !b.IsEnabled() {
		t.Errorf("swap: b keeps its state: %+v", b)
	}
	if s := lineOnServer(t, swapped, "s2.example.com"); s.Name != "我的新加坡" || s.IsEnabled() {
		t.Errorf("a node listed once keeps its state when it moves: %+v", s)
	}
	if len(report.Warnings) != 0 {
		t.Errorf("swap: nothing was lost: %v", report.Warnings)
	}
	noRenameClaims(t, "swap", report)

	moved, _, report, err := RefreshWithNotes(lib, creds, src, []byte(
		"trojan://pw@a2.example.com:443?sni=a2.example.com#HK\ntrojan://pw@b2.example.com:443?sni=b2.example.com#HK\ntrojan://pw@s.example.com:443?sni=s.example.com#SG\n"))
	if err != nil {
		t.Fatal(err)
	}
	for _, server := range []string{"a2.example.com", "b2.example.com"} {
		if ln := lineOnServer(t, moved, server); ln.Name != "HK" || !ln.IsEnabled() {
			t.Errorf("move: %s is a new node and inherits nothing: %+v", server, ln)
		}
	}
	if !containsWarning(report.Warnings, "节点「我的A」（a.example.com:443）已从订阅中移除") || !containsWarning(report.Warnings, "节点「我的B」（b.example.com:443）已从订阅中移除") {
		t.Errorf("move: what was dropped must be reported: %v", report.Warnings)
	}
}
