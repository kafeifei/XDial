package subscription

import (
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"net"
	"strconv"
	"strings"

	"github.com/kafeifei/xdial/core/model"
)

// surgeProfile gives proxy lines access to the profile sections they refer to by name: a WireGuard
// policy's [WireGuard <section-name>] section and [Keystore] items holding private keys.
type surgeProfile struct {
	sections map[string][]string // keyed by the lower-cased section name
}

// section returns the lines of a named section (Surge section names are matched case-insensitively
// here, as the profile reader lower-cases them).
func (p surgeProfile) section(name string) ([]string, bool) {
	lines, ok := p.sections[strings.ToLower(strings.TrimSpace(name))]
	return lines, ok
}

// keystoreItem returns the options of a [Keystore] item ("name = type=..., base64=...").
func (p surgeProfile) keystoreItem(name string) (map[string]string, bool) {
	name = strings.TrimSpace(name)
	if name == "" {
		return nil, false
	}
	var fallback map[string]string
	for _, line := range p.sections["keystore"] {
		eq := strings.IndexByte(line, '=')
		if eq <= 0 {
			continue
		}
		itemName := strings.TrimSpace(line[:eq])
		if itemName != name && !strings.EqualFold(itemName, name) {
			continue
		}
		kv := surgeKeyValues(splitCSVRespectQuotes(line[eq+1:]))
		if itemName == name {
			return kv, true
		}
		if fallback == nil {
			fallback = kv
		}
	}
	return fallback, fallback != nil
}

// surgeKeyValues reads "key = value" items (keys lower-cased, values unquoted).
func surgeKeyValues(items []string) map[string]string {
	kv := map[string]string{}
	for _, item := range items {
		item = strings.TrimSpace(item)
		eq := strings.IndexByte(item, '=')
		if eq <= 0 {
			continue
		}
		kv[strings.ToLower(strings.TrimSpace(item[:eq]))] = unquoteSurge(strings.TrimSpace(item[eq+1:]))
	}
	return kv
}

// surgeWireGuardKey returns a WireGuard key in the base64 form sing-box reads. Surge also accepts
// the 64-character hexadecimal spelling of the 32-byte key.
func surgeWireGuardKey(s string) string {
	s = strings.TrimSpace(s)
	if len(s) == 64 {
		if raw, err := hex.DecodeString(s); err == nil {
			return base64.StdEncoding.EncodeToString(raw)
		}
	}
	return s
}

// convertSurgeWireGuard reads `name = wireguard, section-name=<name>` and its [WireGuard <name>]
// section: private-key (or private-key-keystore-name), self-ip and self-ip-v6 (both become local
// addresses), mtu and one or more `peer = (...)` entries.
func convertSurgeWireGuard(name string, args []string, sourceID string, tracker *stableIDTracker, creds model.Credentials, profile surgeProfile) (model.Line, bool, string) {
	sectionName := surgeProxyOption(args, "section-name")
	if sectionName == "" {
		return model.Line{}, false, fmt.Sprintf("Surge WireGuard 节点 %q 缺少 section-name，已跳过", name)
	}
	body, ok := profile.section("wireguard " + sectionName)
	if !ok {
		return model.Line{}, false, fmt.Sprintf("Surge WireGuard 节点 %q 引用的段 [WireGuard %s] 不存在，已跳过", name, sectionName)
	}

	settings := map[string]string{}
	var peerSpecs []string
	for _, line := range body {
		eq := strings.IndexByte(line, '=')
		if eq <= 0 {
			continue
		}
		key := strings.ToLower(strings.TrimSpace(line[:eq]))
		value := strings.TrimSpace(line[eq+1:])
		if key == "peer" {
			peerSpecs = append(peerSpecs, value)
			continue
		}
		settings[key] = unquoteSurge(value)
	}

	var localAddrs []string
	for _, key := range []string{"self-ip", "self-ip-v6"} {
		if addr := strings.TrimSpace(settings[key]); addr != "" {
			if c := ensureCIDRMask(addr, key == "self-ip-v6"); isValidIPOrPrefix(c) {
				localAddrs = append(localAddrs, c)
			}
		}
	}
	privKey := surgeWireGuardKey(settings["private-key"])
	if privKey == "" {
		if itemName := settings["private-key-keystore-name"]; itemName != "" {
			if item, found := profile.keystoreItem(itemName); found {
				privKey = surgeWireGuardKey(item["base64"])
			}
		}
	}
	if len(localAddrs) == 0 || privKey == "" {
		return model.Line{}, false, fmt.Sprintf("Surge WireGuard 节点 %q 缺少有效的 self-ip/self-ip-v6 或私钥，已跳过", name)
	}

	lineID := tracker.lineID(name, model.LineTypeWireGuard)
	var warns []string
	var peers []model.WireGuardPeer
	for _, spec := range peerSpecs {
		for _, fields := range surgeWireGuardPeerFields(spec) {
			peer, warn, ok := surgeWireGuardPeer(name, fields)
			if warn != "" {
				warns = append(warns, warn)
			}
			if !ok {
				continue
			}
			if psk := surgeWireGuardKey(fields["preshared-key"]); psk != "" {
				ref := fmt.Sprintf("cred:%s:psk:%d", lineID, len(peers))
				creds[ref] = psk
				peer.PreSharedKeyRef = ref
			}
			peers = append(peers, peer)
		}
	}
	if len(peers) == 0 {
		return model.Line{}, false, fmt.Sprintf("Surge WireGuard 节点 %q 没有可用的 peer（需要 public-key 与 endpoint），已跳过", name)
	}
	privRef := "cred:" + lineID
	creds[privRef] = privKey

	wgOpts := &model.WireGuardOptions{
		LocalAddress:  localAddrs,
		PrivateKeyRef: privRef,
		Peers:         peers,
	}
	if mtu, err := strconv.Atoi(strings.TrimSpace(settings["mtu"])); err == nil && mtu > 0 {
		wgOpts.MTU = uint32(mtu)
	}
	warns = append(warns, surgeWireGuardIgnoredSettings(name, settings)...)
	return model.Line{
		ID:        lineID,
		Name:      name,
		SourceID:  sourceID,
		Type:      model.LineTypeWireGuard,
		WireGuard: wgOpts,
	}, true, strings.Join(warns, "；")
}

