package legacy

import (
	"slices"
	"strings"
	"testing"

	"github.com/kafeifei/xdial/core/model"
	"github.com/kafeifei/xdial/core/subscription"
)

const legacyWithClashSubscription = `{
  "schemaVersion": 3,
  "activeScenarioID": "sc1",
  "profiles": [
    {
      "id": "p1", "name": "主配置",
      "profile": {
        "lines": [ { "id": "own", "name": "自建", "type": "shadowsocks", "ss_server": "9.9.9.9", "ss_port": 8388, "ss_method": "aes-256-gcm", "ss_password": "pw" } ],
        "rule_sets": [ { "id": "r1", "name": "工作", "type": "manual", "domains": ["work.example.com"] } ],
        "subscriptions": [
          {
            "id": "sub1", "name": "Airport", "url": "https://sub.example.com/clash", "enabled": true,
            "lines": [
              { "id": "n1", "name": "HK-01", "type": "shadowsocks", "ss_server": "1.1.1.1", "ss_port": 8388, "ss_method": "aes-256-gcm", "ss_password": "pw1" },
              { "id": "n2", "name": "JP-01", "type": "shadowsocks", "ss_server": "1.1.1.2", "ss_port": 8388, "ss_method": "aes-256-gcm", "ss_password": "pw2" },
              { "id": "n3", "name": "US-01", "enabled": false, "type": "shadowsocks", "ss_server": "1.1.1.3", "ss_port": 8388, "ss_method": "aes-256-gcm", "ss_password": "pw3" }
            ],
            "proxy_groups": [
              { "name": "Proxy", "type": "url-test", "proxies": ["HK-01", "JP-01", "US-01"] },
              { "name": "HK", "type": "select", "proxies": ["HK-01", "JP-01"], "selected": "JP-01" }
            ],
            "rules": [
              { "type": "DOMAIN-SUFFIX", "value": "google.com", "group": "Proxy" },
              { "type": "FINAL", "value": "", "group": "Proxy" }
            ]
          }
        ]
      }
    }
  ],
  "scenarios": [
    { "id": "sc1", "name": "日常", "default_subscription_id": "sub1",
      "bindings": [ { "rule_set_id": "r1", "line_id": "own" } ] }
  ]
}`

const migratedAirportClash = `proxies:
  - {name: "HK-01", type: ss, server: 1.1.1.1, port: 8388, cipher: aes-256-gcm, password: pw1}
  - {name: "JP-01", type: ss, server: 1.1.1.2, port: 8388, cipher: aes-256-gcm, password: pw2}
  - {name: "US-01", type: ss, server: 1.1.1.3, port: 8388, cipher: aes-256-gcm, password: pw3}
  - {name: "SG-01", type: ss, server: 1.1.1.4, port: 8388, cipher: aes-256-gcm, password: pw4}
proxy-groups:
  - {name: "Proxy", type: url-test, proxies: ["HK-01", "JP-01", "US-01", "SG-01"]}
  - {name: "HK", type: select, proxies: ["HK-01"]}
rules:
  - DOMAIN-SUFFIX,google.com,Proxy
  - MATCH,Proxy
`

func airportSourceID(t *testing.T, lib *model.Library) string {
	t.Helper()
	for _, s := range lib.Sources {
		if s.URL == "https://sub.example.com/clash" {
			return s.ID
		}
	}
	t.Fatalf("migrated subscription source not found: %+v", lib.Sources)
	return ""
}

func lineIDByName(lib *model.Library, sourceID, name string) string {
	for _, ln := range lib.Lines {
		if ln.SourceID == sourceID && ln.Name == name {
			return ln.ID
		}
	}
	return ""
}

func groupNamed(t *testing.T, lib *model.Library, name string) model.LineGroup {
	t.Helper()
	var found []model.LineGroup
	for _, g := range lib.Groups {
		if g.Name == name {
			found = append(found, g)
		}
	}
	if len(found) != 1 {
		t.Fatalf("expected exactly one group %q, got %+v", name, found)
	}
	return found[0]
}

// The migration names a subscription's nodes and proxy groups exactly like importing the same
// subscription does, so the migrated source is recognized by every later refresh.
func TestMigratedSubscriptionUsesTheParseIDs(t *testing.T) {
	res, err := MigratePlaintext([]byte(legacyWithClashSubscription))
	if err != nil {
		t.Fatalf("migration failed: %v", err)
	}
	srcID := airportSourceID(t, res.Library)
	parsed, err := subscription.Parse([]byte(migratedAirportClash), subscription.ParseOptions{SourceID: srcID, SourceName: "Airport", SourceURL: "https://sub.example.com/clash"})
	if err != nil {
		t.Fatalf("parse failed: %v", err)
	}
	for _, ln := range parsed.Lines {
		if ln.Name == "SG-01" {
			continue // not in the legacy library
		}
		if got := lineIDByName(res.Library, srcID, ln.Name); got != ln.ID {
			t.Errorf("node %s: migrated ID %q, a parse gives %q", ln.Name, got, ln.ID)
		}
		if res.Credentials["cred:"+ln.ID] == "" {
			t.Errorf("node %s: credential not stored under the parse's key %q", ln.Name, "cred:"+ln.ID)
		}
	}
	for _, g := range parsed.Groups {
		if got := groupNamed(t, res.Library, g.Name).ID; got != g.ID {
			t.Errorf("group %s: migrated ID %q, a parse gives %q", g.Name, got, g.ID)
		}
	}
}

