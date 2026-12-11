package subscription

import (
	"encoding/json"
	"strings"
	"testing"

	"github.com/kafeifei/xdial/core/model"
)

// ---------------------------------------------------------------------------------------------
// Clash proxy groups with dynamic membership: include-all / include-all-proxies / filter / exclude-filter
// ---------------------------------------------------------------------------------------------

const includeAllSub = `
proxies:
  - {name: "HK 01", type: ss, server: hk1.example.com, port: 8388, cipher: aes-256-gcm, password: pw}
  - {name: "HK 02 IPLC", type: ss, server: hk2.example.com, port: 8388, cipher: aes-256-gcm, password: pw}
  - {name: "JP 01", type: ss, server: jp1.example.com, port: 8388, cipher: aes-256-gcm, password: pw}
  - {name: "US 01", type: trojan, server: us1.example.com, port: 443, password: pw}
proxy-providers:
  extra: {type: http, url: "https://example.com/provider.yaml"}
proxy-groups:
  - {name: All, type: url-test, include-all: true, url: "https://www.gstatic.com/generate_204", interval: 300}
  - {name: AllProxies, type: select, include-all-proxies: "true", proxies: [DIRECT]}
  - {name: HK, type: select, include-all-proxies: true, filter: "(?i)hk"}
  - {name: Asia, type: select, include-all: true, filter: "^JP` + "`" + `(?i)iplc"}
  - {name: NoHK, type: select, include-all-proxies: true, exclude-filter: "HK"}
  - {name: Listed, type: select, proxies: ["HK 01", "JP 01", "US 01"], exclude-filter: "^JP"}
  - {name: Lookahead, type: select, include-all-proxies: true, filter: "^(?!.*HK).*$"}
  - {name: BadExclude, type: select, include-all-proxies: true, exclude-filter: "(?<=x)US"}
  - {name: NoMatch, type: select, include-all-proxies: true, filter: "Antarctica"}
  - {name: Providers, type: select, use: [extra], proxies: ["US 01"]}
  - {name: OnlyProviders, type: select, include-all-providers: true}
  - {name: ByType, type: select, include-all-proxies: true, exclude-type: "trojan"}
  - {name: PROXY, type: select, proxies: [All, HK, NoMatch]}
rules:
  - DOMAIN-SUFFIX,example.hk,HK
  - DOMAIN-SUFFIX,nowhere.example,NoMatch
  - MATCH,PROXY
`