// surgeWireGuardIgnoredSettings names the settings of a [WireGuard] section that sing-box's WireGuard
// endpoint has no counterpart for, so the user knows the imported node behaves differently.
func surgeWireGuardIgnoredSettings(lineName string, settings map[string]string) []string {
	var warns []string
	if dns := strings.TrimSpace(settings["dns-server"]); dns != "" {
		warns = append(warns, fmt.Sprintf(
			"Surge WireGuard 节点 %q 的隧道内 DNS（dns-server = %s）sing-box 的 WireGuard 不支持，已忽略；经这个节点的域名按场景的 DNS 设置解析，只有隧道内才能解析的域名会解析失败", lineName, dns))
	}
	var other []string
	for _, key := range []string{"prefer-ipv6", "allow-peer-access", "accept-incoming", "listen-port"} {
		if strings.TrimSpace(settings[key]) != "" {
			other = append(other, key)
		}
	}
	if len(other) > 0 {
		warns = append(warns, fmt.Sprintf("Surge WireGuard 节点 %q 的 %s 设置 sing-box 的 WireGuard 不支持，已忽略", lineName, strings.Join(other, "、")))
	}
	return warns
}

// surgeWireGuardPeerFields splits a `peer = (...), (...)` value into the fields of each peer.
func surgeWireGuardPeerFields(value string) []map[string]string {
	var out []map[string]string
	depth := 0
	inQuote := rune(0)
	var cur strings.Builder
	for _, r := range value {
		switch {
		case inQuote != 0:
			if r == inQuote {
				inQuote = 0
			}
			if depth > 0 {
				cur.WriteRune(r)
			}
		case r == '"' || r == '\'':
			inQuote = r
			if depth > 0 {
				cur.WriteRune(r)
			}
		case r == '(':
			if depth > 0 {
				cur.WriteRune(r)
			}
			depth++
		case r == ')':
			if depth == 0 {
				continue
			}
			depth--
			if depth == 0 {
				out = append(out, surgeKeyValues(splitCSVRespectQuotes(cur.String())))
				cur.Reset()
			} else {
				cur.WriteRune(r)
			}
		default:
			if depth > 0 {
				cur.WriteRune(r)
			}
		}
	}
	return out
}

// surgeWireGuardPeer builds one peer; ok is false when it lacks a public key or an endpoint (a peer
// that only listens for the remote side to connect cannot be used as an outbound).
func surgeWireGuardPeer(lineName string, fields map[string]string) (peer model.WireGuardPeer, warn string, ok bool) {
	pub := surgeWireGuardKey(fields["public-key"])
	host, portText, err := net.SplitHostPort(strings.TrimSpace(fields["endpoint"]))
	port, portErr := strconv.Atoi(portText)
	if pub == "" || err != nil || host == "" || portErr != nil || port <= 0 || port > 65535 {
		return peer, "", false
	}
	peer = model.WireGuardPeer{
		Server:     host,
		ServerPort: uint16(port),
		PublicKey:  pub,
		AllowedIPs: filterValidIPOrPrefixes(strings.Split(fields["allowed-ips"], ",")),
	}
	if len(peer.AllowedIPs) == 0 {
		peer.AllowedIPs = []string{"0.0.0.0/0", "::/0"}
	}
	if ka, err := strconv.Atoi(strings.TrimSpace(fields["keepalive"])); err == nil && ka > 0 && ka <= 65535 {
		peer.PersistentKeepalive = uint16(ka)
	}
	if clientID := strings.TrimSpace(fields["client-id"]); clientID != "" {
		if reserved, valid := surgeClientIDBytes(clientID); valid {
			peer.Reserved = reserved
		} else {
			warn = fmt.Sprintf("Surge WireGuard 节点 %q 的 client-id %q 无法解析（应为 83/12/235、3 字节十六进制或 4 字符 base64），已忽略", lineName, clientID)
		}
	}
	return peer, warn, true
}

