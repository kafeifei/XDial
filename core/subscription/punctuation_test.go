package subscription

import (
	"regexp"
	"slices"
	"strings"
	"testing"
)

// halfWidthAfterHan finds a half-width colon, comma or semicolon right after a Chinese character:
// Chinese sentences use full-width punctuation. Text copied from the subscription (a rule line) or
// from an English error stays as it is, and is not preceded by Chinese.
var halfWidthAfterHan = regexp.MustCompile(`\p{Han}[:;,]`)

// checkWording fails for a warning or note that puts a name in straight quotes or uses half-width
// punctuation in a Chinese sentence.
func checkWording(t *testing.T, label string, texts []string) {
	t.Helper()
	for _, s := range texts {
		if strings.Contains(s, `"`) {
			t.Errorf("%s: straight quotes in %q", label, s)
		}
		if halfWidthAfterHan.MatchString(s) {
			t.Errorf("%s: half-width punctuation in a Chinese sentence: %q", label, s)
		}
	}
}

// Import warnings and notes name nodes, groups and rule sets in 「」 and write the subscription's own
// words (a protocol, a group type, a rule, a value) as they are, without quotes.
func TestImportWordingNamesInCornerBrackets(t *testing.T) {
	for _, tc := range []struct {
		format, content string
		want            []string
		note            string
	}{
		{
			format: "Clash",
			content: `
proxies:
  - {name: "剩余流量：86.4 GB", type: ss, server: 127.0.0.1, port: 80, cipher: aes-256-gcm, password: x}
  - {name: "韩国 02", type: snell, server: kr.example.com, port: 443, psk: x}
  - {name: "无服务器", type: trojan, port: 443, password: pw}
  - {name: "HK 01", type: ss, server: hk.example.com, port: 8388, cipher: aes-256-gcm, password: pw}
proxy-groups:
  - {name: "选择", type: relay, proxies: ["HK 01"]}
rule-providers:
  ads: {type: http, behavior: domain, format: mrs, url: "https://rules.example.com/ads.mrs"}
rules:
  - DOMAIN-SUFFIX,a.example,不存在的组
  - IP-CIDR,999.1.1.1/8,选择
  - RULE-SET,ads,REJECT
  - MATCH,选择
`,
			want: []string{
				"节点「韩国 02」的协议 snell 不受支持，已忽略",
				"Trojan 节点「无服务器」缺少服务器或端口，已跳过",
				"线路组「选择」的类型 relay 已按「手动选择」导入",
				"规则 DOMAIN-SUFFIX,a.example,不存在的组 引用了不存在的出口「不存在的组」，已忽略",
				"已忽略无效 IP/CIDR 规则 999.1.1.1/8",
				"rule-provider「ads」是 mrs 格式，只支持 .srs 和 .json 规则集，已忽略（https://rules.example.com/ads.mrs）",
			},
			note: "已过滤订阅提示项：剩余流量 86.4 GB",
		},
		{
			format: "Surge",
			content: `
[Proxy]
剩余流量:86.4 GB = ss, 127.0.0.1, 80, encrypt-method=aes-256-gcm, password=x
韩国 02 = snell, kr.example.com, 443, psk=x
HK 01 = ss, hk.example.com, 8388, encrypt-method=aes-256-gcm, password=pw

[Proxy Group]
选择 = fallback-plus, HK 01

[Rule]
DOMAIN-SUFFIX,a.example,不存在的组
FINAL,选择
`,
			want: []string{
				"Surge 节点「韩国 02」的协议 snell 不受支持，已忽略",
				"Surge 策略组「选择」的类型 fallback-plus 已按「手动选择」导入",
				"Surge 规则 DOMAIN-SUFFIX,a.example,不存在的组 引用了不存在的出口「不存在的组」，已忽略",
			},
			note: "已过滤订阅提示项：剩余流量 86.4 GB",
		},
		{
			format: "URI",
			content: strings.Join([]string{
				"trojan://pw@0.0.0.0:1#官网：https://example.com",
				"socks5://u:p@s.example.com:1080?tls=1#台湾 01",
				"trojan://pw@hk.example.com:443#HK 01",
			}, "\n"),
			want: []string{"「台湾 01」是 SOCKS 节点，不支持 TLS，已按不加密导入"},
			note: "已过滤订阅提示项：官网 https://example.com",
		},
	} {
		res, err := Parse([]byte(tc.content), ParseOptions{SourceName: "机场"})
		if err != nil {
			t.Fatalf("%s: %v", tc.format, err)
		}
		warnings := res.Source.ImportWarnings
		for _, want := range tc.want {
			if !slices.Contains(warnings, want) {
				t.Errorf("%s: missing warning %q in %q", tc.format, want, warnings)
			}
		}
		if !slices.Equal(res.Notes(), []string{tc.note}) {
			t.Errorf("%s: notes %q, want %q", tc.format, res.Notes(), tc.note)
		}
		checkWording(t, tc.format+" warnings", warnings)
		checkWording(t, tc.format+" notes", res.Notes())
	}
}

// The label of an information entry is set off from its value by a space, so that the note has a
// single colon; a colon that is part of a URL or a time of day is left alone.
func TestInformationalNodeNoteHasOneColon(t *testing.T) {
	for name, want := range map[string]string{
		"剩余流量：86.4 GB":           "已过滤订阅提示项：剩余流量 86.4 GB",
		"剩余流量:86.4 GB":           "已过滤订阅提示项：剩余流量 86.4 GB",
		"官网：https://example.com": "已过滤订阅提示项：官网 https://example.com",
		"套餐到期 2027-01-01 12:00":  "已过滤订阅提示项：套餐到期 2027-01-01 12:00",
		"https://example.com":    "已过滤订阅提示项：https://example.com",
		"：只有冒号":                  "已过滤订阅提示项：：只有冒号",
	} {
		if got := informationalNodeNote(name); got != want {
			t.Errorf("informationalNodeNote(%q) = %q, want %q", name, got, want)
		}
	}
}
