package subscription

import (
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"net/url"
	"strconv"
	"strings"

	"github.com/kafeifei/xdial/core/compiler"
	"github.com/kafeifei/xdial/core/model"
)

var uriPrefixes = []string{
	"ss://",
	"trojan://",
	"vmess://",
	"vless://",
	"hysteria2://",
	"hy2://",
	"tuic://",
	"anytls://",
	"socks://",
	"socks5://",
	"http://",
	"https://",
}

func hasSupportedURIScheme(text string) bool {
	lower := strings.ToLower(text)
	for _, p := range uriPrefixes {
		if strings.Contains(lower, p) {
			return true
		}
	}
	return false
}

func parseURISubscription(text string, src model.Source, opts ParseOptions) (*ParseResult, error) {
	decodedText := text
	if !hasSupportedURIScheme(text) {
		decoded, err := decodeBase64Flexible(text)
		if err != nil {
			return nil, errors.New("无法识别的订阅格式（既非 Clash YAML / Surge 配置，也非有效的 URI/Base64 节点列表）")
		}
		decodedText = string(decoded)
		if !hasSupportedURIScheme(decodedText) {
			return nil, errors.New("Base64 解码后未发现有效的代理节点 URI")
		}
	}

	tracker := newStableIDTracker(src.ID)
	creds := model.Credentials{}
	addWarning := func(msg string) {
		src.ImportWarnings = append(src.ImportWarnings, msg)
	}
	var notes []string

	var uris []string
	for _, rawLine := range strings.Split(strings.ReplaceAll(decodedText, "\r\n", "\n"), "\n") {
		u := strings.TrimSpace(rawLine)
		if u == "" || strings.HasPrefix(u, "#") || strings.HasPrefix(u, "//") {
			continue
		}
		uris = append(uris, u)
	}
	if len(uris) == 1 && looksLikeSubscriptionLink(uris[0]) {
		return nil, errors.New("这看起来是订阅链接而不是节点：请改用「订阅链接」方式导入")
	}

	var lines []model.Line
	for _, u := range uris {
		ln, ok, err := parseSingleURI(u, src.ID, tracker, creds)
		if err != nil {
			var unsupported *unsupportedTransportError
			if errors.As(err, &unsupported) {
				addWarning(unsupported.Error())
			} else {
				addWarning(fmt.Sprintf("已跳过无效节点 URI（%v）", err))
			}
			continue
		}
		if ok {
			if isInformationalNode(ln.Name, ln.Server, ln.ServerPort) {
				deleteLineCredentials(ln, creds)
				notes = append(notes, informationalNodeNote(ln.Name))
				continue
			}
			if ln.Type == model.LineTypeSOCKS && ln.TLS != nil {
				if ln.TLS.Enabled {
					addWarning(socksTLSWarning(ln.Name))
				}
				// Imported as plain SOCKS, as said: no TLS settings the engine would not use anyway.
				ln.TLS = nil
			}
			lines = append(lines, ln)
		}
	}

	if len(lines) == 0 {
		return nil, errors.New("订阅中未解析出任何有效节点")
	}

	groups := buildDefaultGroups(src, lines, tracker)
	res := &ParseResult{
		Source:        src,
		Lines:         lines,
		Groups:        groups,
		Credentials:   creds,
		defaultGroups: true,
		notes:         notes,
	}

	if !opts.LinesOnly && len(groups) > 0 {
		res.Scenario = &model.Scenario{
			ID:          tracker.scenarioID(),
			Name:        src.Name,
			FinalLineID: groups[0].ID,
		}
	}
	return res, nil
}

// looksLikeSubscriptionLink reports whether a lone http(s):// entry is a subscription address pasted
// into the node list by mistake rather than an HTTP proxy node: it carries no credentials but does
// carry a real path or a query string. `http(s)://user:pass@host:port` and bare `http(s)://host[:port]`
// stay valid HTTP proxy nodes.
func looksLikeSubscriptionLink(raw string) bool {
	u, err := splitRawURI(raw)
	if err != nil || (u.scheme != "http" && u.scheme != "https") {
		return false
	}
	if u.userinfo != "" || u.host == "" {
		return false
	}
	return (u.path != "" && u.path != "/") || len(u.query) > 0
}