func TestClashIncludeAllAndFilters(t *testing.T) {
	const subURL = "https://sub.example.com/include-all.yaml"
	lib, creds, res, warnings, err := ImportAndApply(nil, nil, []byte(includeAllSub), ParseOptions{SourceName: "机场", SourceURL: subURL})
	if err != nil {
		t.Fatalf("import failed: %v", err)
	}
	sourceID := res.Source.ID

	// Without a filter the group follows the source instead of freezing today's node list.
	all := mustGroup(t, lib, "All")
	if all.FollowSourceID != sourceID || len(all.Members) != 0 || all.Mode != model.GroupModeURLTest {
		t.Errorf("All must follow the source, got %+v", all)
	}
	allProxies := mustGroup(t, lib, "AllProxies")
	if allProxies.FollowSourceID != sourceID || strings.Join(allProxies.Members, ",") != model.LineDirect || allProxies.Selected != model.LineDirect {
		t.Errorf("AllProxies must keep its listed member and follow the source, got %+v", allProxies)
	}

	// With a filter the matching nodes become static members, in subscription order.
	for name, want := range map[string]string{
		"HK":     "HK 01,HK 02 IPLC",
		"Asia":   "HK 02 IPLC,JP 01",
		"NoHK":   "JP 01,US 01",
		"Listed": "HK 01,US 01",
	} {
		grp := mustGroup(t, lib, name)
		if grp.FollowSourceID != "" {
			t.Errorf("%s is filtered and must not follow the source", name)
		}
		if got := memberNames(lib, grp); got != want {
			t.Errorf("%s members = %s, want %s", name, got, want)
		}
	}

	// A filter Go cannot compile is named; the group then holds every node instead of vanishing.
	lookahead := mustGroup(t, lib, "Lookahead")
	if lookahead.FollowSourceID != sourceID {
		t.Errorf("a group whose filter cannot be used must fall back to all nodes, got %+v", lookahead)
	}
	if i := warningIndex(warnings, `线路组 "Lookahead" 的 filter 正则`); i < 0 || !strings.Contains(warnings[i], "无法解析") {
		t.Errorf("expected a warning naming the group, the field and the expression, got %v", warnings)
	}
	if !containsWarning(warnings, `线路组 "Lookahead" 的 filter 没有可用的正则，已按包含全部节点导入`) {
		t.Errorf("expected the fallback to be spelled out, got %v", warnings)
	}
	if i := warningIndex(warnings, `线路组 "BadExclude" 的 exclude-filter 正则`); i < 0 || !strings.Contains(warnings[i], "无法解析") {
		t.Errorf("expected a warning for the unusable exclude-filter, got %v", warnings)
	}
	if mustGroup(t, lib, "BadExclude").FollowSourceID != sourceID {
		t.Errorf("BadExclude has no usable condition left and must follow the source")
	}

	// A filter that matches nothing leaves no group, and the rule that pointed at it says so.
	if hasGroup(lib, "NoMatch") {
		t.Errorf("NoMatch has no members and must be skipped")
	}
	if !containsWarning(warnings, `线路组 "NoMatch" 的 filter / exclude-filter 没有留下任何节点，已跳过`) {
		t.Errorf("expected a warning for the empty filter result, got %v", warnings)
	}
	if got := memberNames(lib, mustGroup(t, lib, "PROXY")); got != "All,HK" {
		t.Errorf("PROXY members = %s, want All,HK", got)
	}

	// Fields that cannot be honoured are named.
	for _, want := range []string{
		`线路组 "Providers" 的 use（proxy-providers: extra）不受支持，未导入其中的节点`,
		`线路组 "OnlyProviders" 仅通过 include-all-providers 引用 proxy-providers，未生成静态成员，已跳过`,
		`线路组 "All" 的 include-all 只导入了订阅自带的节点，proxy-providers 中的节点不受支持`,
		`线路组 "ByType" 的 exclude-type 不受支持，未按协议类型排除节点`,
	} {
		if !containsWarning(warnings, want) {
			t.Errorf("missing warning %q in %v", want, warnings)
		}
	}
	if got := memberNames(lib, mustGroup(t, lib, "Providers")); got != "US 01" {
		t.Errorf("Providers members = %s, want US 01", got)
	}
	if hasGroup(lib, "OnlyProviders") {
		t.Errorf("OnlyProviders has nothing to import and must be skipped")
	}
	compileEveryScenario(t, lib, creds)

	// On a refresh the follow-source group picks up the new node by itself and the filtered groups
	// gain it only where it matches.
	updated := strings.Replace(includeAllSub,
		`  - {name: "US 01", type: trojan`,
		`  - {name: "HK 03", type: ss, server: hk3.example.com, port: 8388, cipher: aes-256-gcm, password: pw}
  - {name: "US 01", type: trojan`, 1)
	out, outCreds, _, err := RefreshWithWarnings(lib, creds, sourceID, []byte(updated))
	if err != nil {
		t.Fatalf("refresh failed: %v", err)
	}
	if got := memberNames(out, mustGroup(t, out, "HK")); got != "HK 01,HK 02 IPLC,HK 03" {
		t.Errorf("after refresh HK members = %s", got)
	}
	if got := memberNames(out, mustGroup(t, out, "NoHK")); got != "JP 01,US 01" {
		t.Errorf("after refresh NoHK members = %s (the new HK node must not be added)", got)
	}
	if got := mustGroup(t, out, "All"); got.FollowSourceID != sourceID || len(got.Members) != 0 {
		t.Errorf("after refresh All = %+v", got)
	}
	compileEveryScenario(t, out, outCreds)
}

// A group that takes every node is not a "reject only" group just because REJECT is its only listed member.
func TestClashIncludeAllGroupWithRejectMemberIsNotBlock(t *testing.T) {
	const sub = `
proxies:
  - {name: A, type: ss, server: 1.1.1.1, port: 8388, cipher: aes-256-gcm, password: pw}
proxy-groups:
  - {name: Ads, type: select, proxies: [REJECT], include-all: true}
rules:
  - DOMAIN-SUFFIX,ads.example,Ads
  - MATCH,DIRECT
`
	res, err := Parse([]byte(sub), ParseOptions{SourceName: "机场"})
	if err != nil {
		t.Fatalf("Parse failed: %v", err)
	}
	if len(res.Groups) != 1 || res.Groups[0].Name != "Ads" || res.Groups[0].FollowSourceID != res.Source.ID {
		t.Fatalf("Ads must be imported as a group that follows the source, got %+v", res.Groups)
	}
	if len(res.Scenario.Rules) != 1 || res.Scenario.Rules[0].LineID != res.Groups[0].ID {
		t.Errorf("the rule must exit through the group, not be turned into block: %+v", res.Scenario.Rules)
	}
}

// ---------------------------------------------------------------------------------------------
// Clash WireGuard `reserved` as a string, `persistent-keepalive`, and `type: ssh`
// ---------------------------------------------------------------------------------------------

