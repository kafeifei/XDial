package subscription

import (
	"strings"
	"testing"

	"github.com/kafeifei/xdial/core/model"
)

// disableChain disables HK-01 and Chain (Chain keeping HK-01 as its front proxy, which validation
// accepts for a line nothing uses).
func disableChain(t *testing.T, lib *model.Library) {
	t.Helper()
	lineNamed(t, lib, "HK-01").Enabled = model.BoolPtr(false)
	lineNamed(t, lib, "Chain").Enabled = model.BoolPtr(false)
	if err := lib.Validate(); err != nil {
		t.Fatal(err)
	}
}

// The hint on how a dropped front proxy comes back names the way the source is merged again: a
// subscription is refreshed, a source imported from text is imported again under the same name (or
// with the name left empty, for the unnamed import source). The promise holds.
func TestRestoreHintFollowsHowTheSourceIsMergedAgain(t *testing.T) {
	const head = "线路「Chain」的前置代理「HK-01」已停用，已取消前置代理（这条线路本身当前也已停用）；"
	for _, tc := range []struct {
		label string
		opts  ParseOptions
		want  string
	}{
		{"named text import", ParseOptions{SourceName: "我的节点"}, head + "启用「HK-01」后，用同一个来源名称「我的节点」再次导入同一份内容时会恢复前置代理"},
		{"unnamed text import", ParseOptions{}, head + "启用「HK-01」后，来源名称留空再次导入同一份内容时会恢复前置代理"},
		{"subscription", ParseOptions{SourceName: "机场", SourceURL: "https://example.com/sub"}, head + "启用「HK-01」后，下次刷新订阅会恢复前置代理"},
	} {
		lib, creds, res, _, err := ImportAndApply(nil, nil, []byte(chainSub), tc.opts)
		if err != nil {
			t.Fatal(err)
		}
		if tc.label == "unnamed text import" && res.Source.ID != unnamedImportSourceID {
			t.Fatalf("%s: source ID %q", tc.label, res.Source.ID)
		}
		disableChain(t, lib)
		// Merged again the way the hint is about: a refresh for the subscription, the same import
		// for the others.
		mergeAgain := func(lib *model.Library, creds model.Credentials) (*model.Library, model.Credentials, MergeReport) {
			if tc.opts.SourceURL != "" {
				out, outCreds, report, err := RefreshWithNotes(lib, creds, res.Source.ID, []byte(chainSub))
				if err != nil {
					t.Fatal(err)
				}
				return out, outCreds, report
			}
			out, outCreds, again, report, err := ImportAndApplyWithNotes(lib, creds, []byte(chainSub), tc.opts)
			if err != nil {
				t.Fatal(err)
			}
			if again.Source.ID != res.Source.ID || len(out.Sources) != 1 {
				t.Fatalf("%s: the import must land on the same source: %q vs %q", tc.label, again.Source.ID, res.Source.ID)
			}
			return out, outCreds, report
		}
		out, outCreds, report := mergeAgain(lib, creds)
		if got := frontProxyWarnings(report.Warnings); len(got) != 1 || got[0] != tc.want {
			t.Errorf("%s: want %q, got %v", tc.label, tc.want, got)
		}
		lineNamed(t, out, "HK-01").Enabled = nil
		out, _, _ = mergeAgain(out, outCreds)
		if d := detourOf(*lineNamed(t, out, "Chain")); d != lineNamed(t, out, "HK-01").ID {
			t.Errorf("%s: doing what the hint says must restore the front proxy, detour = %q", tc.label, d)
		}
	}

	// A front proxy the engine refuses needs content in which it is fixed: no "same content".
	const sub = `
proxies:
  - {name: Front, type: vless, server: 2.2.2.2, port: 443, uuid: b831381d-6324-4d53-ad4f-8cda48b30811, flow: xtls-rprx-vision-udp443, tls: true, servername: a.example.com}
  - {name: Chained, type: trojan, server: 3.3.3.3, port: 443, password: pw, sni: a.example.com, dialer-proxy: Front}
`
	_, _, _, warnings, err := ImportAndApply(nil, nil, []byte(sub), ParseOptions{SourceName: "链式"})
	if err != nil {
		t.Fatal(err)
	}
	want := "线路「Chained」的前置代理「Front」已被引擎停用，已取消前置代理，该线路将直接连接；导入内容里的「Front」能被引擎加载后，用同一个来源名称「链式」再次导入时会恢复前置代理"
	if !containsWarning(warnings, want) {
		t.Errorf("want %q, got %v", want, warnings)
	}
}