// unsupportedTransportError marks a node whose transport XDial cannot express for sing-box (xhttp,
// kcp, splithttp ...). Such a node must be skipped instead of being imported as plain TCP, where it
// would never connect and nothing would tell the user why.
type unsupportedTransportError struct {
	node      string
	transport string
}

func (e *unsupportedTransportError) Error() string {
	return fmt.Sprintf("已跳过节点「%s」：不支持的传输方式 %s", e.node, e.transport)
}

type parsedRawURI struct {
	scheme   string
	userinfo string
	host     string
	port     uint16
	ports    string // the port list of a Hysteria2 URI that hops between ports
	path     string
	query    url.Values
	fragment string
}

func splitRawURI(raw string) (parsedRawURI, error) {
	var out parsedRawURI
	idx := strings.Index(raw, "://")
	if idx <= 0 {
		return out, errors.New("缺少协议头")
	}
	out.scheme = strings.ToLower(raw[:idx])
	rest := raw[idx+3:]

	if hash := strings.IndexByte(rest, '#'); hash >= 0 {
		frag := rest[hash+1:]
		if unesc, err := url.PathUnescape(frag); err == nil {
			out.fragment = unesc
		} else {
			out.fragment = frag
		}
		rest = rest[:hash]
	}

	if q := strings.IndexByte(rest, '?'); q >= 0 {
		qStr := rest[q+1:]
		vals, _ := url.ParseQuery(qStr)
		if vals == nil {
			vals = url.Values{}
		}
		out.query = vals
		rest = rest[:q]
	} else {
		out.query = url.Values{}
	}

	if at := strings.LastIndexByte(rest, '@'); at >= 0 {
		out.userinfo = rest[:at]
		hostPort := rest[at+1:]
		if slash := strings.IndexByte(hostPort, '/'); slash >= 0 {
			out.path = hostPort[slash:]
			hostPort = hostPort[:slash]
		}
		if out.scheme == "hysteria2" || out.scheme == "hy2" {
			// A Hysteria2 URI lists the ports it hops between after the host
			// ("host:443,5000-6000"); the first one is the main port.
			if host, ports, err := net.SplitHostPort(hostPort); err == nil && strings.ContainsAny(ports, ",-") {
				out.ports = ports
				first, _, _ := strings.Cut(strings.Split(ports, ",")[0], "-")
				hostPort = net.JoinHostPort(host, strings.TrimSpace(first))
			}
		}
		h, p, err := splitHostPortForScheme(out.scheme, hostPort)
		if err != nil {
			return out, err
		}
		out.host = h
		out.port = p
	} else if out.scheme == "http" || out.scheme == "https" || out.scheme == "socks" || out.scheme == "socks5" {
		hostPort := rest
		if slash := strings.IndexByte(hostPort, '/'); slash >= 0 {
			out.path = hostPort[slash:]
			hostPort = hostPort[:slash]
		}
		h, p, err := splitHostPortForScheme(out.scheme, hostPort)
		if err != nil {
			return out, err
		}
		out.host = h
		out.port = p
	} else {
		// Some schemes (like ss://base64 or vmess://base64) encode everything before #
		out.userinfo = strings.TrimSuffix(rest, "/")
	}
	return out, nil
}

func splitHostPortForScheme(scheme, hp string) (string, uint16, error) {
	if _, _, splitErr := net.SplitHostPort(hp); splitErr == nil {
		return splitHostPortStrict(hp)
	}
	if scheme == "http" || scheme == "https" {
		trimmed := strings.TrimSpace(hp)
		if strings.HasPrefix(trimmed, "[") && strings.HasSuffix(trimmed, "]") {
			inner := strings.TrimSpace(trimmed[1 : len(trimmed)-1])
			if ip, err := netip.ParseAddr(inner); err == nil && ip.Is6() {
				return inner, defaultHTTPProxyPort(scheme), nil
			}
		} else if trimmed != "" && !strings.Contains(trimmed, ":") {
			return trimmed, defaultHTTPProxyPort(scheme), nil
		}
	}
	return splitHostPortStrict(hp)
}

