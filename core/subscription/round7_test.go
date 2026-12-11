package subscription

import (
	"strings"
	"testing"

	"github.com/kafeifei/xdial/core/model"
)

// A user group selecting a node of source a, and also listing the group that follows a.
const reselectLibrary = `{
  "schema_version": 1,
  "sources": [{"id": "a", "name": "机场A", "kind": "subscription", "url": "https://example.com/a"}],
  "lines": [
    {"id": "a-t1-trojan-111111", "name": "T1", "source_id": "a", "type": "trojan", "server": "t1.example.com", "server_port": 443, "credential_ref": "cred:t1", "tls": {"enabled": true}}
  ],
  "groups": [
    {"id": "s", "name": "跟随A", "mode": "selector", "follow_source_id": "a", "members": []},
    {"id": "u", "name": "我的组", "mode": "selector", "members": ["a-t1-trojan-111111", "s"], "selected": "a-t1-trojan-111111"}
  ],
  "scenarios": [{"id": "sc", "name": "日常", "final_line_id": "u"}],
  "settings": {"active_scenario_id": "sc"}
}`

func groupWarnings(warnings []string, group string) []string {
	var out []string
	for _, w := range warnings {
		if strings.Contains(w, "线路组「"+group+"」原来选中的") {
			out = append(out, w)
		}
	}
	return out
}

// The clean-up may move a group's selection twice in one merge (first to the follow group, then off
// it once that turns out empty); the user hears about it once, from what was selected before to what
// is selected now.
func TestReselectionIsReportedOncePerGroup(t *testing.T) {
	creds := model.Credentials{"cred:t1": "pw"}

	// T1 leaves; the follow group gets the new node and stays selectable.
	out, outCreds, report, err := RefreshWithNotes(parseLibForTest(t, reselectLibrary), creds, "a",
		[]byte("proxies:\n  - {name: H, type: hysteria2, server: h.example.com, port: 443, password: pw}\n"))
	if err != nil {
		t.Fatal(err)
	}
	got := groupWarnings(report.Warnings, "我的组")
	if u := groupByID(t, out, "u"); u.Selected != "s" ||
		len(got) != 1 || got[0] != "线路组「我的组」原来选中的「T1」在订阅里已不存在，已改选「跟随A」" {
		t.Errorf("one warning matching the final selection %q, got %v", u.Selected, got)
	}
	again, _, report, err := RefreshWithNotes(out, outCreds, "a",
		[]byte("proxies:\n  - {name: H, type: hysteria2, server: h.example.com, port: 443, password: pw}\n"))
	if err != nil {
		t.Fatal(err)
	}
	if got := groupWarnings(report.Warnings, "我的组"); len(got) != 0 || groupByID(t, again, "u").Selected != "s" {
		t.Errorf("an unchanged selection is not reported: %v", got)
	}

	// T1 leaves and the only new node is one the engine refuses: the follow group ends up empty too,
	// so nothing is left to select. One warning says so, none claims the follow group was selected.
	out, _, report, err = RefreshWithNotes(parseLibForTest(t, reselectLibrary), creds, "a", []byte(`proxies:
  - {name: "VL 01", type: vless, server: vl1.example.com, port: 443, uuid: `+engineTestUUID+`, tls: true, servername: vl1.example.com, flow: xtls-rprx-vision-udp443}
`))
	if err != nil {
		t.Fatal(err)
	}
	got = groupWarnings(report.Warnings, "我的组")
	if u := groupByID(t, out, "u"); u.Selected != "" ||
		len(got) != 1 || got[0] != "线路组「我的组」原来选中的「T1」在订阅里已不存在，组里已没有可选的节点" {
		t.Errorf("one warning saying nothing is left, got %v (selected %q)", got, u.Selected)
	}
}