// A line of the user's own (家宽) goes through the subscription node HK-01, which the user disabled
// for a while. Refreshing the subscription does not take the front proxy away: the refresh did not
// make HK-01 unusable, and validation accepts the state since nothing uses 家宽. Only when the
// subscription drops HK-01 does 家宽 lose it, reported once.
func TestOtherLinesKeepFrontProxiesTheRefreshDidNotBreak(t *testing.T) {
	lib, creds, _, _, err := ImportAndApply(nil, nil, []byte(chainSub), ParseOptions{SourceName: "机场", SourceID: "a", SourceURL: "https://example.com/a"})
	if err != nil {
		t.Fatal(err)
	}
	hk := lineNamed(t, lib, "HK-01").ID
	lib.Lines = append(lib.Lines, model.Line{ID: "home", Name: "家宽", Type: model.LineTypeSOCKS, Server: "home.example.com", ServerPort: 1080, Extra: map[string]any{"detour": hk}})
	disableChain(t, lib)

	refresh := func(lib *model.Library, creds model.Credentials, content string) (*model.Library, model.Credentials, []string) {
		t.Helper()
		out, outCreds, report, err := RefreshWithNotes(lib, creds, "a", []byte(content))
		if err != nil {
			t.Fatal(err)
		}
		compileEveryScenario(t, out, outCreds)
		var mine []string
		for _, w := range report.Warnings {
			if strings.Contains(w, "家宽") {
				mine = append(mine, w)
			}
		}
		return out, outCreds, mine
	}

	out, outCreds, got := refresh(lib, creds, chainSub)
	if d := detourOf(*lineNamed(t, out, "家宽")); d != hk || len(got) != 0 {
		t.Errorf("unchanged refresh: 家宽 keeps its front proxy quietly, detour = %q, warnings %v", d, got)
	}
	enabled, _ := cloneLibrary(out)
	lineNamed(t, enabled, "HK-01").Enabled = nil
	again, _, got := refresh(enabled, outCreds, chainSub)
	if d := detourOf(*lineNamed(t, again, "家宽")); d != hk || len(got) != 0 {
		t.Errorf("HK-01 enabled again: 家宽 still goes through it, detour = %q, warnings %v", d, got)
	}

	const withoutHK = `
proxies:
  - {name: JP-01, type: trojan, server: jp.example.com, port: 443, password: pw-jp, sni: jp.example.com}
  - {name: Chain, type: trojan, server: chain.example.com, port: 443, password: pw-chain, sni: chain.example.com}
proxy-groups:
  - {name: Proxy, type: select, proxies: [Chain, JP-01]}
rules:
  - MATCH,Proxy
`
	gone, goneCreds, got := refresh(out, outCreds, withoutHK)
	if d := detourOf(*lineNamed(t, gone, "家宽")); d != "" || len(got) != 1 || got[0] != "线路「家宽」的前置代理「HK-01」在订阅里已不存在，已取消前置代理，该线路将直接连接" {
		t.Errorf("HK-01 gone: 家宽 loses it, reported once; detour = %q, warnings %v", d, got)
	}
	if _, _, got := refresh(gone, goneCreds, withoutHK); len(got) != 0 {
		t.Errorf("already reported: %v", got)
	}
}

