package legacy

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/kafeifei/xdial/core/model"
)

func sealTestVault(t *testing.T, plain, key []byte) []byte {
	t.Helper()
	block, err := aes.NewCipher(key)
	if err != nil {
		t.Fatalf("NewCipher: %v", err)
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		t.Fatalf("NewGCM: %v", err)
	}
	nonce := make([]byte, gcm.NonceSize())
	if _, err := rand.Read(nonce); err != nil {
		t.Fatalf("rand.Read: %v", err)
	}
	return gcm.Seal(nonce, nonce, plain, []byte(LegacyVaultAAD))
}

func TestDecryptVaultRoundTripAndFailures(t *testing.T) {
	key := make([]byte, 32)
	for i := range key {
		key[i] = byte(i + 1)
	}
	plain := []byte(`{"schemaVersion":3,"profiles":[]}`)
	sealed := sealTestVault(t, plain, key)

	got, err := DecryptVault(sealed, key)
	if err != nil {
		t.Fatalf("DecryptVault failed: %v", err)
	}
	if !bytes.Equal(got, plain) {
		t.Fatalf("plaintext mismatch: got %q, want %q", got, plain)
	}

	// Wrong key
	wrongKey := make([]byte, 32)
	copy(wrongKey, key)
	wrongKey[0] ^= 0xff
	if _, err := DecryptVault(sealed, wrongKey); err == nil {
		t.Fatal("expected error for wrong key")
	}

	// Invalid key length
	if _, err := DecryptVault(sealed, []byte("short")); err == nil {
		t.Fatal("expected error for short key")
	}

	// Tampered ciphertext
	tampered := append([]byte(nil), sealed...)
	tampered[len(tampered)-1] ^= 0x01
	if _, err := DecryptVault(tampered, key); err == nil {
		t.Fatal("expected error for tampered ciphertext")
	}

	// Too short payload
	if _, err := DecryptVault([]byte("too-short"), key); err == nil {
		t.Fatal("expected error for short payload")
	}

	// ParseKeychainKey hex and raw
	hexKey := []byte(hex.EncodeToString(key) + "\n")
	parsed, err := ParseKeychainKey(hexKey)
	if err != nil || !bytes.Equal(parsed, key) {
		t.Fatalf("ParseKeychainKey(hex) failed: %v", err)
	}
	parsedRaw, err := ParseKeychainKey(key)
	if err != nil || !bytes.Equal(parsedRaw, key) {
		t.Fatalf("ParseKeychainKey(raw) failed: %v", err)
	}

	// 32-byte binary key starting with 0x20 (' ') and ending with 0x0a ('\n') must NOT be corrupted by TrimSpace!
	wsBinaryKey := make([]byte, KeySize)
	wsBinaryKey[0] = 0x20
	wsBinaryKey[1] = 0x00
	for i := 2; i < KeySize-1; i++ {
		wsBinaryKey[i] = byte(i)
	}
	wsBinaryKey[KeySize-1] = 0x0a
	parsedWS, err := ParseKeychainKey(wsBinaryKey)
	if err != nil || !bytes.Equal(parsedWS, wsBinaryKey) {
		t.Fatalf("ParseKeychainKey(0x20...0x0a) corrupted binary key: got %x, want %x (err=%v)", parsedWS, wsBinaryKey, err)
	}
}

