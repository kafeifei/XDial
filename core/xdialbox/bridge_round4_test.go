package xdialbox

import (
	"encoding/json"
	"strings"
	"testing"

	"github.com/kafeifei/xdial/core/model"
)

const round4ClashV1 = `proxies:
  - {name: "HK-01", type: ss, server: 1.1.1.1, port: 8388, cipher: aes-256-gcm, password: pw1}
  - {name: "JP-01", type: ss, server: 1.1.1.2, port: 8388, cipher: aes-256-gcm, password: pw2}
  - {name: "US-01", type: ss, server: 1.1.1.3, port: 8388, cipher: aes-256-gcm, password: pw3}
proxy-groups:
  - {name: "Proxy", type: select, proxies: ["HK-01", "JP-01", "US-01"]}
`

const round4ClashV2 = `proxies:
  - {name: "HK-01", type: ss, server: 1.1.1.1, port: 8388, cipher: aes-256-gcm, password: pw1}
  - {name: "JP-01", type: ss, server: 1.1.1.2, port: 8388, cipher: aes-256-gcm, password: pw2}
  - {name: "US-01", type: ss, server: 1.1.1.3, port: 8388, cipher: aes-256-gcm, password: pw3}
  - {name: "SG-01", type: ss, server: 1.1.1.4, port: 8388, cipher: aes-256-gcm, password: pw4}
proxy-groups:
  - {name: "Proxy", type: select, proxies: ["HK-01", "JP-01", "US-01", "SG-01"]}
`

func decodeRefresh(t *testing.T, out string) RefreshSubscriptionPayload {
	t.Helper()
	var p RefreshSubscriptionPayload
	if err := json.Unmarshal([]byte(out), &p); err != nil {
		t.Fatalf("unmarshal RefreshSubscriptionPayload: %v", err)
	}
	if err := p.Library.Validate(); err != nil {
		t.Fatalf("refreshed library invalid: %v", err)
	}
	return p
}

func anyContains(list []string, substr string) bool {
	for _, s := range list {
		if strings.Contains(s, substr) {
			return true
		}
	}
	return false
}

func round4Group(lib *model.Library, id string) (model.LineGroup, bool) {
	for _, g := range lib.Groups {
		if g.ID == id {
			return g, true
		}
	}
	return model.LineGroup{}, false
}

// A group the user built in XDial is never taken for a migrated group of the source, even when it is
// called like a group of the subscription and lists only the source's nodes: a refresh keeps its ID,
// members and selection, and says nothing about migrated nodes.
func TestRefreshLeavesUserGroupCalledLikeSubscriptionGroup(t *testing.T) {
	base, _ := json.Marshal(model.DefaultLibrary())
	out, err := ImportSubscriptionToLibrary(string(base), "{}", []byte(round4ClashV1), "Airport", "https://sub.example.com/clash", true)
	if err != nil {
		t.Fatal(err)
	}
	var imp ImportSubscriptionPayload
	if err := json.Unmarshal([]byte(out), &imp); err != nil {
		t.Fatal(err)
	}
	lib := imp.Library
	var hk, jp string
	for _, ln := range lib.Lines {
		switch ln.Name {
		case "HK-01":
			hk = ln.ID
		case "JP-01":
			jp = ln.ID
		}
	}
	lib.Groups = append(lib.Groups, model.LineGroup{ID: "proxy", Name: "Proxy", Mode: model.GroupModeSelector, Members: []string{hk, jp}, Selected: jp})
	lib.Scenarios[0].FinalLineID = "proxy"
	if err := lib.Validate(); err != nil {
		t.Fatal(err)
	}
	libJSON, _ := json.Marshal(lib)
	credsJSON, _ := json.Marshal(imp.Credentials)

	for _, label := range []string{"refresh", "re-import"} {
		var raw string
		if label == "refresh" {
			raw, err = RefreshSubscription(string(libJSON), string(credsJSON), imp.Source.ID, []byte(round4ClashV2))
		} else {
			raw, err = ImportSubscriptionToLibrary(string(libJSON), string(credsJSON), []byte(round4ClashV2), "", "https://sub.example.com/clash", true)
		}
		if err != nil {
			t.Fatalf("%s: %v", label, err)
		}
		var p RefreshSubscriptionPayload
		if err := json.Unmarshal([]byte(raw), &p); err != nil {
			t.Fatal(err)
		}
		g, ok := round4Group(p.Library, "proxy")
		if !ok {
			t.Fatalf("%s: the user's group was renamed or removed: %+v", label, p.Library.Groups)
		}
		if len(g.Members) != 2 || g.Members[0] != hk || g.Members[1] != jp || g.Selected != jp {
			t.Errorf("%s: the user's group changed: %+v", label, g)
		}
		if p.Library.Scenarios[0].FinalLineID != "proxy" {
			t.Errorf("%s: the scenario no longer points at the user's group: %q", label, p.Library.Scenarios[0].FinalLineID)
		}
		all := append(append([]string{}, p.Warnings...), p.Notes...)
		if anyContains(all, "从旧版迁移来的") || anyContains(all, " 0 个") {
			t.Errorf("%s: nothing was migrated, got %v", label, all)
		}
	}
}