// A front proxy kept on a node the user disabled is only valid while no scenario reaches the line.
// When the refresh itself makes a scenario reach it (a fallback exit moving to a group that lists
// it), the line loses the front proxy after all, and the refresh does not fail validation.
func TestKeptFrontProxyGoesOnceAScenarioReachesTheLine(t *testing.T) {
	lib, creds, _, _, err := ImportAndApply(nil, nil, []byte(chainSub), ParseOptions{SourceName: "机场", SourceID: "a", SourceURL: "https://example.com/a"})
	if err != nil {
		t.Fatal(err)
	}
	hk, jp := lineNamed(t, lib, "HK-01").ID, lineNamed(t, lib, "JP-01").ID
	lib.Lines = append(lib.Lines, model.Line{ID: "home", Name: "家宽", Type: model.LineTypeSOCKS, Server: "home.example.com", ServerPort: 1080, Extra: map[string]any{"detour": hk}})
	// 家里 follows the source and lists 家宽; nothing uses it yet. 去日本 goes to JP-01.
	lib.Groups = append([]model.LineGroup{{ID: "home-group", Name: "家里", Mode: model.GroupModeSelector, FollowSourceID: "a", Members: []string{"home"}}}, lib.Groups...)
	lib.Scenarios = append(lib.Scenarios, model.Scenario{ID: "to-jp", Name: "去日本", FinalLineID: jp})
	disableChain(t, lib)

	// JP-01 leaves: 去日本 falls back to 家里, which reaches 家宽.
	const withoutJP = `
proxies:
  - {name: HK-01, type: trojan, server: hk.example.com, port: 443, password: pw-hk, sni: hk.example.com}
  - {name: SG-01, type: trojan, server: sg.example.com, port: 443, password: pw-sg, sni: sg.example.com}
  - {name: Chain, type: trojan, server: chain.example.com, port: 443, password: pw-chain, sni: chain.example.com, dialer-proxy: HK-01}
proxy-groups:
  - {name: Proxy, type: select, proxies: [Chain, HK-01, SG-01]}
rules:
  - MATCH,Proxy
`
	out, outCreds, report, err := RefreshWithNotes(lib, creds, "a", []byte(withoutJP))
	if err != nil {
		t.Fatalf("the refresh must not fail validation: %v", err)
	}
	for _, sc := range out.Scenarios {
		if sc.ID == "to-jp" && sc.FinalLineID != "home-group" {
			t.Fatalf("去日本 should fall back to 家里, got %q", sc.FinalLineID)
		}
	}
	if d := detourOf(*lineNamed(t, out, "家宽")); d != "" {
		t.Errorf("家宽 is in use now and cannot keep a disabled front proxy: %q", d)
	}
	if !containsWarning(report.Warnings, "线路「家宽」的前置代理「HK-01」已停用，已取消前置代理，该线路将直接连接") {
		t.Errorf("the dropped front proxy must be reported: %v", report.Warnings)
	}
	compileEveryScenario(t, out, outCreds)
}

// A SOCKS node with TLS is imported as plain SOCKS, as the warning says, in every format: the line
// carries no TLS settings (the engine's SOCKS outbound has none, so nothing changes for the
// engine), and a line an earlier import left with them comes out of the next refresh without them.
func TestSOCKSWithTLSIsImportedWithoutTLS(t *testing.T) {
	for _, tc := range []struct {
		format, content, warning string
	}{
		{"Clash", "proxies:\n  - {name: S, type: socks5, server: s.example.com, port: 1080, username: u, password: p, tls: true, sni: s.example.com}\n",
			`Clash 节点 "S" (socks) 配置了 TLS，但 sing-box socks 出站不支持 TLS，将按明文 SOCKS 导入`},
		{"Surge", "[Proxy]\nS = socks5-tls, s.example.com, 1080, u, p, sni=s.example.com\n",
			`Surge 节点 "S" (socks5-tls) 配置了 TLS，但 sing-box socks 出站不支持 TLS，将按明文 SOCKS 导入`},
		{"URI", "socks5://u:p@s.example.com:1080?tls=1&sni=s.example.com#S\n",
			`节点 "S" (socks) 配置了 TLS，但 sing-box socks 出站不支持 TLS，将按明文 SOCKS 导入`},
	} {
		lib, creds, res, warnings, err := ImportAndApply(nil, nil, []byte(tc.content), ParseOptions{SourceName: tc.format, SourceURL: "https://example.com/" + tc.format})
		if err != nil {
			t.Fatalf("%s: %v", tc.format, err)
		}
		if !containsWarning(warnings, tc.warning) {
			t.Errorf("%s: the warning stays: %v", tc.format, warnings)
		}
		s := lineNamed(t, lib, "S")
		if s.Type != model.LineTypeSOCKS || s.TLS != nil || s.CredentialRef == "" {
			t.Errorf("%s: plain SOCKS without TLS settings: %+v", tc.format, s)
		}
		compileEveryScenario(t, lib, creds)

		// A line stored with TLS settings by an earlier build loses them on the next refresh.
		s.TLS = &model.TLSOptions{Enabled: true, ServerName: "s.example.com"}
		out, _, _, err := RefreshWithNotes(lib, creds, res.Source.ID, []byte(tc.content))
		if err != nil {
			t.Fatal(err)
		}
		if got := lineNamed(t, out, "S"); got.TLS != nil {
			t.Errorf("%s: the refresh leaves the stored TLS settings: %+v", tc.format, got.TLS)
		}
	}
}