func TestMigratePlaintextFullFeaturesAndGracefulDowngrade(t *testing.T) {
	legacyJSON := `{
  "schemaVersion": 3,
  "activeScenarioID": "sc-work",
  "profiles": [
    {
      "id": "p1",
      "name": "办公与日常",
      "profile": {
        "tailscale": { "hostname": "macbook-pro" },
        "lines": [
          { "id": "l-direct", "name": "直连", "type": "direct" },
          {
            "id": "l-ss",
            "name": "香港 SS",
            "type": "shadowsocks",
            "udp": true,
            "tfo": true,
            "ss_server": "hk.example.com",
            "ss_port": 8388,
            "ss_method": "2022-blake3-aes-128-gcm",
            "ss_password": "secret-ss-password"
          },
          {
            "id": "l-trojan",
            "name": "日本 Trojan WS",
            "type": "trojan",
            "trojan_server": "jp.example.com",
            "trojan_port": 443,
            "trojan_password": "secret-trojan-password",
            "trojan_sni": "jp.example.com",
            "allow_insecure": false,
            "native_options": {
              "tls": {
                "enabled": true,
                "alpn": ["h2", "http/1.1"],
                "utls": { "enabled": true, "fingerprint": "chrome" }
              },
              "transport": {
                "type": "ws",
                "path": "/ws",
                "headers": { "Host": "cdn.jp.example.com" }
              },
              "multiplex": {
                "enabled": true,
                "protocol": "h2mux",
                "max_connections": 4,
                "padding": true
              },
              "tcp_multi_path": true,
              "packet_encoding": "xudp"
            }
          },
          {
            "id": "l-vpn",
            "name": "公司 AnyConnect",
            "type": "vpn",
            "vpn_server": "vpn.corp.example.com",
            "vpn_username": "alice",
            "vpn_password": "corp-password",
            "vpn_auth_group": "Employees",
            "allow_insecure": true
          },
          {
            "id": "l-ts",
            "name": "Tailscale 内网",
            "type": "tailscale",
            "tailscale_exit_node": "100.64.0.10"
          },
          {
            "id": "l-disabled",
            "name": "备用节点",
            "type": "vmess",
            "enabled": false,
            "vmess_server": "backup.example.com",
            "vmess_port": 10086,
            "vmess_uuid": "11111111-1111-1111-1111-111111111111"
          }
        ],
        "rule_sets": [
          {
            "id": "rs-corp",
            "name": "公司域名",
            "type": "manual",
            "domains": ["corp.example.com", "internal.corp"],
            "cidrs": ["10.20.0.0/16"]
          },
          {
            "id": "rs-app",
            "name": "Safari 进程",
            "type": "application",
            "applications": [{ "name": "Safari", "path": "/Applications/Safari.app" }],
            "processes": ["Safari"]
          },
          {
            "id": "rs-mixed-native",
            "name": "混合规则",
            "type": "native",
            "native_rule": {
              "process_name": ["curl"],
              "domain_suffix": ["openai.com"],
              "ip_cidr": ["1.1.1.0/24"],
              "port": [443]
            }
          },
          {
            "id": "rs-remote",
            "name": "CN IP",
            "type": "url",
            "url": "https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set/geoip-cn.srs",
            "format": "srs",
            "fetch_line_id": "l-vpn"
          }
        ]
      }
    }
  ],
  "groups": [
    {
      "id": "g-proxy",
      "name": "代理节点",
      "type": "selector",
      "group_members": ["l-ss", "l-trojan", "l-direct"],
      "group_default": "l-trojan"
    },
    {
      "id": "g-auto",
      "name": "自动测速",
      "type": "urltest",
      "group_members": ["l-ss", "l-trojan", "l-vpn", "l-direct"],
      "group_url": "https://www.gstatic.com/generate_204",
      "group_interval": "300s"
    }
  ],
  "scenarios": [
    {
      "id": "sc-home",
      "name": "在家",
      "default_line_id": "g-proxy"
    },
    {
      "id": "sc-work",
      "name": "公司办公",
      "default_line_id": "l-ss",
      "match_ssids": ["CorpWiFi"],
      "bindings": [
        { "rule_set_id": "rs-app", "line_id": "l-direct" },
        { "rule_set_id": "rs-mixed-native", "line_id": "g-proxy" },
        { "rule_set_id": "rs-corp", "line_id": "l-vpn" },
        { "rule_set_id": "rs-remote", "line_id": "l-direct" }
      ],
      "match_order": ["rs-app", "rs-mixed-native", "rs-corp", "rs-remote"]
    }
  ]
}`

	res, err := MigratePlaintext([]byte(legacyJSON))
	if err != nil {
		t.Fatalf("MigratePlaintext failed: %v", err)
	}
	if err := res.Library.Validate(); err != nil {
		t.Fatalf("Migrated library failed Validate(): %v", err)
	}

	// Verify active scenario is placed first and set in settings
	if len(res.Library.Scenarios) != 2 || res.Library.Scenarios[0].Name != "公司办公" {
		t.Fatalf("expected active scenario '公司办公' first, got %+v", res.Library.Scenarios)
	}
	if res.Library.Settings.ActiveScenarioID != res.Library.Scenarios[0].ID {
		t.Fatalf("ActiveScenarioID mismatch: got %q", res.Library.Settings.ActiveScenarioID)
	}

	// Find migrated lines and verify fields
	byType := map[string]model.Line{}
	for _, ln := range res.Library.Lines {
		byType[ln.Type] = ln
	}

	ss, ok := byType[model.LineTypeShadowsocks]
	if !ok {
		t.Fatal("missing migrated shadowsocks line")
	}
	if !ss.UDPOverTCP {
		t.Error("expected Shadowsocks UDPOverTCP=true")
	}
	if ss.Extra["tcp_fast_open"] != true {
		t.Errorf("expected Extra.tcp_fast_open=true, got %v", ss.Extra)
	}
	if res.Credentials[ss.CredentialRef] != "secret-ss-password" {
		t.Errorf("SS password credential mismatch: got %q", res.Credentials[ss.CredentialRef])
	}

	tr, ok := byType[model.LineTypeTrojan]
	if !ok {
		t.Fatal("missing migrated trojan line")
	}
	if tr.TLS == nil || tr.TLS.UTLSFingerprint != "chrome" || len(tr.TLS.ALPN) != 2 {
		t.Errorf("expected Trojan TLS utls+alpn from native_options, got %+v", tr.TLS)
	}
	if tr.Transport == nil || tr.Transport.Type != "ws" || tr.Transport.Path != "/ws" || tr.Transport.Headers["Host"] != "cdn.jp.example.com" {
		t.Errorf("expected Trojan WS transport from native_options, got %+v", tr.Transport)
	}
	if tr.Multiplex == nil || !tr.Multiplex.Enabled || tr.Multiplex.Protocol != "h2mux" || tr.Multiplex.MaxConnections != 4 {
		t.Errorf("expected Trojan Multiplex from native_options, got %+v", tr.Multiplex)
	}
	if tr.Extra["tcp_multi_path"] != true {
		t.Errorf("expected Trojan valid Extra.tcp_multi_path=true preserved, got %v", tr.Extra)
	}
	if _, hasInvalid := tr.Extra["packet_encoding"]; hasInvalid {
		t.Errorf("expected unsupported Trojan Extra.packet_encoding stripped, got %v", tr.Extra)
	}

	oc, ok := byType[model.LineTypeOpenConnect]
	if !ok {
		t.Fatal("missing migrated openconnect line")
	}
	if oc.OpenConnect == nil || oc.OpenConnect.Flavor != "anyconnect" || oc.OpenConnect.AuthGroup != "Employees" {
		t.Errorf("expected OpenConnect flavor=anyconnect, got %+v", oc.OpenConnect)
	}
	if res.Credentials[oc.CredentialRef] != "corp-password" {
		t.Errorf("OpenConnect credential mismatch")
	}

	ts, ok := byType[model.LineTypeTailscale]
	if !ok {
		t.Fatal("missing migrated tailscale line")
	}
	if ts.Tailscale == nil || ts.Tailscale.Hostname != "macbook-pro" || ts.Tailscale.ExitNode != "100.64.0.10" {
		t.Errorf("Tailscale fields mismatch: %+v", ts.Tailscale)
	}

	vm, ok := byType[model.LineTypeVMess]
	if !ok {
		t.Fatal("missing disabled vmess line")
	}
	if vm.IsEnabled() {
		t.Error("expected disabled vmess line to remain disabled")
	}

	// Verify mixed native rule set preserved domain_suffix/ip_cidr/port after stripping process_name
	var mixedRS *model.RuleSet
	for i := range res.Library.RuleSets {
		if res.Library.RuleSets[i].Name == "混合规则" {
			mixedRS = &res.Library.RuleSets[i]
			break
		}
	}
	if mixedRS == nil {
		t.Fatal("expected mixed native rule set to be preserved")
	}
	if len(mixedRS.DomainSuffixes) != 1 || mixedRS.DomainSuffixes[0] != "openai.com" || len(mixedRS.IPCIDRs) != 1 || len(mixedRS.Ports) != 1 {
		t.Errorf("unexpected mixed rule set fields: %+v", mixedRS)
	}

	// Verify Safari app rule was skipped and scenario rule list dropped it cleanly (remaining 3 rules)
	workSc := res.Library.Scenarios[0]
	if len(workSc.Rules) != 3 {
		t.Fatalf("expected 3 rules in '公司办公' after skipping app rule, got %d: %+v", len(workSc.Rules), workSc.Rules)
	}

	// Verify Report counts and Skipped items
	if res.Report.Sources != 1 || res.Report.Lines != 5 || res.Report.Groups != 2 || res.Report.RuleSets != 3 || res.Report.Scenarios != 2 {
		t.Fatalf("unexpected report counts: %+v", res.Report)
	}
	if len(res.Report.Skipped) == 0 {
		t.Fatal("expected Skipped items to be recorded")
	}
	skippedJSON, _ := json.Marshal(res.Report.Skipped)
	if !strings.Contains(string(skippedJSON), "Safari") {
		t.Errorf("expected Safari app rule in Skipped report, got %s", skippedJSON)
	}
}

