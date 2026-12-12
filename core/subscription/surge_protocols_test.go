package subscription

import (
	"encoding/base64"
	"encoding/hex"
	"slices"
	"strings"
	"testing"

	"github.com/kafeifei/xdial/core/model"
)

const (
	surgeWGPrivateKey = "YNqHbfBQKaGvzefSSbufuIXQrZTBmIgwQBWO0xbd5FI="
	surgeWGPublicKey  = "Z1XXLsKYkYxuiYjJIkRvtIKFepCYHTgON+GwPq7SOV4="
)

func surgeLineByName(t *testing.T, lines []model.Line, name string) model.Line {
	t.Helper()
	for _, ln := range lines {
		if ln.Name == name {
			return ln
		}
	}
	t.Fatalf("line %q not imported; lines: %+v", name, lines)
	return model.Line{}
}

// Surge TUIC v4 (token) cannot run on sing-box and is skipped with the reason; `tuic` with a uuid
// and no token, and `tuic-v5`, are TUIC v5 lines the engine accepts. tuic-v5, ssh and anytls used
// to be ignored as unsupported protocols.
func TestSurgeTUICSSHAnyTLSImport(t *testing.T) {
	keyB64 := base64.StdEncoding.EncodeToString([]byte(sshFixturePrivateKey))
	conf := `
[Proxy]
TUIC v4 = tuic, 1.1.1.1, 443, token=pwd, alpn=h3
TUIC uuid = tuic, 1.1.1.2, 443, uuid=0233d11c-15a4-47d3-ade3-48ffca0ce119, password=pw1, udp-relay-mode=QUIC
TUIC v5 = tuic-v5, 1.1.1.3, 443, uuid=1233d11c-15a4-47d3-ade3-48ffca0ce119, password=pw2, sni=tuic.example.com
AnyTLS = anytls, 2.2.2.2, 443, password=atls, sni=any.example.com, reuse=false
SSH Password = ssh, 3.3.3.3, 22, username=root, password=sshpw, server-fingerprint="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBk2No6KBq2m9VTCcHXXJBX4/A3RNr+L+yDBl5+TF9qz"
SSH Key = ssh, 3.3.3.4, 22, username=root, private-key=key1
SSH Missing Key = ssh, 3.3.3.5, 22, username=root, private-key=nokey

[Keystore]
key1 = type=openssh-private-key, base64=` + keyB64 + `
`
	res, err := Parse([]byte(conf), ParseOptions{SourceID: "surge-p", SourceName: "Surge P", LinesOnly: true})
	if err != nil {
		t.Fatalf("parse: %v", err)
	}
	warnings := res.Source.ImportWarnings
	if !containsWarning(warnings, `Surge 节点「TUIC v4」是 TUIC v4（token 认证），目前只支持 TUIC v5（uuid + password），已跳过`) {
		t.Errorf("TUIC v4 must be skipped with the reason; warnings: %v", warnings)
	}
	if !containsWarning(warnings, `Surge SSH 节点「SSH Missing Key」的私钥 nokey 不在 [Keystore] 中，已跳过`) {
		t.Errorf("missing keystore item must be explained; warnings: %v", warnings)
	}
	if !containsWarning(warnings, `Surge AnyTLS 节点「AnyTLS」设置了 reuse=false（关闭连接复用），暂不支持，已忽略该项`) {
		t.Errorf("AnyTLS reuse=false must be reported as ignored; warnings: %v", warnings)
	}
	if containsWarning(warnings, "不支持的 Surge 节点协议") {
		t.Errorf("tuic-v5 / ssh / anytls must be supported: %v", warnings)
	}
	for _, ln := range res.Lines {
		if ln.Name == "TUIC v4" || ln.Name == "SSH Missing Key" {
			t.Errorf("%q must not be imported", ln.Name)
		}
	}

	tuicUUID := surgeLineByName(t, res.Lines, "TUIC uuid")
	if tuicUUID.Type != model.LineTypeTUIC || tuicUUID.UUID != "0233d11c-15a4-47d3-ade3-48ffca0ce119" || res.Credentials[tuicUUID.CredentialRef] != "pw1" {
		t.Errorf("tuic with uuid must be TUIC v5: %+v", tuicUUID)
	}
	if tuicUUID.UDPRelayMode != "quic" {
		t.Errorf("udp_relay_mode = %q, want quic", tuicUUID.UDPRelayMode)
	}
	if tuicUUID.TLS == nil || !slices.Equal(tuicUUID.TLS.ALPN, []string{"h3"}) {
		t.Errorf("TUIC ALPN must default to h3 like Surge: %+v", tuicUUID.TLS)
	}
	tuicV5 := surgeLineByName(t, res.Lines, "TUIC v5")
	if tuicV5.UUID != "1233d11c-15a4-47d3-ade3-48ffca0ce119" || res.Credentials[tuicV5.CredentialRef] != "pw2" || tuicV5.TLS.ServerName != "tuic.example.com" {
		t.Errorf("tuic-v5: %+v", tuicV5)
	}

	anyTLS := surgeLineByName(t, res.Lines, "AnyTLS")
	if anyTLS.Type != model.LineTypeAnyTLS || res.Credentials[anyTLS.CredentialRef] != "atls" || anyTLS.TLS == nil || anyTLS.TLS.ServerName != "any.example.com" {
		t.Errorf("anytls: %+v", anyTLS)
	}

	sshPassword := surgeLineByName(t, res.Lines, "SSH Password")
	if sshPassword.Type != model.LineTypeSSH || sshPassword.Username != "root" || res.Credentials[sshPassword.CredentialRef] != "sshpw" {
		t.Errorf("ssh password: %+v", sshPassword)
	}
	if hk, _ := sshPassword.Extra["host_key"].([]string); len(hk) != 1 || !strings.HasPrefix(hk[0], "ssh-ed25519 ") {
		t.Errorf("server-fingerprint must become host_key: %+v", sshPassword.Extra)
	}
	sshKey := surgeLineByName(t, res.Lines, "SSH Key")
	if !strings.HasPrefix(res.Credentials[sshKey.CredentialRef], "-----BEGIN OPENSSH PRIVATE KEY-----") {
		t.Errorf("the keystore key must be the credential, got %q", res.Credentials[sshKey.CredentialRef])
	}

	// Every imported line is accepted by the engine.
	lib, creds, _, err := ApplyToLibraryWithWarnings(nil, nil, res)
	if err != nil {
		t.Fatalf("merge: %v", err)
	}
	for _, ln := range lib.Lines {
		if !ln.IsEnabled() {
			t.Errorf("%q was disabled after import: %+v", ln.Name, ln)
		}
	}
	compileEveryScenario(t, lib, creds)
}