// surgeClientIDBytes reads a Surge WireGuard client-id, the three reserved bytes some services
// (such as Cloudflare WARP) use: slash-separated decimals, three-byte hex or four-character base64.
func surgeClientIDBytes(s string) ([]uint8, bool) {
	if strings.Contains(s, "/") {
		parts := strings.Split(s, "/")
		if len(parts) != 3 {
			return nil, false
		}
		out := make([]uint8, 0, 3)
		for _, part := range parts {
			n, err := strconv.Atoi(strings.TrimSpace(part))
			if err != nil || n < 0 || n > 255 {
				return nil, false
			}
			out = append(out, uint8(n))
		}
		return out, true
	}
	hexText := strings.TrimPrefix(strings.TrimPrefix(s, "0x"), "0X")
	if len(hexText) == 6 {
		if raw, err := hex.DecodeString(hexText); err == nil {
			return raw, true
		}
	}
	if len(s) == 4 {
		if raw, err := base64.StdEncoding.DecodeString(s); err == nil && len(raw) == 3 {
			return raw, true
		}
	}
	return nil, false
}

// convertSurgeSSH reads `name = ssh, server, port, username=..., password=... | private-key=<item>`;
// private-key names an openssh-private-key item of [Keystore] holding the base64 of the key file.
// server-fingerprint (comma-separated "type base64" public keys) pins the server's host keys.
func convertSurgeSSH(name, server string, port uint16, kv map[string]string, sourceID string, tracker *stableIDTracker, creds model.Credentials, profile surgeProfile) (model.Line, bool, string) {
	password := kv["password"]
	secret := password
	var warn string
	if itemName := strings.TrimSpace(kv["private-key"]); itemName != "" {
		key, problem := surgeSSHPrivateKey(itemName, profile)
		switch {
		case problem == "":
			secret = key
			if password != "" {
				warn = fmt.Sprintf("Surge SSH 节点 %q 同时配置了密码与私钥，仅导入私钥", name)
			}
		case password == "":
			return model.Line{}, false, fmt.Sprintf("Surge SSH 节点 %q 的%s，已跳过", name, problem)
		default:
			warn = fmt.Sprintf("Surge SSH 节点 %q 的%s，仅使用密码登录", name, problem)
		}
	}
	if secret == "" {
		return model.Line{}, false, fmt.Sprintf("Surge SSH 节点 %q 缺少 password 或 private-key，已跳过", name)
	}
	lineID := tracker.lineID(name, model.LineTypeSSH)
	ref := "cred:" + lineID
	creds[ref] = secret
	ln := model.Line{
		ID:            lineID,
		Name:          name,
		SourceID:      sourceID,
		Type:          model.LineTypeSSH,
		Server:        server,
		ServerPort:    port,
		Username:      kv["username"],
		CredentialRef: ref,
	}
	var hostKeys []string
	for _, fp := range strings.Split(kv["server-fingerprint"], ",") {
		if fp = strings.TrimSpace(fp); fp != "" {
			hostKeys = append(hostKeys, fp)
		}
	}
	if len(hostKeys) > 0 {
		ln.Extra = map[string]any{"host_key": hostKeys}
	}
	return ln, true, warn
}

// surgeSSHPrivateKey returns the PEM private key held by a [Keystore] item, or why it cannot be used.
func surgeSSHPrivateKey(itemName string, profile surgeProfile) (key string, problem string) {
	item, ok := profile.keystoreItem(itemName)
	if !ok {
		return "", fmt.Sprintf("私钥 %q 不在 [Keystore] 中", itemName)
	}
	if t := strings.ToLower(strings.TrimSpace(item["type"])); t != "" && t != "openssh-private-key" {
		return "", fmt.Sprintf("私钥 %q 的类型 %s 不是 openssh-private-key", itemName, t)
	}
	raw, err := decodeBase64Flexible(item["base64"])
	if err != nil || !strings.Contains(string(raw), "-----BEGIN") {
		return "", fmt.Sprintf("私钥 %q 无法解码为 OpenSSH 私钥", itemName)
	}
	key = strings.TrimSpace(string(raw)) + "\n"
	return key, ""
}