func TestMigrateVaultFileReadOnly(t *testing.T) {
	key := make([]byte, 32)
	if _, err := rand.Read(key); err != nil {
		t.Fatal(err)
	}
	plain := []byte(`{
  "schemaVersion": 2,
  "profiles": [
    {
      "id": "p1",
      "name": "Default",
      "profile": {
        "lines": [
          {
            "id": "l1",
            "name": "HK",
            "type": "trojan",
            "trojan_server": "hk.example.com",
            "trojan_port": 443,
            "trojan_password": "pw"
          },
          {
            "id": "g1",
            "name": "Select",
            "type": "selector",
            "group_members": ["l1"]
          }
        ]
      }
    }
  ],
  "scenarios": [
    { "id": "s1", "name": "Main", "default_line_id": "g1" }
  ]
}`)
	sealed := sealTestVault(t, plain, key)
	sumBefore := sha256.Sum256(sealed)

	dir := t.TempDir()
	encPath := filepath.Join(dir, "profiles.enc")
	if err := os.WriteFile(encPath, sealed, 0o600); err != nil {
		t.Fatal(err)
	}

	res, err := MigrateVaultFile(encPath, key)
	if err != nil {
		t.Fatalf("MigrateVaultFile failed: %v", err)
	}
	if err := res.Library.Validate(); err != nil {
		t.Fatalf("Validate failed: %v", err)
	}
	if len(res.Library.Groups) != 1 || len(res.Library.Lines) != 1 {
		t.Fatalf("expected 1 line and 1 lifted schema-2 group, got lines=%d groups=%d", len(res.Library.Lines), len(res.Library.Groups))
	}

	afterData, err := os.ReadFile(encPath)
	if err != nil {
		t.Fatalf("encPath missing or unreadable after migration: %v", err)
	}
	sumAfter := sha256.Sum256(afterData)
	if sumBefore != sumAfter {
		t.Fatal("encPath file was modified during read-only migration")
	}
}

