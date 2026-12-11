package subscription

import (
	"strings"
	"testing"

	"github.com/kafeifei/xdial/core/model"
)

// Chain goes through HK-01 as the subscription declares (Clash dialer-proxy).
const chainSub = `
proxies:
  - {name: HK-01, type: trojan, server: hk.example.com, port: 443, password: pw-hk, sni: hk.example.com}
  - {name: JP-01, type: trojan, server: jp.example.com, port: 443, password: pw-jp, sni: jp.example.com}
  - {name: Chain, type: trojan, server: chain.example.com, port: 443, password: pw-chain, sni: chain.example.com, dialer-proxy: HK-01}
proxy-groups:
  - {name: Proxy, type: select, proxies: [Chain, HK-01, JP-01]}
rules:
  - MATCH,Proxy
`

func frontProxyWarnings(warnings []string) []string {
	var out []string
	for _, w := range warnings {
		if strings.Contains(w, "前置代理") {
			out = append(out, w)
		}
	}
	return out
}

func lineNamed(t *testing.T, lib *model.Library, name string) *model.Line {
	t.Helper()
	for i := range lib.Lines {
		if lib.Lines[i].Name == name {
			return &lib.Lines[i]
		}
	}
	t.Fatalf("no line %q", name)
	return nil
}

// refreshTimes refreshes source "a" with chainSub n times and returns the front proxy warnings of
// each refresh, checking every time that the library still validates and that Chain has no front
// proxy left.
func refreshTimes(t *testing.T, lib *model.Library, creds model.Credentials, n int) (*model.Library, model.Credentials, [][]string) {
	t.Helper()
	var got [][]string
	for i := 0; i < n; i++ {
		out, outCreds, report, err := RefreshWithNotes(lib, creds, "a", []byte(chainSub))
		if err != nil {
			t.Fatal(err)
		}
		if d := detourOf(*lineNamed(t, out, "Chain")); d != "" {
			t.Fatalf("refresh %d: Chain keeps an unusable front proxy %q", i+1, d)
		}
		got = append(got, frontProxyWarnings(report.Warnings))
		lib, creds = out, outCreds
	}
	return lib, creds, got
}

// The subscription names Chain's front proxy again on every refresh and the cleanup drops it again
// while HK-01 is disabled. That is only reported when it changes something: when Chain had the front
// proxy before the refresh. Once it is gone, the refreshes that bring it back and drop it again stay
// quiet.
func TestDroppedFrontProxyIsReportedOnlyWhenItChanges(t *testing.T) {
	imported, creds, _, _, err := ImportAndApply(nil, nil, []byte(chainSub), ParseOptions{SourceName: "机场", SourceID: "a", SourceURL: "https://example.com/a"})
	if err != nil {
		t.Fatal(err)
	}
	hk := lineNamed(t, imported, "HK-01").ID

	// B: the user disabled HK-01 and, as validation asks, removed Chain's front proxy. Chain had no
	// front proxy before any of the refreshes: nothing to report, ever.
	b, _ := cloneLibrary(imported)
	lineNamed(t, b, "HK-01").Enabled = model.BoolPtr(false)
	delete(lineNamed(t, b, "Chain").Extra, "detour")
	if err := b.Validate(); err != nil {
		t.Fatal(err)
	}
	_, _, got := refreshTimes(t, b, creds, 3)
	for i, w := range got {
		if len(w) != 0 {
			t.Errorf("B refresh %d: nothing changed, nothing to report: %v", i+1, w)
		}
	}

	// C: the user disabled both, Chain keeping its front proxy (valid: nothing uses Chain). The first
	// refresh takes the front proxy away and says so, truthfully: enabling HK-01 brings it back.
	c, _ := cloneLibrary(imported)
	lineNamed(t, c, "HK-01").Enabled = model.BoolPtr(false)
	lineNamed(t, c, "Chain").Enabled = model.BoolPtr(false)
	if err := c.Validate(); err != nil {
		t.Fatal(err)
	}
	c, cCreds, got := refreshTimes(t, c, creds, 3)
	want := "线路「Chain」的前置代理「HK-01」已停用，已取消前置代理（这条线路本身当前也已停用）；启用「HK-01」后，下次刷新订阅会恢复前置代理"
	if len(got[0]) != 1 || got[0][0] != want {
		t.Errorf("C refresh 1: one warning %q, got %v", want, got[0])
	}
	for i, w := range got[1:] {
		if len(w) != 0 {
			t.Errorf("C refresh %d: already reported, got %v", i+2, w)
		}
	}

	// What the warning promised: with HK-01 enabled, the next refresh restores the front proxy.
	lineNamed(t, c, "HK-01").Enabled = nil
	out, _, report, err := RefreshWithNotes(c, cCreds, "a", []byte(chainSub))
	if err != nil {
		t.Fatal(err)
	}
	if d := detourOf(*lineNamed(t, out, "Chain")); d != hk {
		t.Errorf("enabling HK-01 must bring the front proxy back, detour = %q", d)
	}
	if w := frontProxyWarnings(report.Warnings); len(w) != 0 {
		t.Errorf("nothing was dropped: %v", w)
	}
}

