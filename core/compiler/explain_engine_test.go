package compiler

import (
	"encoding/json"
	"net/netip"
	"slices"
	"strings"
	"testing"

	"github.com/kafeifei/xdial/core/model"

	"github.com/sagernet/sing-box/adapter"
	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing-box/route/rule"
	singjson "github.com/sagernet/sing/common/json"
	M "github.com/sagernet/sing/common/metadata"
	"github.com/sagernet/sing/service"
)

// engineRouter replays the route.rules / route.rule_set section of a compiled configuration with the
// real sing-box rule implementation, so Explain can be compared against what the engine itself decides.
type engineRouter struct {
	adapter.Router // only RuleSet is needed by route rules; anything else must not be called
	ruleSets       map[string]adapter.RuleSet
	rules          []adapter.Rule
	final          string
}

func (r *engineRouter) RuleSet(tag string) (adapter.RuleSet, bool) {
	rs, ok := r.ruleSets[tag]
	return rs, ok
}

func newEngineRouter(t *testing.T, res *CompileResult) *engineRouter {
	t.Helper()
	baseCtx := newCheckBaseContext()
	options, err := singjson.UnmarshalExtendedContext[option.Options](baseCtx, res.SingBoxJSON)
	if err != nil {
		t.Fatalf("decode compiled config: %v", err)
	}
	if options.Route == nil {
		t.Fatalf("compiled config has no route section")
	}
	router := &engineRouter{ruleSets: map[string]adapter.RuleSet{}, final: options.Route.Final}
	ctx := service.ContextWith[adapter.Router](baseCtx, router)
	logger := log.NewNOPFactory().Logger()
	for _, rsOptions := range options.Route.RuleSet {
		for _, tag := range rsOptions.Tag {
			rs, err := rule.NewRuleSet(ctx, logger, tag, rsOptions)
			if err != nil {
				t.Fatalf("build rule-set %s: %v", tag, err)
			}
			router.ruleSets[tag] = rs
		}
	}
	for i, ruleOptions := range options.Route.Rules {
		r, err := rule.NewRule(ctx, logger, ruleOptions, false)
		if err != nil {
			t.Fatalf("build route rule[%d]: %v", i, err)
		}
		if err := r.Start(); err != nil {
			t.Fatalf("start route rule[%d]: %v", i, err)
		}
		router.rules = append(router.rules, r)
	}
	return router
}

// route returns the outbound tag the engine picks for a TCP connection to host/addr:port
// ("block" for a reject action), walking the rules exactly like sing-box's router does.
func (r *engineRouter) route(host string, addr netip.Addr, port uint16) string {
	metadata := &adapter.InboundContext{Network: "tcp"}
	if host != "" {
		metadata.Destination = M.Socksaddr{Fqdn: host, Port: port}
	} else {
		metadata.Destination = M.SocksaddrFrom(addr, port)
	}
	for _, current := range r.rules {
		metadata.ResetRuleCache()
		if !current.Match(metadata) {
			continue
		}
		switch action := current.Action().(type) {
		case *rule.RuleActionRoute:
			return action.Outbound
		case *rule.RuleActionReject:
			return model.LineBlock
		default:
			if action != nil && action.Type() == C.RuleActionTypeHijackDNS {
				return "hijack-dns"
			}
		}
	}
	return r.final
}