func TestMigrateRuleSetGroupOrderAndOversizeVault(t *testing.T) {
	key := make([]byte, 32)
	oversize := make([]byte, MaxVaultSize+1)
	if _, err := DecryptVault(oversize, key); err == nil {
		t.Fatal("expected error for oversized vault payload")
	}

	legacyJSON := `{
  "schemaVersion": 3,
  "profiles": [
    {
      "id": "p1",
      "name": "P1",
      "profile": {
        "lines": [
          { "id": "l1", "name": "SS1", "type": "shadowsocks", "ss_server": "1.2.3.4", "ss_port": 8388, "ss_method": "aes-256-gcm", "ss_password": "pw" }
        ],
        "rule_sets": [
          {
            "id": "rg1",
            "name": "复合组",
            "type": "group",
            "conditions": [
              { "id": "c-app", "name": "应用", "type": "application", "processes": ["curl"] },
              { "id": "c-dom1", "name": "域名1", "type": "manual", "domains": ["a.com"] },
              { "id": "c-dom2", "name": "域名2", "type": "manual", "domains": ["b.com"], "invert": true }
            ]
          }
        ]
      }
    }
  ],
  "scenarios": [
    {
      "id": "s1",
      "name": "Work",
      "default_line_id": "direct",
      "bindings": [
        { "rule_set_id": "rg1", "line_id": "l1", "condition_ids": ["c-app", "c-dom2", "c-dom1"] }
      ],
      "match_order": ["c-dom2", "c-app", "c-dom1"]
    }
  ]
}`
	res, err := MigratePlaintext([]byte(legacyJSON))
	if err != nil {
		t.Fatalf("MigratePlaintext failed: %v", err)
	}
	if err := res.Library.Validate(); err != nil {
		t.Fatalf("Validate failed: %v", err)
	}
	if len(res.Library.RuleSets) != 2 {
		t.Fatalf("expected 2 surviving conditions from rule_set group, got %d", len(res.Library.RuleSets))
	}
	sc := res.Library.Scenarios[0]
	if len(sc.Rules) != 2 || !sc.Rules[0].Invert || sc.Rules[1].Invert {
		t.Fatalf("expected c-dom2 (invert=true) before c-dom1 (invert=false), got %+v", sc.Rules)
	}
}

