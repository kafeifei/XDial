package model

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestDefaultLibraryValidates(t *testing.T) {
	lib := DefaultLibrary()
	if err := lib.Validate(); err != nil {
		t.Fatalf("DefaultLibrary failed validation: %v", err)
	}
}

func TestValidateCycleAndEndpointConstraints(t *testing.T) {
	lib := &Library{
		SchemaVersion: CurrentSchemaVersion,
		Lines: []Line{
			{ID: "oc-1", Name: "Corp VPN 1", Type: LineTypeOpenConnect, Server: "vpn1.corp.example.com"},
			{ID: "oc-2", Name: "Corp VPN 2", Type: LineTypeOpenConnect, Server: "vpn2.corp.example.com"},
			{ID: "ss-1", Name: "HK 1", Type: LineTypeShadowsocks, Server: "hk1.example.com", ServerPort: 8388, Method: "2022-blake3-aes-128-gcm", CredentialRef: "sec-hk1"},
		},
		Groups: []LineGroup{
			{ID: "g1", Name: "Group 1", Mode: GroupModeSelector, Members: []string{"g2"}},
			{ID: "g2", Name: "Group 2", Mode: GroupModeSelector, Members: []string{"g1"}},
			{ID: "auto", Name: "Auto", Mode: GroupModeURLTest, Members: []string{"oc-1", LineDirect}},
		},
		RuleSets: []RuleSet{
			{ID: "rs-corp", Name: "Corp", Kind: RuleSetInline, DomainSuffixes: []string{"corp.example.com"}},
		},
		Scenarios: []Scenario{
			{
				ID:   "work",
				Name: "Work",
				Rules: []ScenarioRule{
					{RuleSetID: "rs-corp", LineID: "oc-1"},
				},
				FinalLineID: "oc-2",
			},
		},
	}

	err := lib.Validate()
	if err == nil {
		t.Fatal("expected validation errors, got nil")
	}
	msg := err.Error()
	for _, want := range []string{"循环引用：「Group 1」→「Group 2」→「Group 1」", "自动测速组不能包含「直连」", "不能包含端点线路", "最多只能使用 1 条 OpenConnect"} {
		if !strings.Contains(msg, want) {
			t.Errorf("expected validation error containing %q, got: %s", want, msg)
		}
	}
}

func TestValidateRejectsScenarioReferencingEmptyOrDisabledGroup(t *testing.T) {
	// 1. Group with 0 members referenced by scenario FinalLineID -> rejected
	libEmptyFinal := &Library{
		SchemaVersion: CurrentSchemaVersion,
		Groups: []LineGroup{
			{ID: "empty-grp", Name: "Empty Group", Mode: GroupModeSelector},
		},
		Scenarios: []Scenario{
			{ID: "sc-main", Name: "Main", FinalLineID: "empty-grp"},
		},
	}
	err := libEmptyFinal.Validate()
	if err == nil || !strings.Contains(err.Error(), `场景 "sc-main" 引用的线路组 "empty-grp" 没有可用启用成员`) {
		t.Fatalf("expected validation error for empty group referenced by scenario, got: %v", err)
	}

	// 2. Group whose sole member is disabled -> rejected when referenced by enabled rule
	libDisabledOnly := &Library{
		SchemaVersion: CurrentSchemaVersion,
		Lines: []Line{
			{ID: "ss-disabled", Name: "Disabled SS", Type: LineTypeShadowsocks, Enabled: BoolPtr(false), Server: "a.example.com", ServerPort: 8388, Method: "aes-256-gcm"},
		},
		Groups: []LineGroup{
			{ID: "disabled-grp", Name: "Disabled Only", Mode: GroupModeSelector, Members: []string{"ss-disabled"}},
		},
		RuleSets: []RuleSet{
			{ID: "rs-1", Name: "RS1", Kind: RuleSetInline, DomainSuffixes: []string{"example.com"}},
		},
		Scenarios: []Scenario{
			{
				ID:          "sc-rule",
				Name:        "Rule Scenario",
				Rules:       []ScenarioRule{{RuleSetID: "rs-1", LineID: "disabled-grp"}},
				FinalLineID: LineDirect,
			},
		},
	}
	err = libDisabledOnly.Validate()
	if err == nil || !strings.Contains(err.Error(), `场景 "sc-rule" 引用的线路组 "disabled-grp" 没有可用启用成员`) {
		t.Fatalf("expected validation error for group with only disabled members, got: %v", err)
	}

	// 3. Unreferenced empty group should still pass validation
	libUnreferenced := &Library{
		SchemaVersion: CurrentSchemaVersion,
		Groups: []LineGroup{
			{ID: "unreferenced-empty", Name: "Unused Empty", Mode: GroupModeSelector},
		},
		Scenarios: []Scenario{
			{ID: "sc-ok", Name: "OK", FinalLineID: LineDirect},
		},
	}
	if err := libUnreferenced.Validate(); err != nil {
		t.Fatalf("expected unreferenced empty group to pass Validate(), got: %v", err)
	}
}