// A Surge WireGuard policy reads its [WireGuard <section-name>] section; self-ip and self-ip-v6
// both become local addresses (the IPv6 one used to make the whole node disappear).
func TestSurgeWireGuardImport(t *testing.T) {
	raw, _ := base64.StdEncoding.DecodeString(surgeWGPrivateKey)
	hexKey := hex.EncodeToString(raw)
	conf := `
[Proxy]
WARP = wireguard, section-name=warp
Office = wireguard, section-name=Office
Broken = wireguard, section-name=missing

[WireGuard warp]
private-key = ` + surgeWGPrivateKey + `
self-ip = 172.16.0.2
self-ip-v6 = 2606:4700:110:8a36::2
dns-server = 1.1.1.1, 2606:4700:4700::1111
mtu = 1280
peer = (public-key = ` + surgeWGPublicKey + `, allowed-ips = "0.0.0.0/0, ::/0", endpoint = engage.cloudflareclient.com:2408, client-id = 83/12/235, keepalive = 25)

[WireGuard Office]
private-key = ` + hexKey + `
self-ip-v6 = fd00:20::2
peer = (public-key = ` + surgeWGPublicKey + `, allowed-ips = 10.20.0.0/24, endpoint = [2001:db8::10]:51820, preshared-key = ` + surgeWGPrivateKey + `), (public-key = ` + surgeWGPublicKey + `, allowed-ips = 10.30.0.0/24, endpoint = b.example.com:51821)
`
	res, err := Parse([]byte(conf), ParseOptions{SourceID: "surge-wg", SourceName: "Surge WG", LinesOnly: true})
	if err != nil {
		t.Fatalf("parse: %v", err)
	}
	if !containsWarning(res.Source.ImportWarnings, `Surge WireGuard 节点「Broken」引用的段 [WireGuard missing] 不存在，已跳过`) {
		t.Errorf("missing section must be explained: %v", res.Source.ImportWarnings)
	}

	warp := surgeLineByName(t, res.Lines, "WARP")
	wg := warp.WireGuard
	if warp.Type != model.LineTypeWireGuard || wg == nil {
		t.Fatalf("WARP: %+v", warp)
	}
	if !slices.Equal(wg.LocalAddress, []string{"172.16.0.2/32", "2606:4700:110:8a36::2/128"}) {
		t.Errorf("local addresses = %v, want both self-ip and self-ip-v6", wg.LocalAddress)
	}
	if res.Credentials[wg.PrivateKeyRef] != surgeWGPrivateKey || wg.MTU != 1280 || len(wg.Peers) != 1 {
		t.Errorf("WARP options: %+v", wg)
	}
	peer := wg.Peers[0]
	if peer.Server != "engage.cloudflareclient.com" || peer.ServerPort != 2408 || peer.PersistentKeepalive != 25 ||
		!slices.Equal(peer.Reserved, []uint8{83, 12, 235}) || !slices.Equal(peer.AllowedIPs, []string{"0.0.0.0/0", "::/0"}) {
		t.Errorf("WARP peer: %+v", peer)
	}

	office := surgeLineByName(t, res.Lines, "Office")
	if office.WireGuard == nil || !slices.Equal(office.WireGuard.LocalAddress, []string{"fd00:20::2/128"}) {
		t.Fatalf("Office: %+v", office.WireGuard)
	}
	if res.Credentials[office.WireGuard.PrivateKeyRef] != surgeWGPrivateKey {
		t.Errorf("a hex private key must be stored as base64, got %q", res.Credentials[office.WireGuard.PrivateKeyRef])
	}
	if len(office.WireGuard.Peers) != 2 || office.WireGuard.Peers[0].Server != "2001:db8::10" || office.WireGuard.Peers[1].ServerPort != 51821 {
		t.Fatalf("Office peers: %+v", office.WireGuard.Peers)
	}
	if ref := office.WireGuard.Peers[0].PreSharedKeyRef; ref == "" || res.Credentials[ref] != surgeWGPrivateKey {
		t.Errorf("preshared key not stored: %q", ref)
	}

	lib, creds, _, err := ApplyToLibraryWithWarnings(nil, nil, res)
	if err != nil {
		t.Fatalf("merge: %v", err)
	}
	for _, ln := range lib.Lines {
		if !ln.IsEnabled() {
			t.Errorf("%q was disabled after import: %+v", ln.Name, ln)
		}
	}
	compileEveryScenario(t, lib, creds)
}

func TestSurgeClientIDBytes(t *testing.T) {
	for in, want := range map[string][]uint8{
		"83/12/235": {83, 12, 235},
		"530ceb":    {0x53, 0x0c, 0xeb},
		"0x530ceb":  {0x53, 0x0c, 0xeb},
		"Uwzr":      {0x53, 0x0c, 0xeb},
	} {
		got, ok := surgeClientIDBytes(in)
		if !ok || !slices.Equal(got, want) {
			t.Errorf("surgeClientIDBytes(%q) = %v, %v; want %v", in, got, ok, want)
		}
	}
	for _, bad := range []string{"1/2", "300/1/1", "xyz"} {
		if _, ok := surgeClientIDBytes(bad); ok {
			t.Errorf("surgeClientIDBytes(%q) must fail", bad)
		}
	}
}