func explainInvertLibrary() *model.Library {
	socks := func(id string) model.Line {
		return model.Line{ID: id, Name: id, Type: model.LineTypeSOCKS, Server: "198.51.100.10", ServerPort: 1080}
	}
	return &model.Library{
		SchemaVersion: model.CurrentSchemaVersion,
		Lines:         []model.Line{socks("out-domain"), socks("out-ip"), socks("out-mixed"), socks("out-port"), socks("out-final")},
		RuleSets: []model.RuleSet{
			{ID: "rs-domain", Name: "纯域名", Kind: model.RuleSetInline, DomainSuffixes: []string{"corp.example"}, Domains: []string{"exact.example"}},
			{ID: "rs-ip", Name: "纯 IP", Kind: model.RuleSetInline, IPCIDRs: []string{"203.0.113.0/24"}},
			{ID: "rs-mixed", Name: "混合", Kind: model.RuleSetInline, DomainSuffixes: []string{"corp.example"}, IPCIDRs: []string{"203.0.113.0/24"}},
			{ID: "rs-port", Name: "端口", Kind: model.RuleSetInline, DomainSuffixes: []string{"corp.example"}, Ports: []uint16{22}},
		},
		Scenarios: []model.Scenario{
			{ID: "inv-domain", Name: "反选纯域名", FinalLineID: "out-final", Rules: []model.ScenarioRule{{RuleSetID: "rs-domain", LineID: "out-domain", Invert: true}}},
			{ID: "inv-ip", Name: "反选纯 IP", FinalLineID: "out-final", Rules: []model.ScenarioRule{{RuleSetID: "rs-ip", LineID: "out-ip", Invert: true}}},
			{ID: "inv-mixed", Name: "反选混合", FinalLineID: "out-final", Rules: []model.ScenarioRule{{RuleSetID: "rs-mixed", LineID: "out-mixed", Invert: true}}},
			{ID: "inv-port", Name: "反选含端口", FinalLineID: "out-final", Rules: []model.ScenarioRule{{RuleSetID: "rs-port", LineID: "out-port", Invert: true}}},
		},
		Settings: model.Settings{ActiveScenarioID: "inv-domain"},
	}
}

type invertTarget struct {
	target string
	host   string
	addr   netip.Addr
	port   uint16
}

func invertTargets() []invertTarget {
	ip := netip.MustParseAddr
	return []invertTarget{
		{target: "www.corp.example:443", host: "www.corp.example", port: 443},
		{target: "exact.example:443", host: "exact.example", port: 443},
		{target: "public.example.org:443", host: "public.example.org", port: 443},
		{target: "public.example.org:22", host: "public.example.org", port: 22},
		{target: "www.corp.example:22", host: "www.corp.example", port: 22},
		{target: "203.0.113.7:443", addr: ip("203.0.113.7"), port: 443},
		{target: "203.0.113.7:22", addr: ip("203.0.113.7"), port: 22},
		{target: "93.184.216.34:443", addr: ip("93.184.216.34"), port: 443},
		{target: "93.184.216.34:22", addr: ip("93.184.216.34"), port: 22},
	}
}