// A throwaway key generated for this fixture; the engine parses SSH private keys while it
// instantiates the outbound, so a made-up string would be rejected.
const sshFixturePrivateKey = `-----BEGIN OPENSSH PRIVATE KEY-----
b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW
QyNTUxOQAAACCs2mzYiIPUv7LzG0SQ4pqv5UrxDvWvJ+tc7pFYLbC3LgAAAJgxkjndMZI5
3QAAAAtzc2gtZWQyNTUxOQAAACCs2mzYiIPUv7LzG0SQ4pqv5UrxDvWvJ+tc7pFYLbC3Lg
AAAECDo9M4oIUJN1hzIjMSgnBOJX7SmYSodPf69wK6xGJYM6zabNiIg9S/svMbRJDimq/l
SvEO9a8n61zukVgtsLcuAAAAEnhkaWFsLXRlc3QtZml4dHVyZQECAw==
-----END OPENSSH PRIVATE KEY-----`

func indentBlock(s, indent string) string {
	return indent + strings.ReplaceAll(s, "\n", "\n"+indent)
}

func TestClashWireGuardReservedStringAndKeepalive(t *testing.T) {
	const sub = `
proxies:
  - {name: WG String, type: wireguard, server: 4.4.4.4, port: 51820, ip: 10.0.0.2, private-key: "YNqHbfBQKaGvzefSSbufuIXQrZTBmIgwQBWO0xbd5FI=", public-key: "Z1XXLsKYkYxuiYjJIkRvtIKFepCYHTgON+GwPq7SOV4=", reserved: "U4An", persistent-keepalive: 25}
  - {name: WG Array, type: wireguard, server: 4.4.4.5, port: 51820, ip: 10.0.0.3, private-key: "YNqHbfBQKaGvzefSSbufuIXQrZTBmIgwQBWO0xbd5FI=", public-key: "Z1XXLsKYkYxuiYjJIkRvtIKFepCYHTgON+GwPq7SOV4=", reserved: [209, 98, 59]}
  - {name: WG Bad, type: wireguard, server: 4.4.4.6, port: 51820, ip: 10.0.0.4, private-key: "YNqHbfBQKaGvzefSSbufuIXQrZTBmIgwQBWO0xbd5FI=", public-key: "Z1XXLsKYkYxuiYjJIkRvtIKFepCYHTgON+GwPq7SOV4=", reserved: "not base64 !"}
  - name: WG Peers
    type: wireguard
    ip: 10.0.0.5
    private-key: "YNqHbfBQKaGvzefSSbufuIXQrZTBmIgwQBWO0xbd5FI="
    persistent-keepalive: 15
    peers:
      - {server: 4.4.4.7, port: 51820, public-key: "Z1XXLsKYkYxuiYjJIkRvtIKFepCYHTgON+GwPq7SOV4=", allowed-ips: ["0.0.0.0/0"], reserved: "U4An"}
`
	lib, creds, _, warnings, err := ImportAndApply(nil, nil, []byte(sub), ParseOptions{SourceName: "WG"})
	if err != nil {
		t.Fatalf("import failed: %v", err)
	}
	peerOf := func(name string) model.WireGuardPeer {
		t.Helper()
		ln := mustLine(t, lib, name)
		if ln.WireGuard == nil || len(ln.WireGuard.Peers) != 1 {
			t.Fatalf("%s: unexpected WireGuard options %+v", name, ln.WireGuard)
		}
		if !ln.IsEnabled() {
			t.Errorf("%s must be accepted by the engine", name)
		}
		return ln.WireGuard.Peers[0]
	}
	// "U4An" is the base64 of 0x53 0x80 0x27.
	if p := peerOf("WG String"); string(p.Reserved) != string([]byte{0x53, 0x80, 0x27}) || p.PersistentKeepalive != 25 {
		t.Errorf("WG String peer = reserved %v keepalive %d, want [83 128 39] and 25", []byte(p.Reserved), p.PersistentKeepalive)
	}
	if p := peerOf("WG Array"); string(p.Reserved) != string([]byte{209, 98, 59}) || p.PersistentKeepalive != 0 {
		t.Errorf("WG Array peer = reserved %v keepalive %d", []byte(p.Reserved), p.PersistentKeepalive)
	}
	if p := peerOf("WG Bad"); len(p.Reserved) != 0 {
		t.Errorf("an unreadable reserved must be left out, got %v", []byte(p.Reserved))
	}
	if !containsWarning(warnings, `WireGuard 节点 "WG Bad" 的 reserved 无法解析`) {
		t.Errorf("expected a warning for the unreadable reserved, got %v", warnings)
	}
	if p := peerOf("WG Peers"); string(p.Reserved) != string([]byte{0x53, 0x80, 0x27}) || p.PersistentKeepalive != 15 {
		t.Errorf("WG Peers peer = reserved %v keepalive %d, want [83 128 39] and 15", []byte(p.Reserved), p.PersistentKeepalive)
	}
	compileEveryScenario(t, lib, creds)
}

