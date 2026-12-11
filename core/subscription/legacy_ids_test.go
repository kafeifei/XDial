package subscription

import (
	"slices"
	"strings"
	"testing"

	"github.com/kafeifei/xdial/core/model"
)

// legacyMigratedLibrary is what the legacy migration of an earlier build produced for a profile with
// an own node and an embedded Clash subscription "Airport": made-up IDs for the subscription's nodes
// ("hk-01") and proxy groups ("proxy"), a node the user had disabled in the old app (US-01), and
// references to them from everywhere a reference can be.
const legacyMigratedLibrary = `{
  "schema_version": 1,
  "sources": [
    {"id": "legacy", "name": "主配置", "kind": "imported"},
    {"id": "airport", "name": "Airport", "kind": "subscription", "url": "https://sub.example.com/clash"}
  ],
  "lines": [
    {"id": "line", "name": "自建", "source_id": "legacy", "type": "shadowsocks", "server": "9.9.9.9", "server_port": 8388, "method": "aes-256-gcm", "credential_ref": "cred:line", "extra": {"detour": "hk-01"}},
    {"id": "hk-01", "name": "HK-01", "source_id": "airport", "type": "shadowsocks", "server": "1.1.1.1", "server_port": 8388, "method": "aes-256-gcm", "credential_ref": "cred:hk-01"},
    {"id": "jp-01", "name": "JP-01", "source_id": "airport", "type": "shadowsocks", "server": "1.1.1.2", "server_port": 8388, "method": "aes-256-gcm", "credential_ref": "cred:jp-01"},
    {"id": "us-01", "name": "US-01", "source_id": "airport", "type": "shadowsocks", "server": "1.1.1.3", "server_port": 8388, "method": "aes-256-gcm", "credential_ref": "cred:us-01", "enabled": false}
  ],
  "groups": [
    {"id": "proxy", "name": "Proxy", "mode": "urltest", "members": ["hk-01", "jp-01", "us-01"]},
    {"id": "hk", "name": "HK", "mode": "selector", "members": ["hk-01", "jp-01"], "selected": "jp-01"},
    {"id": "mine", "name": "我的组", "mode": "selector", "members": ["line", "jp-01"], "selected": "jp-01"}
  ],
  "rule_sets": [
    {"id": "rule", "name": "工作", "source_id": "legacy", "kind": "inline", "domains": ["work.example.com"]},
    {"id": "airport-google-com", "name": "Airport · google.com", "source_id": "airport", "kind": "inline", "domain_suffixes": ["google.com"]},
    {"id": "geo", "name": "GeoIP CN", "kind": "remote", "url": "https://example.com/geoip-cn.srs", "format": "binary", "download_detour": "jp-01"}
  ],
  "scenarios": [
    {"id": "scenario", "name": "日常", "final_line_id": "proxy", "rules": [
      {"rule_set_id": "rule", "line_id": "line"},
      {"rule_set_id": "airport-google-com", "line_id": "proxy"},
      {"rule_set_id": "geo", "line_id": "hk"}
    ]}
  ],
  "settings": {"active_scenario_id": "scenario"}
}`

var legacyMigratedCreds = model.Credentials{
	"cred:line":  "pw",
	"cred:hk-01": "pw1",
	"cred:jp-01": "pw2",
	"cred:us-01": "pw3",
}

const airportClash = `proxies:
  - {name: "HK-01", type: ss, server: 1.1.1.1, port: 8388, cipher: aes-256-gcm, password: pw1}
  - {name: "JP-01", type: ss, server: 1.1.1.2, port: 8388, cipher: aes-256-gcm, password: pw2}
  - {name: "US-01", type: ss, server: 1.1.1.3, port: 8388, cipher: aes-256-gcm, password: pw3}
  - {name: "SG-01", type: ss, server: 1.1.1.4, port: 8388, cipher: aes-256-gcm, password: pw4}
proxy-groups:
  - {name: "Proxy", type: select, proxies: ["HK-01", "JP-01", "US-01", "SG-01"]}
  - {name: "HK", type: select, proxies: ["HK-01"]}
rules:
  - DOMAIN-SUFFIX,google.com,Proxy
  - MATCH,Proxy
`