// TestExplainInvertedRulesMatchCompiledRouteRules fixes the three shapes buildScenarioRouteRule emits
// for an inverted scenario rule (pure domain, pure IP, anything else) and checks, target by target,
// that Explain picks the same exit as the real sing-box rule engine fed with the compiled rules.
func TestExplainInvertedRulesMatchCompiledRouteRules(t *testing.T) {
	lib := explainInvertLibrary()
	if err := lib.Validate(); err != nil {
		t.Fatalf("fixture library invalid: %v", err)
	}
	noV6 := false

	// want is the exit expected from first principles; it guards against Explain and the engine
	// harness drifting together.
	cases := []struct {
		scenario  string
		ruleSetID string
		invertOut string
		shape     string
		want      map[string]string
	}{
		{
			scenario: "inv-domain", ruleSetID: "rs-domain", invertOut: "out-domain", shape: "domain-and-not-set",
			want: map[string]string{
				"www.corp.example:443":   "out-final",  // 命中规则集 → 反选不命中
				"exact.example:443":      "out-final",  // 命中规则集 → 反选不命中
				"public.example.org:443": "out-domain", // 有域名且未命中 → 反选命中
				"public.example.org:22":  "out-domain",
				"www.corp.example:22":    "out-final",
				"203.0.113.7:443":        "out-final", // 纯 IP 目标不参与纯域名反选
				"203.0.113.7:22":         "out-final",
				"93.184.216.34:443":      "out-final",
				"93.184.216.34:22":       "out-final",
			},
		},
		{
			scenario: "inv-ip", ruleSetID: "rs-ip", invertOut: "out-ip", shape: "no-domain-and-not-set",
			want: map[string]string{
				"www.corp.example:443":   "out-final", // 域名目标不参与纯 IP 反选
				"exact.example:443":      "out-final",
				"public.example.org:443": "out-final",
				"public.example.org:22":  "out-final",
				"www.corp.example:22":    "out-final",
				"203.0.113.7:443":        "out-final", // 命中 CIDR → 反选不命中
				"203.0.113.7:22":         "out-final",
				"93.184.216.34:443":      "out-ip", // 无域名且未命中 CIDR → 反选命中
				"93.184.216.34:22":       "out-ip",
			},
		},
		{
			scenario: "inv-mixed", ruleSetID: "rs-mixed", invertOut: "out-mixed", shape: "not-set",
			want: map[string]string{
				"www.corp.example:443":   "out-final", // 域名命中 → 反选不命中
				"exact.example:443":      "out-mixed", // rs-mixed 不含该精确域名
				"public.example.org:443": "out-mixed", // 域名未命中、无 IP 可比 → 反选命中
				"public.example.org:22":  "out-mixed",
				"www.corp.example:22":    "out-final",
				"203.0.113.7:443":        "out-final", // CIDR 命中 → 反选不命中
				"203.0.113.7:22":         "out-final",
				"93.184.216.34:443":      "out-mixed", // 无域名可比、CIDR 未命中 → 反选命中
				"93.184.216.34:22":       "out-mixed",
			},
		},
		{
			scenario: "inv-port", ruleSetID: "rs-port", invertOut: "out-port", shape: "not-set",
			want: map[string]string{
				"www.corp.example:443":   "out-final", // 域名命中
				"exact.example:443":      "out-port",
				"public.example.org:443": "out-port",
				"public.example.org:22":  "out-final", // 端口命中
				"www.corp.example:22":    "out-final",
				"203.0.113.7:443":        "out-port", // IP 目标：域名条件无从命中，端口未命中 → 反选命中
				"203.0.113.7:22":         "out-final",
				"93.184.216.34:443":      "out-port",
				"93.184.216.34:22":       "out-final",
			},
		},
	}

	for _, tc := range cases {
		t.Run(tc.scenario, func(t *testing.T) {
			res, err := Compile(lib, CompileOptions{
				ScenarioID:                         tc.scenario,
				DisableLocalRuleSetMaterialization: true,
				HostHasGlobalIPv6:                  &noV6,
			})
			if err != nil {
				t.Fatalf("Compile: %v", err)
			}
			if got := invertedRouteRuleShape(t, res, tc.ruleSetID); got != tc.shape {
				t.Fatalf("compiled inverted route rule shape for %s = %q, want %q (compile.go changed: update Explain to match)", tc.ruleSetID, got, tc.shape)
			}
			engine := newEngineRouter(t, res)

			for _, target := range invertTargets() {
				engineOut := engine.route(target.host, target.addr, target.port)
				explained, err := Explain(lib, tc.scenario, target.target)
				if err != nil {
					t.Fatalf("Explain(%s): %v", target.target, err)
				}
				if want := tc.want[target.target]; engineOut != want {
					t.Errorf("%s: sing-box engine routed to %q, want %q", target.target, engineOut, want)
				}
				if explained.SelectedLineID != engineOut {
					t.Errorf("%s: Explain selected %q (%s) but the compiled rules route to %q", target.target, explained.SelectedLineID, explained.MatchedReason, engineOut)
				}
				hitInvert := engineOut == tc.invertOut
				if hitInvert && (explained.MatchedRuleIndex != 0 || explained.MatchedRuleSetID != tc.ruleSetID || !strings.Contains(explained.MatchedReason, "取反")) {
					t.Errorf("%s: expected inverted rule hit, got index=%d rule_set=%q reason=%q", target.target, explained.MatchedRuleIndex, explained.MatchedRuleSetID, explained.MatchedReason)
				}
				if explained.IsFallback == hitInvert {
					t.Errorf("%s: is_fallback=%v but inverted rule hit=%v", target.target, explained.IsFallback, hitInvert)
				}
			}
		})
	}
}