func TestMigrateGracefullyHandlesDisabledLinesAndAllDisabledGroups(t *testing.T) {
	legacyJSON := `{
  "schemaVersion": 3,
  "profiles": [
    {
      "id": "p1",
      "name": "P1",
      "profile": {
        "lines": [
          {
            "id": "l-off",
            "name": "Off Line",
            "type": "shadowsocks",
            "enabled": false,
            "ss_server": "1.2.3.4",
            "ss_port": 8388,
            "ss_method": "aes-256-gcm",
            "ss_password": "pw"
          }
        ],
        "rule_sets": [
          {
            "id": "r1",
            "name": "Corp",
            "type": "manual",
            "domains": ["corp.example.com"]
          }
        ]
      }
    }
  ],
  "groups": [
    {
      "id": "g-off",
      "name": "Off Group",
      "type": "selector",
      "group_members": ["l-off"]
    }
  ],
  "scenarios": [
    {
      "id": "s1",
      "name": "Disabled Refs",
      "default_line_id": "g-off",
      "bindings": [
        { "rule_set_id": "r1", "line_id": "l-off" }
      ]
    }
  ]
}`
	res, err := MigratePlaintext([]byte(legacyJSON))
	if err != nil {
		t.Fatalf("MigratePlaintext failed on disabled targets: %v", err)
	}
	if err := res.Library.Validate(); err != nil {
		t.Fatalf("migrated library failed Validate(): %v", err)
	}
	if res.Library.Scenarios[0].FinalLineID != model.LineDirect {
		t.Fatalf("expected fallback to direct, got %q", res.Library.Scenarios[0].FinalLineID)
	}
	if len(res.Library.Scenarios[0].Rules) != 0 {
		t.Fatalf("expected rule targeting disabled line to be skipped, got %+v", res.Library.Scenarios[0].Rules)
	}
}