const airportClashWithKR = `proxies:
  - {name: "HK-01", type: ss, server: 1.1.1.1, port: 8388, cipher: aes-256-gcm, password: pw1}
  - {name: "JP-01", type: ss, server: 1.1.1.2, port: 8388, cipher: aes-256-gcm, password: pw2}
  - {name: "US-01", type: ss, server: 1.1.1.3, port: 8388, cipher: aes-256-gcm, password: pw3}
  - {name: "SG-01", type: ss, server: 1.1.1.4, port: 8388, cipher: aes-256-gcm, password: pw4}
  - {name: "KR-01", type: ss, server: 1.1.1.5, port: 8388, cipher: aes-256-gcm, password: pw5}
proxy-groups:
  - {name: "Proxy", type: select, proxies: ["HK-01", "JP-01", "US-01", "SG-01", "KR-01"]}
  - {name: "HK", type: select, proxies: ["HK-01"]}
rules:
  - DOMAIN-SUFFIX,google.com,Proxy
  - MATCH,Proxy
`

func parseLibForTest(t *testing.T, raw string) *model.Library {
	t.Helper()
	lib, err := model.ParseLibrary([]byte(raw))
	if err != nil {
		t.Fatalf("fixture library does not parse: %v", err)
	}
	if err := lib.Validate(); err != nil {
		t.Fatalf("fixture library invalid: %v", err)
	}
	return lib
}

func stableLineIDForTest(sourceID, name, typ string) string {
	return lineIDBase(sourceID, name, typ)
}

func checkRemappedAirport(t *testing.T, label string, out *model.Library, creds model.Credentials, warnings []string) {
	t.Helper()
	hk := stableLineIDForTest("airport", "HK-01", model.LineTypeShadowsocks)
	jp := stableLineIDForTest("airport", "JP-01", model.LineTypeShadowsocks)
	us := stableLineIDForTest("airport", "US-01", model.LineTypeShadowsocks)
	proxyID := groupIDBase("airport", "Proxy")
	hkGroupID := groupIDBase("airport", "HK")

	for _, ln := range out.Lines {
		if ln.SourceID != "airport" {
			continue
		}
		switch ln.Name {
		case "US-01":
			if ln.IsEnabled() {
				t.Errorf("%s: the node the user disabled in the old app was enabled again", label)
			}
			if ln.ID != us {
				t.Errorf("%s: US-01 got ID %q, want %q", label, ln.ID, us)
			}
		case "HK-01", "JP-01", "SG-01":
			if !ln.IsEnabled() {
				t.Errorf("%s: %s must stay enabled", label, ln.Name)
			}
		}
		if creds[ln.CredentialRef] == "" {
			t.Errorf("%s: line %s lost its credential (ref %q)", label, ln.Name, ln.CredentialRef)
		}
	}
	for _, old := range []string{"cred:hk-01", "cred:jp-01", "cred:us-01"} {
		if _, stale := creds[old]; stale {
			t.Errorf("%s: credential %q of the replaced line is still stored", label, old)
		}
	}
	if creds["cred:line"] != "pw" {
		t.Errorf("%s: the own line's credential was touched", label)
	}

	if hasGroupID(out, "proxy") || hasGroupID(out, "hk") {
		t.Errorf("%s: the migrated groups kept their old IDs: %+v", label, out.Groups)
	}
	proxy := groupByID(t, out, proxyID)
	if proxy.Name != "Proxy" || proxy.Mode != model.GroupModeURLTest {
		t.Errorf("%s: the migrated Proxy group was replaced instead of renamed: %+v", label, proxy)
	}
	if len(proxy.Members) < 3 || proxy.Members[0] != hk || proxy.Members[1] != jp || proxy.Members[2] != us {
		t.Errorf("%s: Proxy members lost their order or were refilled: %v", label, proxy.Members)
	}
	hkGroup := groupByID(t, out, hkGroupID)
	if len(hkGroup.Members) != 2 || hkGroup.Members[0] != hk || hkGroup.Members[1] != jp || hkGroup.Selected != jp {
		t.Errorf("%s: the user's edits to the HK group (extra member, selection) were not kept: %+v", label, hkGroup)
	}
	mine := groupByID(t, out, "mine")
	if len(mine.Members) != 2 || mine.Members[0] != "line" || mine.Members[1] != jp || mine.Selected != jp {
		t.Errorf("%s: the user's own group must keep its ID and follow the renamed node: %+v", label, mine)
	}

	var own model.Line
	for _, ln := range out.Lines {
		if ln.ID == "line" {
			own = ln
		}
	}
	if detourOf(own) != hk {
		t.Errorf("%s: the front proxy of the own line = %q, want %q", label, detourOf(own), hk)
	}
	for _, rs := range out.RuleSets {
		if rs.ID == "geo" && rs.DownloadDetour != jp {
			t.Errorf("%s: the rule set download detour = %q, want %q", label, rs.DownloadDetour, jp)
		}
	}
	sc := out.Scenarios[0]
	if sc.FinalLineID != proxyID {
		t.Errorf("%s: the fallback exit = %q, want %q", label, sc.FinalLineID, proxyID)
	}
	if len(sc.Rules) != 3 || sc.Rules[0].LineID != "line" || sc.Rules[1].LineID != proxyID || sc.Rules[2].LineID != hkGroupID {
		t.Errorf("%s: scenario rules were not carried over: %+v", label, sc.Rules)
	}
	for _, w := range warnings {
		if strings.Contains(w, "原订阅节点已全部变更") || strings.Contains(w, "已不存在") || strings.Contains(w, "已被删除") {
			t.Errorf("%s: unexpected warning %q", label, w)
		}
	}
	compileEveryScenario(t, out, creds)
}