// Migrate, refresh, refresh with a new node: the node disabled in the old app stays disabled, the
// groups keep their members and selection, the scenario keeps its references, new nodes reach the
// subscription's groups, and nothing is reported as gone or rebuilt.
func TestMigrateThenRefreshKeepsUserState(t *testing.T) {
	res, err := MigratePlaintext([]byte(legacyWithClashSubscription))
	if err != nil {
		t.Fatalf("migration failed: %v", err)
	}
	srcID := airportSourceID(t, res.Library)
	before := res.Library
	proxyBefore := groupNamed(t, before, "Proxy")
	hkBefore := groupNamed(t, before, "HK")
	if hkBefore.Selected != lineIDByName(before, srcID, "JP-01") {
		t.Fatalf("migration lost the HK selection: %+v", hkBefore)
	}

	check := func(label string, lib *model.Library, warnings []string) {
		t.Helper()
		for _, ln := range lib.Lines {
			if ln.SourceID == srcID && ln.Name == "US-01" && ln.IsEnabled() {
				t.Errorf("%s: US-01 was disabled in the old app and must stay disabled", label)
			}
		}
		proxy := groupNamed(t, lib, "Proxy")
		if proxy.ID != proxyBefore.ID || !slices.Equal(proxy.Members[:len(proxyBefore.Members)], proxyBefore.Members) {
			t.Errorf("%s: Proxy changed from %+v to %+v", label, proxyBefore, proxy)
		}
		hk := groupNamed(t, lib, "HK")
		if hk.ID != hkBefore.ID || !slices.Equal(hk.Members, hkBefore.Members) || hk.Selected != hkBefore.Selected {
			t.Errorf("%s: HK changed from %+v to %+v", label, hkBefore, hk)
		}
		for i, sc := range lib.Scenarios {
			old := before.Scenarios[i]
			if sc.FinalLineID != old.FinalLineID || len(sc.Rules) != len(old.Rules) {
				t.Errorf("%s: scenario %s changed: %+v -> %+v", label, sc.Name, old, sc)
			}
		}
		for _, w := range warnings {
			if strings.Contains(w, "原订阅节点已全部变更") || strings.Contains(w, "已不存在") || strings.Contains(w, "已被删除") || strings.Contains(w, "迁移来的") {
				t.Errorf("%s: unexpected warning %q", label, w)
			}
		}
	}

	lib, creds, warnings, err := subscription.RefreshWithWarnings(res.Library, res.Credentials, srcID, []byte(migratedAirportClash))
	if err != nil {
		t.Fatalf("refresh failed: %v", err)
	}
	check("refresh", lib, warnings)
	sg := lineIDByName(lib, srcID, "SG-01")
	if proxy := groupNamed(t, lib, "Proxy"); proxy.Members[len(proxy.Members)-1] != sg {
		t.Errorf("SG-01 must be appended to Proxy: %v", proxy.Members)
	}

	withKR := strings.Replace(migratedAirportClash, "proxy-groups:", "  - {name: \"KR-01\", type: ss, server: 1.1.1.5, port: 8388, cipher: aes-256-gcm, password: pw5}\nproxy-groups:", 1)
	withKR = strings.Replace(withKR, `"SG-01"]}`, `"SG-01", "KR-01"]}`, 1)
	lib2, _, warnings2, err := subscription.RefreshWithWarnings(lib, creds, srcID, []byte(withKR))
	if err != nil {
		t.Fatalf("second refresh failed: %v", err)
	}
	check("second refresh", lib2, warnings2)
	kr := lineIDByName(lib2, srcID, "KR-01")
	if proxy := groupNamed(t, lib2, "Proxy"); kr == "" || proxy.Members[len(proxy.Members)-1] != kr {
		t.Errorf("KR-01 must be appended to Proxy: %v", proxy.Members)
	}

	// Importing the same subscription again finds the source by URL, adds no twin groups and does
	// not claim the source's scenario was deleted (it never had one).
	again, _, _, warnings3, err := subscription.ImportAndApply(res.Library, res.Credentials, []byte(migratedAirportClash), subscription.ParseOptions{SourceURL: "https://sub.example.com/clash"})
	if err != nil {
		t.Fatalf("re-import failed: %v", err)
	}
	check("re-import", again, warnings3)
	if len(again.Groups) != len(before.Groups) || len(again.Scenarios) != len(before.Scenarios) {
		t.Errorf("re-import added groups or scenarios: %d/%d -> %d/%d", len(before.Groups), len(before.Scenarios), len(again.Groups), len(again.Scenarios))
	}
	for _, w := range warnings3 {
		if strings.Contains(w, "删除来源") {
			t.Errorf("re-import must not suggest deleting the migrated source: %q", w)
		}
	}
}