func TestMigrateDetourCyclesEmptyCycleGroupsAndUnsupportedNativeRules(t *testing.T) {
	legacyJSON := `{
  "schemaVersion": 3,
  "profiles": [
    {
      "id": "p1",
      "name": "P1",
      "profile": {
        "lines": [
          {
            "id": "l-hop1",
            "name": "Hop 1",
            "type": "socks",
            "server": "10.0.0.1",
            "server_port": 1080,
            "native_options": { "detour": "g-cross" }
          },
          {
            "id": "l-direct-detour",
            "name": "Direct Detour",
            "type": "socks",
            "server": "10.0.0.2",
            "server_port": 1080,
            "native_options": { "detour": "direct" }
          },
          {
            "id": "l-disabled",
            "name": "Disabled Target",
            "type": "socks",
            "enabled": false,
            "server": "10.0.0.3",
            "server_port": 1080
          },
          {
            "id": "l-disabled-detour",
            "name": "Disabled Detour",
            "type": "socks",
            "server": "10.0.0.4",
            "server_port": 1080,
            "native_options": { "detour": "l-disabled" }
          }
        ],
        "rule_sets": [
          {
            "id": "rs-native-invert",
            "name": "Native Invert",
            "type": "native",
            "native_rule": {
              "invert": true,
              "domain_suffix": ["internal.corp"],
              "ip_cidr": ["10.0.0.0/8"]
            }
          },
          {
            "id": "rs-native-unsupported",
            "name": "Native Unsupported Keys",
            "type": "native",
            "native_rule": {
              "domain_suffix": ["example.com"],
              "network": ["udp"],
              "source_ip_cidr": ["192.168.1.0/24"],
              "ip_is_private": true
            }
          }
        ]
      }
    }
  ],
  "groups": [
    {
      "id": "g-cross",
      "name": "Cross Cycle Group",
      "type": "selector",
      "group_members": ["l-hop1"]
    },
    {
      "id": "g-cyc-a",
      "name": "Cycle A",
      "type": "selector",
      "group_members": ["g-cyc-b"]
    },
    {
      "id": "g-cyc-b",
      "name": "Cycle B",
      "type": "selector",
      "group_members": ["g-cyc-a"]
    }
  ],
  "scenarios": [
    {
      "id": "s1",
      "name": "Main",
      "default_line_id": "g-cross",
      "bindings": [
        { "rule_set_id": "rs-native-invert", "line_id": "l-hop1" },
        { "rule_set_id": "rs-native-unsupported", "line_id": "l-hop1" }
      ]
    }
  ]
}`
	res, err := MigratePlaintext([]byte(legacyJSON))
	if err != nil {
		t.Fatalf("MigratePlaintext failed: %v", err)
	}
	if err := res.Library.Validate(); err != nil {
		t.Fatalf("migrated library failed Validate(): %v", err)
	}

	// All direct/disabled/cross-cycle detours should have been stripped
	for _, ln := range res.Library.Lines {
		if _, hasDetour := ln.Extra["detour"]; hasDetour {
			t.Fatalf("expected detour stripped on line %q, got %#v", ln.Name, ln.Extra["detour"])
		}
	}

	// Pure-empty cycle groups (g-cyc-a, g-cyc-b) must have been pruned, leaving only g-cross
	if len(res.Library.Groups) != 1 || res.Library.Groups[0].Name != "Cross Cycle Group" {
		t.Fatalf("expected only 'Cross Cycle Group' surviving after cycle pruning, got %+v", res.Library.Groups)
	}

	// Top-level native invert=true rule must be migrated with ScenarioRule.Invert == true (never as a positive rule)
	var invertRSID string
	for _, rs := range res.Library.RuleSets {
		if rs.Name == "Native Invert" {
			invertRSID = rs.ID
		}
	}
	if invertRSID == "" {
		t.Fatalf("expected top-level inverted native_rule to be migrated, got rule_sets=%+v", res.Library.RuleSets)
	}
	foundInvertedScenarioRule := false
	for _, sr := range res.Library.Scenarios[0].Rules {
		if sr.RuleSetID == invertRSID {
			if !sr.Invert {
				t.Fatalf("expected ScenarioRule.Invert=true for Native Invert, got %+v", sr)
			}
			foundInvertedScenarioRule = true
		}
	}
	if !foundInvertedScenarioRule {
		t.Fatalf("expected ScenarioRule referencing %q with Invert=true, got %+v", invertRSID, res.Library.Scenarios[0].Rules)
	}

	skippedBytes, _ := json.Marshal(res.Report.Skipped)
	skippedStr := string(skippedBytes)
	for _, want := range []string{"network", "source_ip_cidr", "ip_is_private"} {
		if !strings.Contains(skippedStr, want) {
			t.Errorf("expected Skipped report to mention %q, got: %s", want, skippedStr)
		}
	}
}