func hasGroupID(lib *model.Library, id string) bool {
	for _, g := range lib.Groups {
		if g.ID == id {
			return true
		}
	}
	return false
}

func groupByID(t *testing.T, lib *model.Library, id string) model.LineGroup {
	t.Helper()
	for _, g := range lib.Groups {
		if g.ID == id {
			return g
		}
	}
	t.Fatalf("group %q not found in %+v", id, lib.Groups)
	return model.LineGroup{}
}

// A library migrated by an earlier build still has made-up IDs. Its first refresh renames them to the
// stable IDs and carries over the disabled state, the groups (members, selection) and every
// reference; a later refresh then adds new nodes to the subscription's groups.
func TestRefreshOfLegacyMigratedSourceKeepsGroupsDisabledNodesAndReferences(t *testing.T) {
	lib := parseLibForTest(t, legacyMigratedLibrary)

	out, creds, report, err := RefreshWithNotes(lib, legacyMigratedCreds, "airport", []byte(airportClash))
	if err != nil {
		t.Fatalf("refresh failed: %v", err)
	}
	warnings := report.Warnings
	checkRemappedAirport(t, "refresh", out, creds, warnings)
	if !containsWarning(report.Notes, "从旧版迁移来的 3 个节点、2 个线路组已对应到订阅里的节点和线路组") {
		t.Errorf("the one-time remap must be noted, got %v", report.Notes)
	}
	if containsWarning(warnings, "从旧版迁移来的") || containsWarning(warnings, "已加入") {
		t.Errorf("notes must not be reported as warnings: %v", warnings)
	}
	if !containsWarning(report.Notes, "线路组「Proxy」已加入 1 个新节点") {
		t.Errorf("the group growth must be noted, got %v", report.Notes)
	}
	sg := stableLineIDForTest("airport", "SG-01", model.LineTypeShadowsocks)
	proxy := groupByID(t, out, groupIDBase("airport", "Proxy"))
	if proxy.Members[len(proxy.Members)-1] != sg {
		t.Errorf("the new node SG-01 must be appended to Proxy: %v", proxy.Members)
	}
	if hkGroup := groupByID(t, out, groupIDBase("airport", "HK")); len(hkGroup.Members) != 2 {
		t.Errorf("HK does not list SG-01 and must not get it: %v", hkGroup.Members)
	}

	// The next refresh sees stable IDs only: nothing is remapped again, and KR-01 reaches Proxy.
	again, creds2, report2, err := RefreshWithNotes(out, creds, "airport", []byte(airportClashWithKR))
	if err != nil {
		t.Fatalf("second refresh failed: %v", err)
	}
	checkRemappedAirport(t, "second refresh", again, creds2, report2.Warnings)
	if containsWarning(report2.Notes, "从旧版迁移来的") {
		t.Errorf("a source already on stable IDs must not be remapped again: %v", report2.Notes)
	}
	kr := stableLineIDForTest("airport", "KR-01", model.LineTypeShadowsocks)
	proxy = groupByID(t, again, groupIDBase("airport", "Proxy"))
	if proxy.Members[len(proxy.Members)-1] != kr {
		t.Errorf("the new node KR-01 must be appended to Proxy: %v", proxy.Members)
	}
}