// Refreshing one subscription must not touch a switched-off rule whose exit is a manual line the user
// switched off: that reference has nothing to do with the subscription.
func TestRefreshLeavesSwitchedOffRuleOfOtherSource(t *testing.T) {
	const libJSON = `{
  "schema_version": 1,
  "sources": [
    {"id": "manual", "name": "手动", "kind": "manual"},
    {"id": "airport", "name": "Airport", "kind": "subscription", "url": "https://sub.example.com/clash"}
  ],
  "lines": [
    {"id": "mine", "name": "我的节点", "source_id": "manual", "type": "shadowsocks", "server": "9.9.9.9", "server_port": 8388, "method": "aes-256-gcm", "credential_ref": "cred:mine", "enabled": false},
    {"id": "mine-chained", "name": "我的链式节点", "source_id": "manual", "type": "shadowsocks", "server": "9.9.9.8", "server_port": 8388, "method": "aes-256-gcm", "credential_ref": "cred:mine", "enabled": false, "extra": {"detour": "mine"}},
    {"id": "airport-hk-01-shadowsocks-8afa06", "name": "HK-01", "source_id": "airport", "type": "shadowsocks", "server": "1.1.1.1", "server_port": 8388, "method": "aes-256-gcm", "credential_ref": "cred:hk"}
  ],
  "groups": [
    {"id": "airport-all", "name": "Airport", "mode": "selector", "follow_source_id": "airport"}
  ],
  "rule_sets": [
    {"id": "work", "name": "工作", "kind": "inline", "domains": ["work.example.com"]}
  ],
  "scenarios": [
    {"id": "sc", "name": "日常", "final_line_id": "airport-all", "rules": [
      {"rule_set_id": "work", "line_id": "mine", "enabled": false}
    ]}
  ],
  "settings": {"active_scenario_id": "sc"}
}`
	creds, _ := json.Marshal(map[string]string{"cred:mine": "x", "cred:hk": "pw1"})
	out, err := RefreshSubscription(libJSON, string(creds), "airport", []byte(`proxies:
  - {name: "HK-01", type: ss, server: 1.1.1.1, port: 8388, cipher: aes-256-gcm, password: pw1}
`))
	if err != nil {
		t.Fatalf("refresh: %v", err)
	}
	p := decodeRefresh(t, out)
	rules := p.Library.Scenarios[0].Rules
	if len(rules) != 1 || rules[0].LineID != "mine" || rules[0].IsEnabled() {
		t.Errorf("the switched-off rule must keep its exit, got %+v", rules)
	}
	for _, ln := range p.Library.Lines {
		if ln.ID == "mine-chained" && ln.Extra["detour"] != "mine" {
			t.Errorf("the front proxy of a manual line must be left alone: %+v", ln.Extra)
		}
	}
	if anyContains(p.Warnings, "我的节点") {
		t.Errorf("nothing about the manual line may be reported: %v", p.Warnings)
	}
}

