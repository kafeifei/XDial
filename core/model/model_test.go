package model

import (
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
	for _, want := range []string{"循环引用", "不能包含 direct", "不能包含端点线路", "最多只能使用 1 条 OpenConnect"} {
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