// TestExplainInvertedRuleWithoutPort covers targets given without a port: the engine always knows
// the port, so Explain evaluates port conditions as not matched and says so.
func TestExplainInvertedRuleWithoutPort(t *testing.T) {
	lib := explainInvertLibrary()

	res, err := Explain(lib, "inv-port", "public.example.org")
	if err != nil {
		t.Fatalf("Explain: %v", err)
	}
	if res.SelectedLineID != "out-port" || res.IsFallback {
		t.Fatalf("expected inverted hit on out-port, got %+v", res)
	}
	if !strings.Contains(res.MatchedReason, "目标未指定端口") {
		t.Fatalf("expected the reason to mention the assumed port, got %q", res.MatchedReason)
	}

	// The domain condition still wins without a port.
	res, err = Explain(lib, "inv-port", "www.corp.example")
	if err != nil {
		t.Fatalf("Explain: %v", err)
	}
	if res.SelectedLineID != "out-final" || !res.IsFallback {
		t.Fatalf("expected fallback to final for a positive domain hit under invert, got %+v", res)
	}

	// Bare targets on the single-dimension shapes keep their gating.
	for _, tc := range []struct{ scenario, target, want string }{
		{"inv-domain", "public.example.org", "out-domain"},
		{"inv-domain", "93.184.216.34", "out-final"},
		{"inv-ip", "public.example.org", "out-final"},
		{"inv-ip", "93.184.216.34", "out-ip"},
		{"inv-mixed", "public.example.org", "out-mixed"},
		{"inv-mixed", "93.184.216.34", "out-mixed"},
		{"inv-mixed", "203.0.113.7", "out-final"},
		// Neither dimension of rs-port (domain suffix + port) can be evaluated for a bare IP: the
		// engine cannot match any of its conditions either, so the inverted rule hits.
		{"inv-port", "93.184.216.34", "out-port"},
	} {
		got, err := Explain(lib, tc.scenario, tc.target)
		if err != nil {
			t.Fatalf("Explain(%s, %s): %v", tc.scenario, tc.target, err)
		}
		if got.SelectedLineID != tc.want {
			t.Errorf("Explain(%s, %s) = %q, want %q", tc.scenario, tc.target, got.SelectedLineID, tc.want)
		}
	}
}

// invertedRouteRuleShape classifies the compiled route rule that references ruleSetID.
func invertedRouteRuleShape(t *testing.T, res *CompileResult, ruleSetID string) string {
	t.Helper()
	var cfg struct {
		Route struct {
			Rules []map[string]any `json:"rules"`
		} `json:"route"`
	}
	if err := json.Unmarshal(res.SingBoxJSON, &cfg); err != nil {
		t.Fatalf("decode compiled JSON: %v", err)
	}
	refersTo := func(m map[string]any) bool {
		tags, _ := m["rule_set"].([]any)
		for _, tag := range tags {
			if tag == ruleSetID {
				return true
			}
		}
		return false
	}
	for _, r := range cfg.Route.Rules {
		if refersTo(r) {
			if r["invert"] == true {
				return "not-set"
			}
			return "set"
		}
		if r["type"] != "logical" || r["mode"] != "and" {
			continue
		}
		subs, _ := r["rules"].([]any)
		if len(subs) != 2 {
			continue
		}
		gate, _ := subs[0].(map[string]any)
		set, _ := subs[1].(map[string]any)
		if gate == nil || set == nil || !refersTo(set) || set["invert"] != true {
			continue
		}
		if _, hasGate := gate["domain_regex"]; !hasGate {
			continue
		}
		if gate["invert"] == true {
			return "no-domain-and-not-set"
		}
		return "domain-and-not-set"
	}
	t.Fatalf("no compiled route rule references rule-set %s", ruleSetID)
	return ""
}