// A node migrated by an earlier build and renamed in XDial is matched by type, server and port: it
// keeps the user's name, its disabled state and its place in the user's group.
func TestRefreshMatchesRenamedLegacyNodeByEndpoint(t *testing.T) {
	const libJSON = `{
  "schema_version": 1,
  "sources": [
    {"id": "airport", "name": "Airport", "kind": "subscription", "url": "https://sub.example.com/clash"}
  ],
  "lines": [
    {"id": "hk-01", "name": "我的香港", "source_id": "airport", "type": "shadowsocks", "server": "1.1.1.1", "server_port": 8388, "method": "aes-256-gcm", "credential_ref": "cred:hk-01", "enabled": false},
    {"id": "jp-01", "name": "JP-01", "source_id": "airport", "type": "shadowsocks", "server": "1.1.1.2", "server_port": 8388, "method": "aes-256-gcm", "credential_ref": "cred:jp-01"}
  ],
  "groups": [
    {"id": "pick", "name": "选择", "mode": "selector", "members": ["hk-01", "jp-01"], "selected": "jp-01"}
  ],
  "scenarios": [
    {"id": "sc", "name": "日常", "final_line_id": "pick", "rules": []}
  ],
  "settings": {"active_scenario_id": "sc"}
}`
	creds, _ := json.Marshal(map[string]string{"cred:hk-01": "pw1", "cred:jp-01": "pw2"})
	out, err := RefreshSubscription(libJSON, string(creds), "airport", []byte(`proxies:
  - {name: "HK-01", type: ss, server: 1.1.1.1, port: 8388, cipher: aes-256-gcm, password: pw1}
  - {name: "JP-01", type: ss, server: 1.1.1.2, port: 8388, cipher: aes-256-gcm, password: pw2}
`))
	if err != nil {
		t.Fatalf("refresh: %v", err)
	}
	p := decodeRefresh(t, out)
	var hk, jp model.Line
	for _, ln := range p.Library.Lines {
		switch ln.Server {
		case "1.1.1.1":
			hk = ln
		case "1.1.1.2":
			jp = ln
		}
	}
	if len(p.Library.Lines) != 2 || hk.Name != "我的香港" || hk.IsEnabled() || jp.Name != "JP-01" || !jp.IsEnabled() {
		t.Fatalf("the renamed node must keep its name and disabled state: %+v", p.Library.Lines)
	}
	if hk.ID == "hk-01" || jp.ID == "jp-01" {
		t.Errorf("the migrated IDs must be replaced by stable ones: %s %s", hk.ID, jp.ID)
	}
	pick, _ := round4Group(p.Library, "pick")
	if len(pick.Members) != 2 || pick.Members[0] != hk.ID || pick.Members[1] != jp.ID || pick.Selected != jp.ID {
		t.Errorf("the user's group must keep both nodes: %+v", pick)
	}
	if !anyContains(p.Notes, "从旧版迁移来的 2 个节点已对应到订阅里的节点") {
		t.Errorf("expected the remap note, got notes=%v", p.Notes)
	}
	if anyContains(p.Notes, "0 个") || anyContains(p.Notes, "个线路组") || anyContains(p.Notes, "改过名") {
		t.Errorf("the note must only count what was matched: %v", p.Notes)
	}
	// Only its server, port and transport tie 我的香港 to HK-01: the user is asked to check.
	if len(p.Warnings) != 1 || !anyContains(p.Warnings, "「我的香港」在订阅里没有同名节点，已按类型、服务器、端口（1.1.1.1:8388）和传输设置对应到订阅里的「HK-01」") || anyContains(p.Warnings, "改过名") {
		t.Errorf("the pair matched by endpoint must be a warning: %v", p.Warnings)
	}
}

// Notes (what the merge did) come back apart from warnings (what needs attention), on import and on
// refresh, and the source stores warnings only.
func TestBridgeSubscriptionNotesApartFromWarnings(t *testing.T) {
	base, _ := json.Marshal(model.DefaultLibrary())
	const subURL = "https://sub.example.com/clash"
	out, err := ImportSubscriptionToLibrary(string(base), "{}", []byte(round4ClashV1), "Airport", subURL, false)
	if err != nil {
		t.Fatal(err)
	}
	var imp ImportSubscriptionPayload
	if err := json.Unmarshal([]byte(out), &imp); err != nil {
		t.Fatal(err)
	}
	libJSON, _ := json.Marshal(imp.Library)
	credsJSON, _ := json.Marshal(imp.Credentials)

	reimported, err := ImportSubscriptionToLibrary(string(libJSON), string(credsJSON), []byte(round4ClashV2), "", subURL, false)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(reimported, `"notes":[`) {
		t.Fatalf("the import payload must carry a notes field: %s", reimported)
	}
	var again ImportSubscriptionPayload
	if err := json.Unmarshal([]byte(reimported), &again); err != nil {
		t.Fatal(err)
	}
	if !anyContains(again.Notes, "已存在：已更新节点") || !anyContains(again.Notes, "线路组「Proxy」已加入 1 个新节点") {
		t.Errorf("expected the merge notes, got %v", again.Notes)
	}
	if anyContains(again.Warnings, "已存在") || anyContains(again.Warnings, "已加入") {
		t.Errorf("notes must not be warnings: %v", again.Warnings)
	}
	for _, src := range again.Library.Sources {
		if anyContains(src.ImportWarnings, "已存在") || anyContains(src.ImportWarnings, "已加入") {
			t.Errorf("the source must store warnings only: %v", src.ImportWarnings)
		}
	}

	refreshed, err := RefreshSubscription(string(libJSON), string(credsJSON), imp.Source.ID, []byte(round4ClashV2))
	if err != nil {
		t.Fatal(err)
	}
	p := decodeRefresh(t, refreshed)
	if !anyContains(p.Notes, "线路组「Proxy」已加入 1 个新节点") || anyContains(p.Warnings, "已加入") {
		t.Errorf("refresh: notes=%v warnings=%v", p.Notes, p.Warnings)
	}
}
