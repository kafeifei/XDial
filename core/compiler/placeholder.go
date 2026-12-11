package compiler

import (
	"bytes"
	"encoding/base64"
	"strings"

	"github.com/kafeifei/xdial/core/model"
)

// PlaceholderCredentials returns structurally valid stand-in secrets for every credential reference
// in lib (a UUID where the engine parses a UUID, a correctly sized key for Shadowsocks 2022 and
// WireGuard, an opaque string elsewhere). They let the engine judge a line's definition when the
// real secret is not available; they never authenticate against a real server.
func PlaceholderCredentials(lib *model.Library) model.Credentials {
	creds := model.Credentials{}
	if lib == nil {
		return creds
	}
	for _, ln := range lib.Lines {
		addPlaceholderCredentials(creds, ln)
	}
	return creds
}

// FillMissingCredentials returns a copy of creds in which every credential reference of lib that has
// no (or an empty) value is filled with its placeholder. Values that are present are kept as they are.
func FillMissingCredentials(lib *model.Library, creds model.Credentials) model.Credentials {
	out := PlaceholderCredentials(lib)
	for ref, val := range creds {
		if val != "" {
			out[ref] = val
		}
	}
	return out
}

func addPlaceholderCredentials(creds model.Credentials, ln model.Line) {
	wgPlaceholderKey := base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{1}, 32))
	ss128Key := base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{2}, 16))
	ss256Key := base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{3}, 32))
	const uuidPlaceholder = "00000000-0000-4000-8000-000000000000"

	if ln.CredentialRef != "" {
		switch ln.Type {
		case model.LineTypeVMess, model.LineTypeVLESS, model.LineTypeTUIC:
			if ln.UUID == "" {
				creds[ln.CredentialRef] = uuidPlaceholder
			} else {
				creds[ln.CredentialRef] = "placeholder-secret"
			}
		case model.LineTypeShadowsocks:
			if strings.HasPrefix(ln.Method, "2022-") {
				if strings.Contains(ln.Method, "128") {
					creds[ln.CredentialRef] = ss128Key
				} else {
					creds[ln.CredentialRef] = ss256Key
				}
			} else {
				creds[ln.CredentialRef] = "placeholder-secret"
			}
		default:
			creds[ln.CredentialRef] = "placeholder-secret"
		}
	}
	if ln.ObfsPasswordRef != "" {
		creds[ln.ObfsPasswordRef] = "placeholder-obfs"
	}
	if ln.OpenConnect != nil {
		if ln.OpenConnect.TOTPCredentialRef != "" {
			creds[ln.OpenConnect.TOTPCredentialRef] = "JBSWY3DPEHPK3PXP"
		}
		if ln.OpenConnect.CookieRef != "" {
			creds[ln.OpenConnect.CookieRef] = "placeholder-cookie"
		}
	}
	if ln.Tailscale != nil && ln.Tailscale.AuthKeyRef != "" {
		creds[ln.Tailscale.AuthKeyRef] = "tskey-auth-placeholder"
	}
	if ln.WireGuard != nil {
		if ln.WireGuard.PrivateKeyRef != "" {
			creds[ln.WireGuard.PrivateKeyRef] = wgPlaceholderKey
		}
		for _, p := range ln.WireGuard.Peers {
			if p.PreSharedKeyRef != "" {
				creds[p.PreSharedKeyRef] = wgPlaceholderKey
			}
		}
	}
}