func defaultHTTPProxyPort(scheme string) uint16 {
	if scheme == "https" {
		return 443
	}
	return 80
}

func splitHostPortStrict(hp string) (string, uint16, error) {
	host, portStr, err := net.SplitHostPort(hp)
	if err != nil {
		if strings.TrimSpace(hp) == "" {
			return "", 0, errors.New("缺少服务器地址和端口")
		}
		return "", 0, fmt.Errorf("无效的服务器地址和端口 %s", hp)
	}
	p, err := strconv.Atoi(portStr)
	if err != nil || p <= 0 || p > 65535 {
		if strings.TrimSpace(portStr) == "" {
			return "", 0, errors.New("缺少端口号")
		}
		return "", 0, fmt.Errorf("无效的端口号 %s", portStr)
	}
	return strings.TrimSpace(host), uint16(p), nil
}

func parseSingleURI(raw, sourceID string, tracker *stableIDTracker, creds model.Credentials) (model.Line, bool, error) {
	idx := strings.Index(raw, "://")
	if idx <= 0 {
		return model.Line{}, false, errors.New("无效 URI")
	}
	scheme := strings.ToLower(raw[:idx])

	switch scheme {
	case "ss":
		return parseSSURI(raw, sourceID, tracker, creds)
	case "trojan":
		return parseTrojanURI(raw, sourceID, tracker, creds)
	case "vmess":
		return parseVMessURI(raw, sourceID, tracker, creds)
	case "vless":
		return parseVLESSURI(raw, sourceID, tracker, creds)
	case "hysteria2", "hy2":
		return parseHysteria2URI(raw, sourceID, tracker, creds)
	case "tuic":
		return parseTUICURI(raw, sourceID, tracker, creds)
	case "anytls":
		return parseAnyTLSURI(raw, sourceID, tracker, creds)
	case "socks", "socks5":
		return parseSocksOrHTTPURI(raw, model.LineTypeSOCKS, sourceID, tracker, creds)
	case "http", "https":
		return parseSocksOrHTTPURI(raw, model.LineTypeHTTP, sourceID, tracker, creds)
	default:
		return model.Line{}, false, fmt.Errorf("不支持的协议 %s", scheme)
	}
}