// TestExplainIsFallbackOnlyForScenarioFinal fixes when is_fallback is reported: only when the target
// really lands on the scenario's default exit, and the key is always present in the JSON output.
func TestExplainIsFallbackOnlyForScenarioFinal(t *testing.T) {
	lib := &model.Library{
		SchemaVersion: model.CurrentSchemaVersion,
		Lines: []model.Line{
			{ID: "proxy", Name: "Proxy", Type: model.LineTypeSOCKS, Server: "198.51.100.10", ServerPort: 1080},
			{ID: "corp", Name: "Corp", Type: model.LineTypeSOCKS, Server: "198.51.100.11", ServerPort: 1080},
		},
		RuleSets: []model.RuleSet{
			{ID: "rs-corp", Name: "Corp", Kind: model.RuleSetInline, DomainSuffixes: []string{"corp.example"}},
			// Routes to the very line that is also the scenario default: still a rule hit, not a fallback.
			{ID: "rs-same-as-final", Name: "Same", Kind: model.RuleSetInline, DomainSuffixes: []string{"same.example"}},
		},
		Scenarios: []model.Scenario{{
			ID: "s", Name: "S", FinalLineID: "proxy",
			Rules: []model.ScenarioRule{
				{RuleSetID: "rs-corp", LineID: "corp"},
				{RuleSetID: "rs-same-as-final", LineID: "proxy"},
			},
		}},
		Settings: model.Settings{ActiveScenarioID: "s"},
	}
	if err := lib.Validate(); err != nil {
		t.Fatalf("fixture library invalid: %v", err)
	}

	for _, tc := range []struct {
		target       string
		wantLine     string
		wantFallback bool
	}{
		{"unmatched.example.org:443", "proxy", true},
		{"8.8.8.8:443", "proxy", true},
		{"www.corp.example:443", "corp", false},
		{"www.same.example:443", "proxy", false},
		// Built-in private-network protection is not a fallback either.
		{"192.168.1.10:443", model.LineDirect, false},
	} {
		res, err := Explain(lib, "s", tc.target)
		if err != nil {
			t.Fatalf("Explain(%s): %v", tc.target, err)
		}
		if res.SelectedLineID != tc.wantLine {
			t.Errorf("%s: selected %q, want %q (%s)", tc.target, res.SelectedLineID, tc.wantLine, res.MatchedReason)
		}
		if res.IsFallback != tc.wantFallback {
			t.Errorf("%s: is_fallback=%v, want %v (%s)", tc.target, res.IsFallback, tc.wantFallback, res.MatchedReason)
		}
		raw, err := json.Marshal(res)
		if err != nil {
			t.Fatalf("marshal: %v", err)
		}
		var decoded map[string]any
		if err := json.Unmarshal(raw, &decoded); err != nil {
			t.Fatalf("unmarshal: %v", err)
		}
		got, present := decoded["is_fallback"]
		if !present {
			t.Fatalf("%s: is_fallback key missing from JSON %s", tc.target, raw)
		}
		if got != tc.wantFallback {
			t.Errorf("%s: JSON is_fallback=%v, want %v", tc.target, got, tc.wantFallback)
		}
	}
}