func TestValidateRejectsTwoTailscaleEndpointsViaExtraDetour(t *testing.T) {
	lib := &Library{
		SchemaVersion: CurrentSchemaVersion,
		Lines: []Line{
			{ID: "ts-1", Name: "Tailscale 1", Type: LineTypeTailscale},
			{ID: "ts-2", Name: "Tailscale 2", Type: LineTypeTailscale},
			{
				ID:         "socks-detour",
				Name:       "Detoured SOCKS",
				Type:       LineTypeSOCKS,
				Server:     "100.64.0.10",
				ServerPort: 1080,
				Extra: map[string]any{
					"detour": "ts-2",
				},
			},
		},
		RuleSets: []RuleSet{
			{ID: "rs-1", Name: "Corp", Kind: RuleSetInline, DomainSuffixes: []string{"corp.example.com"}},
		},
		Scenarios: []Scenario{
			{
				ID:   "sc-ts",
				Name: "Dual TS",
				Rules: []ScenarioRule{
					{RuleSetID: "rs-1", LineID: "ts-1"},
				},
				FinalLineID: "socks-detour",
			},
		},
	}

	reachable := lib.ScenarioReachableLines(&lib.Scenarios[0])
	if len(reachable) != 3 {
		t.Fatalf("expected 3 reachable lines (ts-1, socks-detour, ts-2), got %d: %+v", len(reachable), reachable)
	}

	err := lib.Validate()
	if err == nil || !strings.Contains(err.Error(), "最多只能使用 1 条 Tailscale") {
		t.Fatalf("expected validation error for 2 Tailscale endpoints reachable via extra.detour, got: %v", err)
	}
}

func TestValidateDisabledLineDetourCyclePortRangeAndWireGuard(t *testing.T) {
	lib := &Library{
		SchemaVersion: CurrentSchemaVersion,
		Lines: []Line{
			{
				ID:         "disabled-ss",
				Name:       "Disabled SS",
				Type:       LineTypeShadowsocks,
				Enabled:    BoolPtr(false),
				Server:     "1.2.3.4",
				ServerPort: 8388,
			},
			{
				ID:         "hop-a",
				Name:       "Hop A",
				Type:       LineTypeSOCKS,
				Server:     "10.0.0.1",
				ServerPort: 1080,
				Extra:      map[string]any{"detour": "hop-b"},
			},
			{
				ID:         "hop-b",
				Name:       "Hop B",
				Type:       LineTypeSOCKS,
				Server:     "10.0.0.2",
				ServerPort: 1080,
				Extra:      map[string]any{"detour": "hop-a"},
			},
			{
				ID:   "tun-in",
				Name: "Reserved Collision",
				Type: LineTypeTailscale,
			},
			{
				ID:   "bad-wg",
				Name: "Bad WG",
				Type: LineTypeWireGuard,
				WireGuard: &WireGuardOptions{
					LocalAddress:  []string{"not-a-cidr"},
					PrivateKeyRef: "wg-priv",
					Peers: []WireGuardPeer{
						{Server: "", ServerPort: 0, PublicKey: "", AllowedIPs: []string{"invalid-ip"}},
					},
				},
			},
		},
		RuleSets: []RuleSet{
			{
				ID:         "rs-bad-port",
				Name:       "Bad Port Range",
				Kind:       RuleSetInline,
				Ports:      []uint16{0},
				PortRanges: []string{"5000:1000"},
			},
		},
		Scenarios: []Scenario{
			{
				ID:          "sc-bad",
				Name:        "Bad Scenario",
				Rules:       []ScenarioRule{{RuleSetID: "rs-bad-port", LineID: "disabled-ss"}},
				FinalLineID: "disabled-ss",
			},
		},
		Settings: Settings{
			ActiveScenarioID: "sc-bad",
			IPv6Mode:         "bogus_ipv6",
			UpdateChannel:    "nightly",
		},
	}

	err := lib.Validate()
	if err == nil {
		t.Fatal("expected validation errors, got nil")
	}
	msg := err.Error()
	for _, want := range []string{
		`"tun-in" 是系统保留 ID`,
		"循环引用：「Hop A」→「Hop B」→「Hop A」",
		"无效的本机地址",
		"WireGuard Peer 服务器地址不能为空",
		"WireGuard Peer 端口不能为 0",
		"WireGuard Peer 公钥不能为空",
		"无效的 allowed_ips",
		"端口号不能为 0",
		"无效的端口范围",
		`兜底出口线路 "disabled-ss" 已停用`,
		`启用规则引用的出口线路 "disabled-ss" 已停用`,
		"不支持的 IPv6 策略",
		"不支持的更新通道",
	} {
		if !strings.Contains(msg, want) {
			t.Errorf("expected validation error containing %q, got:\n%s", want, msg)
		}
	}

	for _, validPR := range []string{"80:443", "1000-2000", ":1024", "8080:"} {
		if !IsValidPortRange(validPR) {
			t.Errorf("expected IsValidPortRange(%q) == true", validPR)
		}
	}
	for _, invalidPR := range []string{"", ":", "0:80", "443:80", "abc:def", "1:70000", "1:2:3"} {
		if IsValidPortRange(invalidPR) {
			t.Errorf("expected IsValidPortRange(%q) == false", invalidPR)
		}
	}
}