func TestClashSSHNodes(t *testing.T) {
	sub := `
proxies:
  - {name: SSH Password, type: ssh, server: 5.5.5.5, port: 22, username: root, password: pw}
  - name: SSH Key
    type: ssh
    server: 5.5.5.6
    port: 2222
    username: ops
    host-key:
      - "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKzabNiIg9S/svMbRJDimq/lSvEO9a8n61zukVgtsLcu"
    host-key-algorithms: [ssh-ed25519]
    private-key: |
` + indentBlock(sshFixturePrivateKey, "      ") + `
  - {name: SSH Key Path, type: ssh, server: 5.5.5.7, port: 22, username: root, private-key: "~/.ssh/id_ed25519"}
  - {name: SSH Path And Password, type: ssh, server: 5.5.5.8, port: 22, username: root, password: pw2, private-key: "/etc/keys/id"}
  - name: SSH Passphrase
    type: ssh
    server: 5.5.5.9
    port: 22
    username: root
    private-key-passphrase: secret
    private-key: |
` + indentBlock(sshFixturePrivateKey, "      ") + `
  - {name: SSH No Server, type: ssh, port: 22, username: root, password: pw}
`
	lib, creds, _, warnings, err := ImportAndApply(nil, nil, []byte(sub), ParseOptions{SourceName: "SSH"})
	if err != nil {
		t.Fatalf("import failed: %v", err)
	}

	pw := mustLine(t, lib, "SSH Password")
	if pw.Type != model.LineTypeSSH || pw.Server != "5.5.5.5" || pw.ServerPort != 22 || pw.Username != "root" || creds[pw.CredentialRef] != "pw" {
		t.Errorf("SSH Password = %+v (credential %q)", pw, creds[pw.CredentialRef])
	}
	if !pw.IsEnabled() {
		t.Errorf("SSH Password must be accepted by the engine")
	}

	key := mustLine(t, lib, "SSH Key")
	if key.Username != "ops" || key.ServerPort != 2222 {
		t.Errorf("SSH Key = %+v", key)
	}
	if !strings.HasPrefix(creds[key.CredentialRef], "-----BEGIN OPENSSH PRIVATE KEY-----") {
		t.Errorf("the private key must travel as the line's credential, got %q", creds[key.CredentialRef])
	}
	raw, err := json.Marshal(lib)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(raw), "PRIVATE KEY") {
		t.Errorf("the private key leaked into the library document")
	}
	if hostKeys, _ := key.Extra["host_key"].([]string); len(hostKeys) != 1 || !strings.HasPrefix(hostKeys[0], "ssh-ed25519 ") {
		t.Errorf("host-key not imported: %v", key.Extra)
	}
	if algos, _ := key.Extra["host_key_algorithms"].([]string); len(algos) != 1 || algos[0] != "ssh-ed25519" {
		t.Errorf("host-key-algorithms not imported: %v", key.Extra)
	}
	if !key.IsEnabled() {
		t.Errorf("SSH Key must be accepted by the engine, warnings: %v", warnings)
	}

	if hasLine(lib, "SSH Key Path") || hasLine(lib, "SSH Passphrase") || hasLine(lib, "SSH No Server") {
		t.Errorf("nodes that cannot authenticate or connect must be skipped")
	}
	both := mustLine(t, lib, "SSH Path And Password")
	if creds[both.CredentialRef] != "pw2" {
		t.Errorf("a key path next to a password falls back to the password, got %q", creds[both.CredentialRef])
	}
	for _, want := range []string{
		`SSH 节点 "SSH Key Path" 的private-key 是本机文件路径，无法随订阅导入，已跳过`,
		`SSH 节点 "SSH Path And Password" 的private-key 是本机文件路径，无法随订阅导入，仅使用密码登录`,
		`SSH 节点 "SSH Passphrase" 的私钥带口令（private-key-passphrase），暂不支持，已跳过`,
		`SSH 节点 "SSH No Server" 缺少服务器或端口，已跳过`,
	} {
		if !containsWarning(warnings, want) {
			t.Errorf("missing warning %q in %v", want, warnings)
		}
	}
	if containsWarning(warnings, "不支持的节点协议") {
		t.Errorf("ssh is a supported protocol now, got %v", warnings)
	}
	compileEveryScenario(t, lib, creds)
}