// A remote rule set can only be evaluated by the running engine. When one is ordered before the
// point where the offline simulation stops, landing on the final exit is not a verdict: explain must
// not claim a fallback, and has to name the rule sets that may still match.
func TestExplainRemoteRuleSetsMakeTheFallbackUncertain(t *testing.T) {
	lib := &model.Library{
		SchemaVersion: model.CurrentSchemaVersion,
		Lines: []model.Line{
			{ID: "proxy", Name: "Proxy", Type: model.LineTypeSOCKS, Server: "198.51.100.10", ServerPort: 1080},
			{ID: "media", Name: "Media", Type: model.LineTypeSOCKS, Server: "198.51.100.11", ServerPort: 1080},
		},
		RuleSets: []model.RuleSet{
			{ID: "rs-geo-a", Name: "Geo A", Kind: model.RuleSetRemote, URL: "https://example.com/a.srs", Format: "binary"},
			{ID: "rs-local", Name: "Local", Kind: model.RuleSetInline, DomainSuffixes: []string{"local.example"}},
			{ID: "rs-geo-b", Name: "Geo B", Kind: model.RuleSetRemote, URL: "https://example.com/b.srs", Format: "binary"},
		},
		Scenarios: []model.Scenario{
			{
				ID: "remote", Name: "Remote", FinalLineID: "proxy",
				Rules: []model.ScenarioRule{
					{RuleSetID: "rs-geo-a", LineID: "media"},
					{RuleSetID: "rs-local", LineID: model.LineDirect},
					{RuleSetID: "rs-geo-b", LineID: "media"},
					{RuleSetID: "rs-geo-a", LineID: model.LineBlock},
				},
			},
			{
				ID: "plain", Name: "Plain", FinalLineID: "proxy",
				Rules: []model.ScenarioRule{{RuleSetID: "rs-local", LineID: model.LineDirect}},
			},
		},
		Settings: model.Settings{ActiveScenarioID: "remote"},
	}
	if err := lib.Validate(); err != nil {
		t.Fatalf("fixture library invalid: %v", err)
	}

	res, err := Explain(lib, "remote", "unmatched.example.org:443")
	if err != nil {
		t.Fatalf("Explain: %v", err)
	}
	if res.IsFallback {
		t.Errorf("is_fallback must be false while remote rule sets may still match: %+v", res)
	}
	if res.SelectedLineID != "proxy" || res.MatchedRuleIndex != -1 || res.MatchedRuleSetID != "" {
		t.Errorf("the final exit must still be reported as where the target ends up otherwise: %+v", res)
	}
	if !slices.Equal(res.CandidateRemoteRuleSets, []string{"rs-geo-a", "rs-geo-b"}) {
		t.Errorf("candidates = %v, want each remote rule set once, in rule order", res.CandidateRemoteRuleSets)
	}
	const wantReason = "未命中本地可判定的规则；运行时可能命中远程规则集「Geo A」、「Geo B」，否则走兜底出口"
	if res.MatchedReason != wantReason {
		t.Errorf("matched_reason = %q, want %q", res.MatchedReason, wantReason)
	}
	if !slices.Equal(res.CandidateRemoteRuleSetNames, []string{"Geo A", "Geo B"}) {
		t.Errorf("candidate names = %v, want [Geo A Geo B]", res.CandidateRemoteRuleSetNames)
	}
	if res.SelectedLineName != "Proxy" {
		t.Errorf("selected_line_name = %q, want Proxy", res.SelectedLineName)
	}
	if res.DNSPerspective != "经出口「Proxy」隧道加密 DoH 解析" {
		t.Errorf("dns_perspective = %q, want the exit named", res.DNSPerspective)
	}

	// A local rule that matches keeps its verdict; only the remote rule sets before it are listed.
	res, err = Explain(lib, "remote", "www.local.example:443")
	if err != nil {
		t.Fatalf("Explain: %v", err)
	}
	if res.SelectedLineID != model.LineDirect || res.MatchedRuleIndex != 1 || res.IsFallback {
		t.Errorf("unexpected verdict for the local rule: %+v", res)
	}
	if res.MatchedRuleSetName != "Local" || res.SelectedLineName != "直连" {
		t.Errorf("names: rule set %q, exit %q; want Local / 直连", res.MatchedRuleSetName, res.SelectedLineName)
	}
	if want := "命中规则集「Local」域名后缀 local.example"; res.MatchedReason != want {
		t.Errorf("matched_reason = %q, want %q", res.MatchedReason, want)
	}
	if strings.Contains(res.MatchedReason, "rs-local") {
		t.Errorf("matched_reason must not show IDs: %q", res.MatchedReason)
	}
	if !slices.Equal(res.CandidateRemoteRuleSets, []string{"rs-geo-a"}) {
		t.Errorf("candidates = %v, want [rs-geo-a]", res.CandidateRemoteRuleSets)
	}

	// Without remote rule sets nothing is uncertain.
	res, err = Explain(lib, "plain", "unmatched.example.org:443")
	if err != nil {
		t.Fatalf("Explain: %v", err)
	}
	if !res.IsFallback || len(res.CandidateRemoteRuleSets) != 0 || res.MatchedReason != "未命中任何规则，走场景兜底出口 final" {
		t.Errorf("a scenario without remote rule sets must report a plain fallback: %+v", res)
	}
}