func TestValidateRejectsDetourToBlockAndCachesGroupEnabledState(t *testing.T) {
	lib := &Library{
		SchemaVersion: CurrentSchemaVersion,
		Sources: []Source{
			{ID: "src-1", Name: "Sub 1", Kind: SourceSubscription},
		},
		Lines: []Line{
			{
				ID:         "socks-bad-detour",
				Name:       "Bad Detour",
				SourceID:   "src-1",
				Type:       LineTypeSOCKS,
				Server:     "1.2.3.4",
				ServerPort: 1080,
				Extra:      map[string]any{"detour": LineBlock},
			},
			{
				ID:         "ss-off",
				Name:       "Disabled SS",
				SourceID:   "src-1",
				Type:       LineTypeShadowsocks,
				Enabled:    BoolPtr(false),
				Server:     "2.3.4.5",
				ServerPort: 8388,
			},
		},
		Groups: []LineGroup{
			{ID: "g-disabled", Name: "Disabled Group", Mode: GroupModeSelector, Members: []string{"ss-off"}},
			{ID: "g-nested-disabled", Name: "Nested Disabled", Mode: GroupModeSelector, Members: []string{"g-disabled"}},
			{ID: "g-ok", Name: "OK Group", Mode: GroupModeSelector, FollowSourceID: "src-1"},
		},
		RuleSets: []RuleSet{
			{ID: "rs-1", Name: "R1", Kind: RuleSetInline, DomainSuffixes: []string{"a.com"}},
			{ID: "rs-2", Name: "R2", Kind: RuleSetInline, DomainSuffixes: []string{"b.com"}},
		},
		Scenarios: []Scenario{
			{
				ID:   "sc-1",
				Name: "S1",
				Rules: []ScenarioRule{
					{RuleSetID: "rs-1", LineID: "g-disabled"},
					{RuleSetID: "rs-2", LineID: "g-nested-disabled"},
				},
				FinalLineID: "g-ok",
			},
		},
	}

	err := lib.Validate()
	if err == nil {
		t.Fatal("expected validation errors, got nil")
	}
	msg := err.Error()
	for _, want := range []string{
		"extra.detour: 不能是「阻断」，请去掉前置代理",
		`引用的线路组 "g-disabled" 没有可用启用成员`,
		`引用的线路组 "g-nested-disabled" 没有可用启用成员`,
	} {
		if !strings.Contains(msg, want) {
			t.Errorf("expected error containing %q, got:\n%s", want, msg)
		}
	}
}

func TestValidateRejectsLoopbackSelfLoopToLocalMixedPort(t *testing.T) {
	for _, server := range []string{"127.0.0.1", "::1", "[::1]", "localhost", "LOCALHOST."} {
		lib := DefaultLibrary()
		lib.Settings.LocalMixedPort = 7890
		lib.Lines = []Line{
			{
				ID:         "self-loop",
				Name:       "Self Loop",
				Type:       LineTypeSOCKS,
				Server:     server,
				ServerPort: 7890,
			},
		}
		err := lib.Validate()
		if err == nil || !strings.Contains(err.Error(), "local_mixed_port") {
			t.Fatalf("server=%q: expected self-loop validation error, got: %v", server, err)
		}
	}

	// Different loopback port or LocalMixedPort == 0 must pass validation.
	okLib := DefaultLibrary()
	okLib.Settings.LocalMixedPort = 7890
	okLib.Lines = []Line{
		{
			ID:         "local-up",
			Name:       "Local Upstream",
			Type:       LineTypeSOCKS,
			Server:     "127.0.0.1",
			ServerPort: 1080,
		},
	}
	if err := okLib.Validate(); err != nil {
		t.Fatalf("expected distinct loopback port to validate cleanly, got: %v", err)
	}
}