func parseSSURI(raw, sourceID string, tracker *stableIDTracker, creds model.Credentials) (model.Line, bool, error) {
	u, err := splitRawURI(raw)
	if err != nil {
		return model.Line{}, false, err
	}

	var method, password string
	host, port := u.host, u.port

	if host == "" {
		// Legacy whole-URI base64: ss://<base64(method:password@host:port)>#name
		decoded, err := decodeBase64Flexible(u.userinfo)
		if err != nil {
			return model.Line{}, false, fmt.Errorf("ss Base64 解码失败：%w", err)
		}
		inner := string(decoded)
		at := strings.LastIndexByte(inner, '@')
		if at < 0 {
			return model.Line{}, false, errors.New("ss 链接缺少 @ 分隔符")
		}
		credPart := inner[:at]
		hostPort := strings.TrimSuffix(inner[at+1:], "/")
		host, port, err = splitHostPortStrict(hostPort)
		if err != nil {
			return model.Line{}, false, err
		}
		colon := strings.IndexByte(credPart, ':')
		if colon <= 0 {
			return model.Line{}, false, errors.New("ss 链接缺少加密方法或密码")
		}
		method = credPart[:colon]
		password = credPart[colon+1:]
	} else {
		// SIP002: ss://<base64(method:password)>@host:port/?plugin=...#name
		// or plain ss://method:password@host:port
		userPart := u.userinfo
		decodedBase64 := false
		if !strings.Contains(userPart, ":") {
			if decoded, decErr := decodeBase64Flexible(userPart); decErr == nil && strings.Contains(string(decoded), ":") {
				userPart = string(decoded)
				decodedBase64 = true
			} else if unesc, unescErr := url.PathUnescape(userPart); unescErr == nil && strings.Contains(unesc, ":") {
				userPart = unesc
				decodedBase64 = true
			}
		}
		colon := strings.IndexByte(userPart, ':')
		if colon <= 0 {
			return model.Line{}, false, errors.New("ss 链接无法解析 method:password")
		}
		method = userPart[:colon]
		password = userPart[colon+1:]
		if !decodedBase64 && strings.Contains(password, "%") {
			if unesc, err := url.PathUnescape(password); err == nil {
				password = unesc
			}
		}
	}

	name := strings.TrimSpace(u.fragment)
	if name == "" {
		name = fmt.Sprintf("%s:%d", host, port)
	}
	lineID := tracker.lineID(name, model.LineTypeShadowsocks)
	ln := model.Line{
		ID:         lineID,
		Name:       name,
		SourceID:   sourceID,
		Type:       model.LineTypeShadowsocks,
		Server:     host,
		ServerPort: port,
		Method:     compiler.NormalizeShadowsocksMethod(method),
		UDPOverTCP: u.query.Get("uot") == "1" || strings.EqualFold(u.query.Get("udp-over-tcp"), "true"),
	}
	if password != "" {
		ref := "cred:" + lineID
		creds[ref] = password
		ln.CredentialRef = ref
	}
	if pluginStr := u.query.Get("plugin"); pluginStr != "" {
		if semi := strings.IndexByte(pluginStr, ';'); semi > 0 {
			ln.Plugin = pluginStr[:semi]
			ln.PluginOpts = pluginStr[semi+1:]
		} else {
			ln.Plugin = pluginStr
		}
	}
	return ln, true, nil
}

func parseTrojanURI(raw, sourceID string, tracker *stableIDTracker, creds model.Credentials) (model.Line, bool, error) {
	u, err := splitRawURI(raw)
	if err != nil || u.host == "" {
		return model.Line{}, false, fmt.Errorf("trojan URI 无效：%v", err)
	}
	pw := u.userinfo
	if unesc, err := url.PathUnescape(pw); err == nil {
		pw = unesc
	}
	name := strings.TrimSpace(u.fragment)
	if name == "" {
		name = fmt.Sprintf("%s:%d", u.host, u.port)
	}
	transport, unsupported := extractURITransport(u.query)
	if unsupported != "" {
		return model.Line{}, false, &unsupportedTransportError{node: name, transport: unsupported}
	}
	lineID := tracker.lineID(name, model.LineTypeTrojan)
	ln := model.Line{
		ID:         lineID,
		Name:       name,
		SourceID:   sourceID,
		Type:       model.LineTypeTrojan,
		Server:     u.host,
		ServerPort: u.port,
		TLS:        extractURITLS(u.query, u.host, true),
		Transport:  transport,
	}
	if pw != "" {
		ref := "cred:" + lineID
		creds[ref] = pw
		ln.CredentialRef = ref
	}
	return ln, true, nil
}

type vmessV2RayN struct {
	PS   string `json:"ps"`
	Add  string `json:"add"`
	Port any    `json:"port"`
	ID   string `json:"id"`
	AID  any    `json:"aid"`
	Scy  string `json:"scy"`
	Net  string `json:"net"`
	Type string `json:"type"`
	Host string `json:"host"`
	Path string `json:"path"`
	TLS  string `json:"tls"`
	SNI  string `json:"sni"`
	ALPN string `json:"alpn"`
	FP   string `json:"fp"`
}