func TestMigrateSchema2ScenariosEmbeddedSubscriptionsGroupSourcesLogicalRulesAndSingleProfileVault(t *testing.T) {
	// 1. Schema 2 with multiple profiles sharing local IDs, embedded profile scenarios, embedded subscriptions,
	// logical OR/AND native rules, and invalid native_outbound Extra fields sanitized during compile check.
	schema2JSON := `{
  "schemaVersion": 2,
  "activeProfileID": "p2",
  "groupSources": {
    "g-follow": {
      "profileID": "p2",
      "groupID": "g-follow",
      "followsMembers": true,
      "sourceMembers": ["l1"]
    }
  },
  "profiles": [
    {
      "id": "p1",
      "name": "Profile One",
      "profile": {
        "active_scenario_id": "sc-1",
        "lines": [
          { "id": "l1", "name": "P1 SS", "type": "shadowsocks", "ss_server": "p1.example.com", "ss_port": 8388, "ss_method": "aes-256-gcm", "ss_password": "pw1" }
        ],
        "rule_sets": [
          { "id": "r1", "name": "P1 Domain", "type": "manual", "domains": ["p1.internal"] }
        ],
        "scenarios": [
          {
            "id": "sc-1",
            "name": "P1 Office",
            "default_line_id": "direct",
            "bindings": [{ "rule_set_id": "r1", "line_id": "l1" }]
          }
        ]
      }
    },
    {
      "id": "p2",
      "name": "Profile Two",
      "profile": {
        "active_scenario_id": "sc-2",
        "lines": [
          {
            "id": "l1",
            "name": "P2 Trojan Sanitized",
            "type": "trojan",
            "trojan_server": "p2.example.com",
            "trojan_port": 443,
            "trojan_password": "pw2",
            "native_outbound": {
              "bogus_legacy_outbound_field": "must-be-sanitized"
            }
          },
          {
            "id": "g-follow",
            "name": "Follow Group",
            "type": "selector",
            "group_members": ["l1"]
          }
        ],
        "rule_sets": [
          {
            "id": "r-or",
            "name": "Logical OR Rule",
            "type": "native",
            "native_rule": {
              "type": "logical",
              "mode": "or",
              "rules": [
                { "domain_suffix": ["alpha.example.com"] },
                { "domain_suffix": ["beta.example.com"], "invert": true }
              ]
            }
          },
          {
            "id": "r-and",
            "name": "Logical AND Rule",
            "type": "native",
            "native_rule": {
              "type": "logical",
              "mode": "and",
              "rules": [
                { "domain_suffix": ["and.example.com"] },
                { "port": [443] }
              ]
            }
          }
        ],
        "subscriptions": [
          {
            "id": "sub-airport",
            "name": "Airport Sub",
            "url": "https://sub.example.com/clash",
            "enabled": true,
            "lines": [
              { "id": "n-hk", "name": "HK-01", "type": "trojan", "trojan_server": "hk.sub.example.com", "trojan_port": 443, "trojan_password": "subpw" }
            ],
            "proxy_groups": [
              { "name": "Proxy", "type": "select", "proxies": ["HK-01"], "selected": "HK-01" }
            ],
            "rules": [
              { "type": "DOMAIN-SUFFIX", "value": "openai.com", "group": "Proxy" },
              { "type": "FINAL", "value": "", "group": "Proxy" }
            ]
          }
        ],
        "scenarios": [
          {
            "id": "sc-2",
            "name": "P2 Hybrid",
            "default_subscription_id": "sub-airport",
            "bindings": [
              { "rule_set_id": "r-or", "line_id": "g-follow" },
              { "rule_set_id": "r-and", "line_id": "g-follow" },
              { "rule_set_id": "r-or", "subscription_id": "sub-airport" }
            ]
          }
        ]
      }
    }
  ]
}`

	res, err := MigratePlaintext([]byte(schema2JSON))
	if err != nil {
		t.Fatalf("MigratePlaintext schema 2 failed: %v", err)
	}
	if err := res.Library.Validate(); err != nil {
		t.Fatalf("Validate failed: %v", err)
	}
	if len(res.Library.Scenarios) != 2 || res.Library.Scenarios[0].Name != "P2 Hybrid" {
		t.Fatalf("expected activeProfileID=p2 scenario 'P2 Hybrid' first, got %+v", res.Library.Scenarios)
	}
	if res.Library.Settings.ActiveScenarioID != res.Library.Scenarios[0].ID {
		t.Fatalf("ActiveScenarioID mismatch: %q vs %q", res.Library.Settings.ActiveScenarioID, res.Library.Scenarios[0].ID)
	}

	// Verify FollowSourceID populated from groupSources.followsMembers
	foundFollow := false
	for _, g := range res.Library.Groups {
		if g.Name == "Follow Group" && g.FollowSourceID != "" {
			foundFollow = true
		}
	}
	if !foundFollow {
		t.Fatalf("expected FollowSourceID populated on 'Follow Group', got %+v", res.Library.Groups)
	}

	// Verify Logical AND was NOT converted to OR, and invalid native_outbound field was sanitized
	for _, rs := range res.Library.RuleSets {
		if strings.Contains(rs.Name, "Logical AND Rule") {
			t.Fatalf("Logical AND rule must not be converted to OR RuleSet: %+v", rs)
		}
	}
	for _, ln := range res.Library.Lines {
		if ln.Name == "P2 Trojan Sanitized" {
			if _, hasBogus := ln.Extra["bogus_legacy_outbound_field"]; hasBogus {
				t.Fatalf("expected invalid native_outbound field stripped, got Extra=%#v", ln.Extra)
			}
		}
	}

	// 2. Single-profile + Vault migration (iOS/tvOS ProfilePersistenceEnvelope + VaultEnvelope)
	profileEnv := `{
  "format": "xdial-profile",
  "schema_version": 1,
  "revision": "rev-1",
  "profile": {
    "profile_id": "ios-prof",
    "active_scenario_id": "sc-mobile",
    "lines": [
      { "id": "direct", "name": "Direct", "type": "direct" },
      { "id": "corp-vpn", "name": "Corp VPN", "type": "vpn", "vpn_server": "", "vpn_username": "", "vpn_password": "" },
      { "id": "jp-node", "name": "JP Trojan", "type": "trojan", "trojan_server": "", "trojan_port": 443, "trojan_sni": "", "trojan_password": "" }
    ],
    "rule_sets": [
      { "id": "r-remote", "name": "Remote List", "type": "url", "url": "", "format": "srs" }
    ],
    "subscriptions": [
      {
        "id": "sub1",
        "name": "Mobile Sub",
        "url": "",
        "enabled": true,
        "strategy": "selector",
        "selected": "US-Node",
        "lines": [
          { "id": "us1", "name": "US-Node", "type": "ss", "ss_server": "", "ss_port": 8388, "ss_method": "aes-256-gcm", "ss_password": "" }
        ]
      }
    ],
    "scenarios": [
      {
        "id": "sc-mobile",
        "name": "Mobile Work",
        "default_subscription_id": "sub1",
        "bindings": [
          { "rule_set_id": "r-remote", "line_id": "corp-vpn" },
          { "rule_set_id": "r-remote", "line_id": "jp-node" }
        ]
      }
    ]
  }
}`
	vaultEnv := `{
  "format": "xdial-secure-vault",
  "schema_version": 1,
  "revision": "rev-1",
  "entries": {
    "` + v2StructuredVaultKey("line", "corp-vpn", "vpn-server") + `": "vpn.corp.example.internal",
    "` + v2StructuredVaultKey("line", "corp-vpn", "vpn-username") + `": "bob",
    "` + v2StructuredVaultKey("line", "corp-vpn", "vpn-password") + `": "vpn-secret",
    "xdial-line-jp-node-trojan-server": "jp.example.com",
    "xdial-line-jp-node-trojan-sni": "cdn.jp.example.com",
    "xdial-line-jp-node-trojan": "jp-secret",
    "xdial-rule-r-remote-url": "https://rules.example.com/corp.srs",
    "xdial-sub-sub1-url": "https://sub.example.com/mobile",
    "xdial-sub-sub1-us1-ss-server": "us.sub.example.com",
    "xdial-sub-sub1-us1-ss": "us-ss-secret"
  }
}`
	singleRes, err := MigrateSingleProfileVault([]byte(profileEnv), []byte(vaultEnv))
	if err != nil {
		t.Fatalf("MigrateSingleProfileVault failed: %v", err)
	}
	if err := singleRes.Library.Validate(); err != nil {
		t.Fatalf("single profile migrated Validate() failed: %v", err)
	}
	if len(singleRes.Library.Lines) != 3 || len(singleRes.Library.RuleSets) != 1 || len(singleRes.Library.Scenarios) != 1 {
		t.Fatalf("unexpected migrated counts: lines=%d rulesets=%d scenarios=%d",
			len(singleRes.Library.Lines), len(singleRes.Library.RuleSets), len(singleRes.Library.Scenarios))
	}
	if singleRes.Library.RuleSets[0].URL != "https://rules.example.com/corp.srs" {
		t.Fatalf("expected rehydrated rule URL, got %q", singleRes.Library.RuleSets[0].URL)
	}
	if len(singleRes.Credentials) != 3 {
		t.Fatalf("expected 3 rehydrated secrets in Credentials, got %d", len(singleRes.Credentials))
	}
}