func TestWireGuardReservedIsANumberArrayAndReadsBothForms(t *testing.T) {
	peer := WireGuardPeer{Server: "wg.example.com", ServerPort: 51820, PublicKey: "pk", Reserved: ByteList{1, 2, 255}}
	encoded, err := json.Marshal(peer)
	if err != nil {
		t.Fatalf("marshal: %v", err)
	}
	// The Apple hosts decode this field as [UInt8]; Go's default base64 form ("AQL/") is rejected there.
	if !strings.Contains(string(encoded), `"reserved":[1,2,255]`) {
		t.Fatalf("reserved must be a JSON number array, got %s", encoded)
	}

	for name, doc := range map[string]string{
		"number array":  `{"server":"s","server_port":1,"public_key":"k","reserved":[1,2,255]}`,
		"legacy base64": `{"server":"s","server_port":1,"public_key":"k","reserved":"AQL/"}`,
	} {
		var decoded WireGuardPeer
		if err := json.Unmarshal([]byte(doc), &decoded); err != nil {
			t.Fatalf("%s: unmarshal: %v", name, err)
		}
		if len(decoded.Reserved) != 3 || decoded.Reserved[0] != 1 || decoded.Reserved[1] != 2 || decoded.Reserved[2] != 255 {
			t.Fatalf("%s: unexpected reserved %v", name, decoded.Reserved)
		}
	}

	var absent WireGuardPeer
	if err := json.Unmarshal([]byte(`{"server":"s","server_port":1,"public_key":"k"}`), &absent); err != nil || absent.Reserved != nil {
		t.Fatalf("absent reserved must stay nil, got %v (err %v)", absent.Reserved, err)
	}
	if err := json.Unmarshal([]byte(`{"reserved":[1,256]}`), &absent); err == nil {
		t.Fatalf("out-of-range byte must be rejected")
	}
	if omitted, _ := json.Marshal(WireGuardPeer{Server: "s"}); strings.Contains(string(omitted), "reserved") {
		t.Fatalf("empty reserved must be omitted, got %s", omitted)
	}
}

// The front proxy messages: the path names the front proxy (the app turns it into "线路「X」的前置
// 代理："), the text says what is wrong in the user's words and keeps the words the app's reconnect
// logic stops on ("不存在", "已停用").
func TestValidateFrontProxyMessages(t *testing.T) {
	lib := &Library{
		SchemaVersion: CurrentSchemaVersion,
		Lines: []Line{
			{ID: "dangling", Name: "D", Type: LineTypeSOCKS, Server: "1.2.3.4", ServerPort: 1080, Extra: map[string]any{"detour": "gone-node"}},
			{ID: "not-text", Name: "N", Type: LineTypeSOCKS, Server: "1.2.3.5", ServerPort: 1080, Extra: map[string]any{"detour": 7}},
			{ID: "jump", Name: "J", Type: LineTypeSOCKS, Server: "1.2.3.6", ServerPort: 1080, Enabled: BoolPtr(false)},
			{ID: "via-jump", Name: "V", Type: LineTypeSOCKS, Server: "1.2.3.7", ServerPort: 1080, Extra: map[string]any{"detour": "jump"}},
		},
		Scenarios: []Scenario{{ID: "sc", Name: "S", FinalLineID: "via-jump"}},
		Settings:  Settings{ActiveScenarioID: "sc"},
	}
	err := lib.Validate()
	if err == nil {
		t.Fatal("expected validation errors")
	}
	msg := err.Error()
	for _, want := range []string{
		`lines[0].extra.detour: 引用的线路或线路组 "gone-node" 不存在，请去掉前置代理`,
		`lines[1].extra.detour: 必须是线路或线路组的 ID`,
		`scenarios[0]: 引用的前置代理或下载出口线路 "jump" 已停用`,
	} {
		if !strings.Contains(msg, want) {
			t.Errorf("expected %q in:\n%s", want, msg)
		}
	}
	if strings.Contains(msg, "detour 目标") || strings.Contains(msg, "前置或下载") {
		t.Errorf("old wording left: %s", msg)
	}
}