func parseVMessURI(raw, sourceID string, tracker *stableIDTracker, creds model.Credentials) (model.Line, bool, error) {
	payload := raw
	if idx := strings.Index(payload, "://"); idx >= 0 {
		payload = payload[idx+3:]
	}
	payload = strings.TrimSpace(payload)
	if hash := strings.IndexByte(payload, '#'); hash >= 0 && !strings.Contains(payload, "@") {
		payload = payload[:hash]
	}

	// Try V2RayN Base64 JSON first
	if !strings.Contains(payload, "@") {
		decoded, err := decodeBase64Flexible(payload)
		if err != nil {
			return model.Line{}, false, fmt.Errorf("vmess Base64 解码失败：%w", err)
		}
		var v vmessV2RayN
		if err := json.Unmarshal(decoded, &v); err != nil {
			return model.Line{}, false, fmt.Errorf("vmess JSON 解析失败：%w", err)
		}
		portInt := anyToInt(v.Port)
		if strings.TrimSpace(v.Add) == "" || portInt <= 0 || portInt > 65535 || strings.TrimSpace(v.ID) == "" {
			return model.Line{}, false, errors.New("vmess 节点缺少 server/port/id")
		}
		name := strings.TrimSpace(v.PS)
		if name == "" {
			name = fmt.Sprintf("%s:%d", v.Add, portInt)
		}
		trOpts, unsupported := vmessJSONTransport(v)
		if unsupported != "" {
			return model.Line{}, false, &unsupportedTransportError{node: name, transport: unsupported}
		}
		lineID := tracker.lineID(name, model.LineTypeVMess)
		ref := "cred:" + lineID
		creds[ref] = strings.TrimSpace(v.ID)

		var tlsOpts *model.TLSOptions
		if strings.EqualFold(v.TLS, "tls") || v.SNI != "" || v.FP != "" || v.ALPN != "" {
			tlsOpts = &model.TLSOptions{
				Enabled:         strings.EqualFold(v.TLS, "tls"),
				ServerName:      firstNonEmptyStr(v.SNI, v.Host),
				UTLSFingerprint: v.FP,
			}
			if v.ALPN != "" {
				tlsOpts.ALPN = splitNonEmptyCSV(v.ALPN)
			}
		}

		return model.Line{
			ID:            lineID,
			Name:          name,
			SourceID:      sourceID,
			Type:          model.LineTypeVMess,
			Server:        strings.TrimSpace(v.Add),
			ServerPort:    uint16(portInt),
			CredentialRef: ref,
			AlterID:       anyToInt(v.AID),
			Security:      firstNonEmptyStr(v.Scy, "auto"),
			TLS:           tlsOpts,
			Transport:     trOpts,
		}, true, nil
	}

	// Standard VMess URI: vmess://uuid@host:port?...#name
	u, err := splitRawURI(raw)
	if err != nil || u.host == "" || strings.TrimSpace(u.userinfo) == "" {
		return model.Line{}, false, errors.New("vmess 标准 URI 无效")
	}
	name := strings.TrimSpace(u.fragment)
	if name == "" {
		name = fmt.Sprintf("%s:%d", u.host, u.port)
	}
	transport, unsupported := extractURITransport(u.query)
	if unsupported != "" {
		return model.Line{}, false, &unsupportedTransportError{node: name, transport: unsupported}
	}
	lineID := tracker.lineID(name, model.LineTypeVMess)
	ref := "cred:" + lineID
	creds[ref] = strings.TrimSpace(u.userinfo)
	return model.Line{
		ID:            lineID,
		Name:          name,
		SourceID:      sourceID,
		Type:          model.LineTypeVMess,
		Server:        u.host,
		ServerPort:    u.port,
		CredentialRef: ref,
		Security:      firstNonEmptyStr(u.query.Get("encryption"), "auto"),
		TLS:           extractURITLS(u.query, u.host, false),
		Transport:     transport,
	}, true, nil
}