// Importing the subscription of a migrated source again (same URL) renames the same way, adds no
// twin of the migrated groups and does not claim that the source's scenario was deleted: the source
// never had one, its rules live in the user's migrated scenario.
func TestReimportOfLegacyMigratedSource(t *testing.T) {
	for _, linesOnly := range []bool{false, true} {
		lib := parseLibForTest(t, legacyMigratedLibrary)
		out, creds, _, report, err := ImportAndApplyWithNotes(lib, legacyMigratedCreds, []byte(airportClash), ParseOptions{SourceURL: "https://sub.example.com/clash", LinesOnly: linesOnly})
		if err != nil {
			t.Fatalf("lines-only=%v: re-import failed: %v", linesOnly, err)
		}
		warnings := report.Warnings
		label := "re-import"
		if linesOnly {
			label = "lines-only re-import"
		}
		checkRemappedAirport(t, label, out, creds, warnings)
		if len(out.Groups) != len(lib.Groups) {
			t.Errorf("%s: groups went from %d to %d: %+v", label, len(lib.Groups), len(out.Groups), out.Groups)
		}
		if len(out.Scenarios) != 1 {
			t.Errorf("%s: a scenario was added: %+v", label, out.Scenarios)
		}
		for _, w := range append(slices.Clone(warnings), report.Notes...) {
			if strings.Contains(w, "删除来源后重新导入") || strings.Contains(w, "已被删除") {
				t.Errorf("%s: misleading notice %q", label, w)
			}
		}
		if !linesOnly && !containsWarning(report.Notes, "来源「Airport」的规则保留在你现有的场景里，本次未新建场景") {
			t.Errorf("%s: expected the neutral notice, got %v", label, report.Notes)
		}
		if len(warnings) != 0 {
			t.Errorf("%s: a clean re-import has nothing to warn about, got %v", label, warnings)
		}
	}
}

// Nodes with the same name and type are told apart by server and port; when even that is not
// unique nothing is guessed and the user is told.
func TestLegacyLineRemapDisambiguatesOrReports(t *testing.T) {
	old := []model.Line{
		{ID: "hk", Name: "HK", Type: model.LineTypeShadowsocks, Server: "a.example.com", ServerPort: 1},
		{ID: "hk-2", Name: "HK", Type: model.LineTypeShadowsocks, Server: "b.example.com", ServerPort: 1},
		{ID: "jp", Name: "JP", Type: model.LineTypeShadowsocks, Server: "c.example.com", ServerPort: 1},
		{ID: "jp-2", Name: "JP", Type: model.LineTypeShadowsocks, Server: "c.example.com", ServerPort: 1},
		{ID: "gone", Name: "Gone", Type: model.LineTypeShadowsocks, Server: "d.example.com", ServerPort: 1},
		{ID: "src-ok-shadowsocks-abcdef", Name: "OK", Type: model.LineTypeShadowsocks, Server: "e.example.com", ServerPort: 1},
	}
	fresh := []model.Line{
		{ID: "src-hk-shadowsocks-111111", Name: "HK", Type: model.LineTypeShadowsocks, Server: "B.example.com", ServerPort: 1},
		{ID: "src-hk-shadowsocks-111111-2", Name: "HK", Type: model.LineTypeShadowsocks, Server: "a.example.com", ServerPort: 1},
		{ID: "src-jp-shadowsocks-222222", Name: "JP", Type: model.LineTypeShadowsocks, Server: "c.example.com", ServerPort: 1},
		{ID: "src-jp-shadowsocks-222222-2", Name: "JP", Type: model.LineTypeShadowsocks, Server: "c.example.com", ServerPort: 1},
		{ID: "src-ok-shadowsocks-333333", Name: "OK", Type: model.LineTypeShadowsocks, Server: "e.example.com", ServerPort: 1},
	}
	plan := planLegacyLineRemap("src", old, fresh)
	got, warnings := plan.lines, plan.warnings
	want := map[string]string{"hk": "src-hk-shadowsocks-111111-2", "hk-2": "src-hk-shadowsocks-111111"}
	if len(got) != len(want) || got["hk"] != want["hk"] || got["hk-2"] != want["hk-2"] {
		t.Errorf("remap = %v, want %v", got, want)
	}
	if len(warnings) != 2 || !strings.Contains(warnings[0], "节点「JP」在订阅里有多个同名同类型的节点") {
		t.Errorf("each ambiguous JP node must be reported once, got %v", warnings)
	}
}

