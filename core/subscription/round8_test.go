package subscription

import (
	"encoding/base64"
	"strings"
	"testing"

	"github.com/kafeifei/xdial/core/model"
)

// Two lines of the user's own (one enabled, one disabled) go through a subscription node as their
// front proxy. When the subscription drops that node both lose the front proxy, and both are
// reported: the disabled one would otherwise connect directly once enabled again without anyone
// having said so.
func TestDroppedFrontProxyIsReportedForDisabledLinesToo(t *testing.T) {
	const raw = `{
  "schema_version": 1,
  "sources": [
    {"id": "a", "name": "机场A", "kind": "subscription", "url": "https://example.com/a"},
    {"id": "m", "name": "手动", "kind": "manual"}
  ],
  "lines": [
    {"id": "a-front", "name": "Front", "source_id": "a", "type": "trojan", "server": "front.example.com", "server_port": 443, "credential_ref": "cred:front", "tls": {"enabled": true}},
    {"id": "m1", "name": "我的跳板1", "source_id": "m", "type": "socks", "server": "m1.example.com", "server_port": 1080, "extra": {"detour": "a-front"}},
    {"id": "m3", "name": "我的跳板3", "source_id": "m", "type": "socks", "server": "m3.example.com", "server_port": 1080, "enabled": false, "extra": {"detour": "a-front"}}
  ],
  "scenarios": [{"id": "sc", "name": "日常", "final_line_id": "m1"}],
  "settings": {"active_scenario_id": "sc"}
}`
	out, outCreds, report, err := RefreshWithNotes(parseLibForTest(t, raw), model.Credentials{"cred:front": "pw"}, "a",
		[]byte("proxies:\n  - {name: H, type: hysteria2, server: h.example.com, port: 443, password: pw}\n"))
	if err != nil {
		t.Fatal(err)
	}
	for _, id := range []string{"m1", "m3"} {
		for _, ln := range out.Lines {
			if ln.ID == id && ln.Extra["detour"] != nil {
				t.Errorf("%s keeps a dangling front proxy: %v", id, ln.Extra)
			}
		}
	}
	for _, want := range []string{
		"线路「我的跳板1」的前置代理「Front」在订阅里已不存在，已取消前置代理，该线路将直接连接",
		"线路「我的跳板3」的前置代理「Front」在订阅里已不存在，已取消前置代理，该线路当前已停用，重新启用后将直接连接",
	} {
		if !containsWarning(report.Warnings, want) {
			t.Errorf("missing %q in %v", want, report.Warnings)
		}
	}
	compileEveryScenario(t, out, outCreds)
}

// The cleanup runs twice when the engine refuses a chain it left in place. A group whose selection
// the first run moved onto that chain, and the second run moved on again, is reported once: from the
// node the user had selected to the one selected now, never from the node picked in between.
//
// No subscription parse produces a chain the engine refuses when it is built today (the one known
// case is a WireGuard endpoint with both a listen port and a front proxy), so the merged library is
// set up by hand and settled directly.
func TestSecondCleanupReportsReselectionOnce(t *testing.T) {
	key := base64.StdEncoding.EncodeToString(make([]byte, 32))
	lib := &model.Library{
		SchemaVersion: model.CurrentSchemaVersion,
		Sources:       []model.Source{{ID: "a", Name: "机场A", Kind: model.SourceSubscription, URL: "https://example.com/a"}},
		Lines: []model.Line{
			{ID: "a-wg", Name: "WG", SourceID: "a", Type: model.LineTypeWireGuard,
				WireGuard: &model.WireGuardOptions{LocalAddress: []string{"10.8.0.2/32"}, PrivateKeyRef: "cred:wg",
					Peers: []model.WireGuardPeer{{Server: "wg.example.com", ServerPort: 51820, PublicKey: key, AllowedIPs: []string{"0.0.0.0/0"}}}},
				Extra: map[string]any{"detour": "a-front", "listen_port": 51821}},
			{ID: "a-front", Name: "Front", SourceID: "a", Type: model.LineTypeTrojan, Server: "front.example.com", ServerPort: 443,
				CredentialRef: "cred:front", TLS: &model.TLSOptions{Enabled: true}},
		},
		Groups:    []model.LineGroup{{ID: "follow", Name: "跟随A", Mode: model.GroupModeSelector, FollowSourceID: "a", Selected: "a-gone"}},
		Scenarios: []model.Scenario{{ID: "sc", Name: "日常", FinalLineID: "follow"}},
		Settings:  model.Settings{ActiveScenarioID: "sc"},
	}
	creds := model.Credentials{"cred:wg": key, "cred:front": "pw"}
	st := &mergeState{
		sourceID:         "a",
		oldSourceLineIDs: map[string]bool{"a-gone": true},
		newLineIDs:       map[string]bool{"a-wg": true, "a-front": true},
		engineDisabled:   map[string]bool{},
		names:            newNameBook(&model.Library{Lines: []model.Line{{ID: "a-gone", Name: "旧节点"}}}),
	}
	chain, prune, err := settleMergedLibrary(lib, creds, st)
	if err != nil {
		t.Fatal(err)
	}
	if !containsWarning(chain, "节点「WG」已停用") {
		t.Fatalf("the engine must refuse the chain for this test to mean anything: %v", chain)
	}
	if lib.Groups[0].Selected != "a-front" {
		t.Errorf("selected = %q, want a-front", lib.Groups[0].Selected)
	}
	var got []string
	for _, w := range prune {
		if strings.Contains(w, "线路组「跟随A」原来选中的") {
			got = append(got, w)
		}
	}
	if len(got) != 1 || got[0] != "线路组「跟随A」原来选中的「旧节点」在订阅里已不存在，已改选「Front」" {
		t.Errorf("one warning from the user's selection to the final one, got %v", got)
	}
}