// vmessJSONTransport maps the V2RayN `net` field to transport options. unsupported is the raw value
// when it names a transport other than plain TCP that XDial cannot express.
func vmessJSONTransport(v vmessV2RayN) (tr *model.TransportOptions, unsupported string) {
	netType := strings.ToLower(strings.TrimSpace(v.Net))
	switch netType {
	case "", "tcp", "raw":
		return nil, ""
	case "ws":
		tr = &model.TransportOptions{Type: "ws", Path: v.Path}
		if v.Host != "" {
			tr.Headers = map[string]string{"Host": v.Host}
		}
	case "httpupgrade":
		tr = &model.TransportOptions{Type: "httpupgrade", Path: v.Path}
		if v.Host != "" {
			tr.Host = []string{v.Host}
		}
	case "grpc":
		tr = &model.TransportOptions{Type: "grpc", ServiceName: firstNonEmptyStr(v.Path, v.Host)}
	case "h2", "http":
		tr = &model.TransportOptions{Type: "http", Path: v.Path}
		if v.Host != "" {
			tr.Host = splitNonEmptyCSV(v.Host)
		}
	default:
		return nil, netType
	}
	return tr, ""
}

func parseVLESSURI(raw, sourceID string, tracker *stableIDTracker, creds model.Credentials) (model.Line, bool, error) {
	u, err := splitRawURI(raw)
	if err != nil || u.host == "" || strings.TrimSpace(u.userinfo) == "" {
		return model.Line{}, false, fmt.Errorf("vless URI 无效：%v", err)
	}
	name := strings.TrimSpace(u.fragment)
	if name == "" {
		name = fmt.Sprintf("%s:%d", u.host, u.port)
	}
	transport, unsupported := extractURITransport(u.query)
	if unsupported != "" {
		return model.Line{}, false, &unsupportedTransportError{node: name, transport: unsupported}
	}
	lineID := tracker.lineID(name, model.LineTypeVLESS)
	ref := "cred:" + lineID
	creds[ref] = strings.TrimSpace(u.userinfo)

	return model.Line{
		ID:            lineID,
		Name:          name,
		SourceID:      sourceID,
		Type:          model.LineTypeVLESS,
		Server:        u.host,
		ServerPort:    u.port,
		CredentialRef: ref,
		Flow:          u.query.Get("flow"),
		TLS:           extractURITLS(u.query, u.host, false),
		Transport:     transport,
	}, true, nil
}

func parseHysteria2URI(raw, sourceID string, tracker *stableIDTracker, creds model.Credentials) (model.Line, bool, error) {
	u, err := splitRawURI(raw)
	if err != nil || u.host == "" {
		return model.Line{}, false, fmt.Errorf("hysteria2 URI 无效：%v", err)
	}
	pw := u.userinfo
	if unesc, err := url.PathUnescape(pw); err == nil {
		pw = unesc
	}
	name := strings.TrimSpace(u.fragment)
	if name == "" {
		name = fmt.Sprintf("%s:%d", u.host, u.port)
	}
	lineID := tracker.lineID(name, model.LineTypeHysteria2)
	ln := model.Line{
		ID:         lineID,
		Name:       name,
		SourceID:   sourceID,
		Type:       model.LineTypeHysteria2,
		Server:     u.host,
		ServerPort: u.port,
		UpMbps:     parseBandwidthMbps(u.query.Get("upmbps")),
		DownMbps:   parseBandwidthMbps(u.query.Get("downmbps")),
		ObfsType:   u.query.Get("obfs"),
		TLS:        extractURITLS(u.query, u.host, true),
	}
	if pw != "" {
		ref := "cred:" + lineID
		creds[ref] = pw
		ln.CredentialRef = ref
	}
	if obfsPw := u.query.Get("obfs-password"); obfsPw != "" {
		obfsRef := "cred:" + lineID + ":obfs"
		creds[obfsRef] = obfsPw
		ln.ObfsPasswordRef = obfsRef
	}
	// Port hopping: the official scheme lists the ports in the authority, v2rayN-style links put
	// them in mport.
	if hop, _ := hysteria2PortHopping(name, firstNonEmptyStr(u.ports, u.query.Get("mport")), ""); hop != nil {
		ln.Extra = hop
	}
	return ln, true, nil
}

