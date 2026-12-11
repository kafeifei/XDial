package compiler

import (
	"encoding/json"
	"net/netip"
	"strings"
	"time"

	"github.com/sagernet/sing/common/json/badoption"
)

// urlTestIdleTimeoutDefault is sing-box's default idle_timeout of a urltest group
// (constant.DefaultURLTestIdleTimeout). NewURLTestGroup refuses, when the box starts, a group whose
// interval exceeds its idle_timeout ("interval must be less or equal than idle_timeout"), so a group
// that tests less often than that is compiled with idle_timeout = interval.
const urlTestIdleTimeoutDefault = 30 * time.Minute

// urlTestIntervalDefault is sing-box's default urltest interval (constant.DefaultURLTestInterval).
const urlTestIntervalDefault = 3 * time.Minute

// parseEngineDuration parses a duration the way sing-box reads one from its configuration.
func parseEngineDuration(s string) (time.Duration, error) {
	raw, err := json.Marshal(strings.TrimSpace(s))
	if err != nil {
		return 0, err
	}
	var d badoption.Duration
	if err := d.UnmarshalJSON(raw); err != nil {
		return 0, err
	}
	return time.Duration(d), nil
}

// needsIdleTimeout reports whether a urltest group testing every interval needs an explicit
// idle_timeout to be accepted by the engine.
func needsIdleTimeout(interval string) bool {
	d, err := parseEngineDuration(interval)
	return err == nil && d > urlTestIdleTimeoutDefault
}

// NormalizeShadowsocksMethod returns the Shadowsocks cipher as sing-box expects it: the engine
// matches method names case-sensitively and only knows the lower-case spelling, while subscriptions
// and older libraries sometimes write "AES-256-GCM".
func NormalizeShadowsocksMethod(method string) string {
	return strings.ToLower(strings.TrimSpace(method))
}

// NormalizeTUICUDPRelayMode returns the TUIC UDP relay mode in the lower-case spelling sing-box
// understands; it silently treats anything else (such as "QUIC") as "native".
func NormalizeTUICUDPRelayMode(mode string) string {
	return strings.ToLower(strings.TrimSpace(mode))
}

// NormalizeWireGuardPrefixes turns bare addresses into single-host prefixes ("10.1.0.1" becomes
// "10.1.0.1/32", an IPv6 address gets "/128"): sing-box reads WireGuard local addresses and allowed
// IPs as prefixes only, while the library accepts both spellings. Anything else is passed through
// for the engine to judge.
func NormalizeWireGuardPrefixes(values []string) []string {
	if len(values) == 0 {
		return values
	}
	out := make([]string, 0, len(values))
	for _, v := range values {
		v = strings.TrimSpace(v)
		if _, err := netip.ParsePrefix(v); err == nil {
			out = append(out, v)
			continue
		}
		if addr, err := netip.ParseAddr(v); err == nil && addr.Zone() == "" {
			out = append(out, netip.PrefixFrom(addr, addr.BitLen()).String())
			continue
		}
		out = append(out, v)
	}
	return out
}
