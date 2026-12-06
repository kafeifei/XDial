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