// A group whose ID cannot be moved to the stable one (here its ID merely has the generated shape)
// still is the source's group of that name: a repeated import keeps it and adds no twin.
func TestReimportDoesNotAddTwinOfSameNameSourceGroup(t *testing.T) {
	raw := strings.Replace(legacyMigratedLibrary, `"id": "proxy", "name": "Proxy"`, `"id": "airport-grp-custom-abcdef", "name": "Proxy"`, 1)
	raw = strings.Replace(raw, `"final_line_id": "proxy"`, `"final_line_id": "airport-grp-custom-abcdef"`, 1)
	raw = strings.Replace(raw, `{"rule_set_id": "airport-google-com", "line_id": "proxy"}`, `{"rule_set_id": "airport-google-com", "line_id": "airport-grp-custom-abcdef"}`, 1)
	lib := parseLibForTest(t, raw)

	out, _, _, report, err := ImportAndApplyWithNotes(lib, legacyMigratedCreds, []byte(airportClash), ParseOptions{SourceURL: "https://sub.example.com/clash"})
	if err != nil {
		t.Fatalf("re-import failed: %v", err)
	}
	warnings := report.Notes
	count := 0
	for _, g := range out.Groups {
		if g.Name == "Proxy" {
			count++
		}
	}
	if count != 1 {
		t.Errorf("expected exactly one Proxy group, got %d: %+v", count, out.Groups)
	}
	proxy := groupByID(t, out, "airport-grp-custom-abcdef")
	sg := stableLineIDForTest("airport", "SG-01", model.LineTypeShadowsocks)
	if proxy.Members[len(proxy.Members)-1] != sg {
		t.Errorf("the kept group must pick up the new node: %v", proxy.Members)
	}
	if !containsWarning(warnings, "来源「Airport」已存在") {
		t.Errorf("expected the source-exists notice, got %v", warnings)
	}
}

// A source that once generated a scenario (its rule sets carry generated IDs) and lost it is told
// so; when the source also holds rule sets from the legacy migration, deleting it is not suggested.
func TestDeletedScenarioNoticeDependsOnRuleSetOrigin(t *testing.T) {
	lib := &model.Library{
		Sources: []model.Source{{ID: "src"}},
		RuleSets: []model.RuleSet{
			{ID: ruleSetIDBase("src", "x"), SourceID: "src"},
		},
	}
	if got := sourceRuleSetOrigin(lib, "src"); got != parsedRuleSets {
		t.Fatalf("origin = %v, want parsed", got)
	}
	if n := keptRuleSetsNotice("S", parsedRuleSets); !strings.Contains(n, "删除来源后重新导入") {
		t.Errorf("parsed rule sets: %q", n)
	}
	lib.RuleSets = append(lib.RuleSets, model.RuleSet{ID: "src-rs-example-com", SourceID: "src"})
	if got := sourceRuleSetOrigin(lib, "src"); got != mixedRuleSets {
		t.Fatalf("origin = %v, want mixed", got)
	}
	if n := keptRuleSetsNotice("S", mixedRuleSets); strings.Contains(n, "删除来源") || !strings.Contains(n, "已被删除") {
		t.Errorf("mixed rule sets: %q", n)
	}
	lib.RuleSets = lib.RuleSets[1:]
	if got := sourceRuleSetOrigin(lib, "src"); got != migratedRuleSets {
		t.Fatalf("origin = %v, want migrated", got)
	}
}