func parseTUICURI(raw, sourceID string, tracker *stableIDTracker, creds model.Credentials) (model.Line, bool, error) {
	u, err := splitRawURI(raw)
	if err != nil || u.host == "" {
		return model.Line{}, false, fmt.Errorf("tuic URI 无效：%v", err)
	}
	var uuid, pw string
	if colon := strings.IndexByte(u.userinfo, ':'); colon >= 0 {
		uuid = u.userinfo[:colon]
		pw = u.userinfo[colon+1:]
	} else {
		uuid = u.userinfo
	}
	if unesc, err := url.PathUnescape(pw); err == nil {
		pw = unesc
	}
	if uuid == "" && pw == "" {
		return model.Line{}, false, errors.New("tuic URI 缺少 UUID")
	}
	name := strings.TrimSpace(u.fragment)
	if name == "" {
		name = fmt.Sprintf("%s:%d", u.host, u.port)
	}
	lineID := tracker.lineID(name, model.LineTypeTUIC)
	ln := model.Line{
		ID:                lineID,
		Name:              name,
		SourceID:          sourceID,
		Type:              model.LineTypeTUIC,
		Server:            u.host,
		ServerPort:        u.port,
		UUID:              uuid,
		CongestionControl: firstNonEmptyStr(u.query.Get("congestion_control"), u.query.Get("congestion-control")),
		UDPRelayMode:      compiler.NormalizeTUICUDPRelayMode(firstNonEmptyStr(u.query.Get("udp_relay_mode"), u.query.Get("udp-relay-mode"))),
		ZeroRTTHandshake:  u.query.Get("reduce_rtt") == "1" || strings.EqualFold(u.query.Get("reduce_rtt"), "true"),
		TLS:               extractURITLS(u.query, u.host, true),
	}
	if pw != "" {
		ref := "cred:" + lineID
		creds[ref] = pw
		ln.CredentialRef = ref
	} else {
		ref := "cred:" + lineID
		creds[ref] = uuid
		ln.CredentialRef = ref
		ln.UUID = ""
	}
	return ln, true, nil
}

func parseAnyTLSURI(raw, sourceID string, tracker *stableIDTracker, creds model.Credentials) (model.Line, bool, error) {
	u, err := splitRawURI(raw)
	if err != nil || u.host == "" {
		return model.Line{}, false, fmt.Errorf("anytls URI 无效：%v", err)
	}
	pw := u.userinfo
	if unesc, err := url.PathUnescape(pw); err == nil {
		pw = unesc
	}
	name := strings.TrimSpace(u.fragment)
	if name == "" {
		name = fmt.Sprintf("%s:%d", u.host, u.port)
	}
	lineID := tracker.lineID(name, model.LineTypeAnyTLS)
	ln := model.Line{
		ID:         lineID,
		Name:       name,
		SourceID:   sourceID,
		Type:       model.LineTypeAnyTLS,
		Server:     u.host,
		ServerPort: u.port,
		TLS:        extractURITLS(u.query, u.host, true),
	}
	if pw != "" {
		ref := "cred:" + lineID
		creds[ref] = pw
		ln.CredentialRef = ref
	}
	return ln, true, nil
}

func parseSocksOrHTTPURI(raw, lineType, sourceID string, tracker *stableIDTracker, creds model.Credentials) (model.Line, bool, error) {
	u, err := splitRawURI(raw)
	if err != nil || u.host == "" {
		return model.Line{}, false, fmt.Errorf("%s URI 无效：%v", lineType, err)
	}
	var user, pw string
	if u.userinfo != "" {
		if colon := strings.IndexByte(u.userinfo, ':'); colon >= 0 {
			user = u.userinfo[:colon]
			pw = u.userinfo[colon+1:]
		} else {
			user = u.userinfo
		}
		if unesc, err := url.PathUnescape(user); err == nil {
			user = unesc
		}
		if unesc, err := url.PathUnescape(pw); err == nil {
			pw = unesc
		}
	}
	name := strings.TrimSpace(u.fragment)
	if name == "" {
		name = fmt.Sprintf("%s:%d", u.host, u.port)
	}
	lineID := tracker.lineID(name, lineType)
	ln := model.Line{
		ID:         lineID,
		Name:       name,
		SourceID:   sourceID,
		Type:       lineType,
		Server:     u.host,
		ServerPort: u.port,
		Username:   user,
		TLS:        extractURITLS(u.query, u.host, u.scheme == "https"),
	}
	if pw != "" {
		ref := "cred:" + lineID
		creds[ref] = pw
		ln.CredentialRef = ref
	}
	return ln, true, nil
}