// The same for a source migrated by an earlier build, whose nodes get their stable IDs during the
// refresh: what Chain had before is looked up under the ID it continues as, and its old front proxy
// under the ID HK-01 continues as.
func TestDroppedFrontProxyIsComparedAcrossRemappedIDs(t *testing.T) {
	library := func(chain string) string {
		return `{
  "schema_version": 1,
  "sources": [{"id": "a", "name": "机场", "kind": "subscription", "url": "https://example.com/a"}],
  "lines": [
    {"id": "old-hk", "name": "HK-01", "source_id": "a", "type": "trojan", "server": "hk.example.com", "server_port": 443, "credential_ref": "cred:hk", "enabled": false, "tls": {"enabled": true, "server_name": "hk.example.com"}},
    {"id": "old-jp", "name": "JP-01", "source_id": "a", "type": "trojan", "server": "jp.example.com", "server_port": 443, "credential_ref": "cred:jp", "tls": {"enabled": true, "server_name": "jp.example.com"}},
    ` + chain + `
  ],
  "scenarios": [{"id": "sc", "name": "日常", "final_line_id": "old-jp"}],
  "settings": {"active_scenario_id": "sc"}
}`
	}
	creds := model.Credentials{"cred:hk": "pw-hk", "cred:jp": "pw-jp", "cred:chain": "pw-chain"}
	const chainLine = `{"id": "old-chain", "name": "Chain", "source_id": "a", "type": "trojan", "server": "chain.example.com", "server_port": 443, "credential_ref": "cred:chain", "tls": {"enabled": true, "server_name": "chain.example.com"}`

	// B: Chain without a front proxy before.
	_, _, got := refreshTimes(t, parseLibForTest(t, library(chainLine+`}`)), creds, 2)
	for i, w := range got {
		if len(w) != 0 {
			t.Errorf("B refresh %d: nothing changed, nothing to report: %v", i+1, w)
		}
	}

	// C: Chain (disabled) with HK-01 as its front proxy before.
	out, _, got := refreshTimes(t, parseLibForTest(t, library(chainLine+`, "enabled": false, "extra": {"detour": "old-hk"}}`)), creds, 2)
	if hk := lineNamed(t, out, "HK-01"); hk.ID == "old-hk" || hk.IsEnabled() {
		t.Fatalf("HK-01 must have been matched to its stable ID and stay disabled: %+v", hk)
	}
	if len(got[0]) != 1 || !strings.Contains(got[0][0], "线路「Chain」的前置代理「HK-01」已停用，已取消前置代理") || len(got[1]) != 0 {
		t.Errorf("C: reported once, on the refresh that took it away, got %v", got)
	}
}