// Two sources whose IDs share the first 20 characters share the group ID prefix; the hash in a
// generated group ID still tells whose group it is, whatever its members.
func TestSourceGroupsAreToldApartByTheirIDHash(t *testing.T) {
	const idA, idB = "my-very-long-subscription-a", "my-very-long-subscription-b"
	if ownedGroupIDPrefix(idA) != ownedGroupIDPrefix(idB) {
		t.Fatalf("test IDs must share the prefix")
	}
	lib := &model.Library{
		Sources: []model.Source{{ID: idA}, {ID: idB}},
		Lines: []model.Line{
			{ID: "a1", SourceID: idA}, {ID: "b1", SourceID: idB},
		},
		Groups: []model.LineGroup{
			{ID: groupIDBase(idA, "Proxy"), Name: "Proxy", Members: []string{"b1"}},
			{ID: groupIDBase(idB, "Proxy"), Name: "Proxy", Members: []string{"a1", "b1"}},
			{ID: groupIDBase(idB, "Auto") + "-2", Name: "Auto", Members: []string{"a1"}},
			// Renamed: the hash verifies for nobody, so the members decide as before.
			{ID: groupIDBase(idA, "Old"), Name: "Renamed", Members: []string{"a1"}},
		},
	}
	got := sourceGroupIDs(lib, idA, map[string]bool{"a1": true})
	want := map[string]bool{groupIDBase(idA, "Proxy"): true, groupIDBase(idA, "Old"): true}
	if len(got) != len(want) {
		t.Fatalf("groups of A = %v, want %v", got, want)
	}
	for id := range want {
		if !got[id] {
			t.Errorf("groups of A = %v, missing %q", got, id)
		}
	}
	gotB := sourceGroupIDs(lib, idB, map[string]bool{"b1": true})
	if !gotB[groupIDBase(idB, "Proxy")] || !gotB[groupIDBase(idB, "Auto")+"-2"] || gotB[groupIDBase(idA, "Proxy")] {
		t.Errorf("groups of B = %v", gotB)
	}
}

// The headline only reports what the engine did: a user who disabled every node is not told, and the
// scenarios are only said to have fallen back to direct when one did.
func TestAllDisabledHeadlineOnlyForEngineRejections(t *testing.T) {
	const subURL = "https://sub.example.com/user-disabled.yaml"
	lib, creds, _, _, err := ImportAndApply(nil, nil, []byte(deletedScenarioSubV1), ParseOptions{SourceName: "机场", SourceURL: subURL})
	if err != nil {
		t.Fatalf("import failed: %v", err)
	}
	var sourceID string
	for i := range lib.Lines {
		lib.Lines[i].Enabled = model.BoolPtr(false)
		sourceID = lib.Lines[i].SourceID
	}
	for i := range lib.Scenarios {
		lib.Scenarios[i].Rules = nil
		lib.Scenarios[i].FinalLineID = model.LineDirect
	}
	lib.Groups = nil
	if err := lib.Validate(); err != nil {
		t.Fatalf("edited library invalid: %v", err)
	}
	_, _, warnings, err := RefreshWithWarnings(lib, creds, sourceID, []byte(deletedScenarioSubV1))
	if err != nil {
		t.Fatalf("refresh failed: %v", err)
	}
	if containsWarning(warnings, "全部被停用") {
		t.Errorf("nodes the user disabled must not produce the headline: %v", warnings)
	}

	// Every node refused by the engine, but no scenario uses the source: no "fell back" claim.
	_, _, _, warnings, err = ImportAndApply(nil, nil, []byte(allRejectedSub), ParseOptions{SourceName: "坏机场", SourceURL: "https://sub.example.com/all-bad.yaml", LinesOnly: true})
	if err != nil {
		t.Fatalf("import failed: %v", err)
	}
	if len(warnings) == 0 || warnings[0] != "来源「坏机场」的 2 个节点全部被停用" {
		t.Errorf("expected the plain headline first, got %v", warnings)
	}
}