func extractURITLS(q url.Values, defaultHost string, defaultEnabled bool) *model.TLSOptions {
	sec := strings.ToLower(strings.TrimSpace(q.Get("security")))
	enabled := defaultEnabled || sec == "tls" || sec == "reality" || q.Get("tls") == "1" || strings.EqualFold(q.Get("tls"), "true")
	sni := firstNonEmptyStr(q.Get("sni"), q.Get("peer"))
	insecure := q.Get("allowInsecure") == "1" || q.Get("insecure") == "1" || q.Get("allow_insecure") == "1" ||
		strings.EqualFold(q.Get("allowInsecure"), "true") || strings.EqualFold(q.Get("insecure"), "true")
	fp := q.Get("fp")
	alpn := splitNonEmptyCSV(q.Get("alpn"))

	var reality *model.RealityOptions
	if sec == "reality" || q.Get("pbk") != "" {
		enabled = true
		reality = &model.RealityOptions{
			Enabled:   true,
			PublicKey: q.Get("pbk"),
			ShortID:   q.Get("sid"),
		}
	}

	if !enabled && sni == "" && !insecure && fp == "" && len(alpn) == 0 && reality == nil {
		return nil
	}
	return &model.TLSOptions{
		Enabled:         enabled,
		ServerName:      sni,
		Insecure:        insecure,
		ALPN:            alpn,
		UTLSFingerprint: fp,
		Reality:         reality,
	}
}

// extractURITransport maps the `type` query parameter to transport options. A missing value, "tcp",
// "raw" and trojan-go's "original" mean plain TCP (nil, ""); unsupported is the raw value when it
// names any other transport XDial cannot express, so the caller can skip the node instead of
// importing it as plain TCP.
func extractURITransport(q url.Values) (tr *model.TransportOptions, unsupported string) {
	typ := strings.ToLower(strings.TrimSpace(q.Get("type")))
	switch typ {
	case "", "tcp", "raw", "original":
		return nil, ""
	case "ws":
		tr = &model.TransportOptions{
			Type: "ws",
			Path: q.Get("path"),
		}
		if host := q.Get("host"); host != "" {
			tr.Headers = map[string]string{"Host": host}
		}
	case "httpupgrade":
		tr = &model.TransportOptions{
			Type: "httpupgrade",
			Path: q.Get("path"),
		}
		if host := q.Get("host"); host != "" {
			tr.Host = []string{host}
		}
	case "grpc":
		tr = &model.TransportOptions{
			Type:        "grpc",
			ServiceName: firstNonEmptyStr(q.Get("serviceName"), q.Get("path")),
		}
	case "http", "h2":
		tr = &model.TransportOptions{
			Type: "http",
			Path: q.Get("path"),
		}
		if host := q.Get("host"); host != "" {
			tr.Host = splitNonEmptyCSV(host)
		}
	default:
		return nil, typ
	}
	return tr, ""
}

func splitNonEmptyCSV(s string) []string {
	if strings.TrimSpace(s) == "" {
		return nil
	}
	var out []string
	for _, p := range strings.Split(s, ",") {
		p = strings.TrimSpace(p)
		if p != "" {
			out = append(out, p)
		}
	}
	return out
}

func anyToInt(v any) int {
	switch x := v.(type) {
	case float64:
		return int(x)
	case int:
		return x
	case string:
		n, _ := strconv.Atoi(strings.TrimSpace(x))
		return n
	}
	return 0
}
