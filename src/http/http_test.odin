package http

import "base:intrinsics"
import "base:runtime"
import "core:c"
import "core:fmt"
import "core:net"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

@(private)
live_tests_enabled :: proc() -> bool {
	return os.get_env("UBREW_LIVE_TESTS", context.temp_allocator) == "1"
}

// Deterministic offline unit tests for header_cb (Content-Length parsing &
// redirect reset semantics).
@(test)
test_header_cb_parses_and_resets_on_redirect :: proc(t: ^testing.T) {
	ss := header_sink_state{}

	feed :: proc(ss: ^header_sink_state, line: string) {
		_ = header_cb(raw_data(line), 1, len(line), ss)
	}

	feed(&ss, "HTTP/2 302 \r\n")
	feed(&ss, "Content-Length: 123\r\n")
	testing.expect(t, ss.has_length && ss.content_length == 123, "should parse Content-Length")

	// A subsequent redirect response without Content-Length must clear it.
	feed(&ss, "HTTP/2 200 \r\n")
	feed(&ss, "Content-Type: application/json\r\n")
	testing.expect(t, !ss.has_length && ss.content_length == 0, "should clear Content-Length on new status line")

	feed(&ss, "content-length: 45678\r\n")
	testing.expect(t, ss.has_length && ss.content_length == 45678, "should parse lowercase Content-Length")
}

@(test)
test_ca_bundle_from_env :: proc(t: ^testing.T) {
	// CURL_CA_BUNDLE (curl-tool variable libcurl ignores) wins over
	// SSL_CERT_FILE; either alone is honoured; neither means libcurl's
	// default bundle.
	testing.expect_value(t, ca_bundle_from_env("/etc/custom-ca.pem", "/etc/ssl-cert.pem"), "/etc/custom-ca.pem")
	testing.expect_value(t, ca_bundle_from_env("", "/etc/ssl-cert.pem"), "/etc/ssl-cert.pem")
	testing.expect_value(t, ca_bundle_from_env("/etc/custom-ca.pem", ""), "/etc/custom-ca.pem")
	testing.expect_value(t, ca_bundle_from_env("", ""), "")
	// SSL_CERT_DIR forwards as CAPATH alongside any bundle, so setting
	// CAINFO cannot lose directory trust; unset means no CAPATH.
	testing.expect_value(t, ca_path_from_env("/etc/ssl/certs"), "/etc/ssl/certs")
	testing.expect_value(t, ca_path_from_env(""), "")
}

@(test)
test_parse_curlrc_proxy :: proc(t: ^testing.T) {
	// Libcurl does not read .curlrc: proxy settings configured only
	// there must be parsed and forwarded, or downloads that used the
	// curl subprocess go direct and fail behind a required proxy.
	cfg: Curlrc_Proxy
	parse_curlrc_proxy_into(
		"# comment\n" +
		"proxy = \"http://proxy.example.com:8080\"\n" +
		"noproxy = localhost,127.0.0.1\n" +
		"proxy-user = alice:secret\n" +
		"proxytunnel\n" +
		"proxy-header = \"X-Proxy-Auth: token\"\n" +
		"user-agent = ignored\n",
		&cfg,
	)
	testing.expect(t, cfg.has_proxy && cfg.proxy == "http://proxy.example.com:8080", "curlrc proxy parsed")
	testing.expect(t, cfg.has_noproxy && cfg.noproxy == "localhost,127.0.0.1", "curlrc noproxy parsed")
	testing.expect(t, cfg.has_proxy_user && cfg.proxy_user == "alice:secret", "curlrc proxy-user parsed")
	testing.expect(t, cfg.has_proxytunnel && cfg.proxytunnel, "curlrc proxytunnel parsed")
	testing.expect(t, len(cfg.proxy_headers) == 1 && cfg.proxy_headers[0] == "X-Proxy-Auth: token", "curlrc proxy-header parsed")
	// Origin credentials (`user`/`-u`) parse separately from
	// proxy-user for CURLOPT_USERPWD (5) forwarding: dropping
	// them makes an authenticated origin return 401 where the
	// curl subprocess sent them. Later options win.
	testing.expect_value(t, int(option.USERPWD), 10005)
	cfg = {}
	// curl decodes \v in a quoted value as a vertical tab (0x0b),
	// not as the letter v: forwarding the letter changes the
	// configured credential.
	parse_curlrc_proxy_into("user = \"sample:p\\vss\"\n", &cfg)
	testing.expect(t, cfg.has_user && cfg.user == "sample:p\vss", "curlrc \\v escape decodes to vertical tab")
	parse_curlrc_proxy_into("user = bob:first\nproxy-user = alice:secret\n-u carol:second\n", &cfg)
	testing.expect(t, cfg.has_user && cfg.user == "carol:second", "curlrc user/-u parsed, later wins")
	testing.expect(t, cfg.has_proxy_user && cfg.proxy_user == "alice:secret", "proxy-user stays separate from user")
	cfg = {}
	parse_curlrc_proxy_into("verbose\n", &cfg)
	testing.expect(t, !cfg.has_user, "no user option means no USERPWD forwarding")
	// Long option names are case-insensitive in the curl tool
	// (verified with `curl --libcurl` probes: `USER` and
	// `TLSV1.2` both take effect, and `CONFIG` includes), so
	// they parse here too; values keep their case.
	cfg = {}
	parse_curlrc_proxy_into("USER = Bob:Secret\nTLSV1.2\n", &cfg)
	testing.expect(t, cfg.has_user && cfg.user == "Bob:Secret", "uppercase USER parsed, value case kept")
	testing.expect(t, cfg.has_ssl_version && cfg.ssl_version == CURL_SSLVERSION_TLSv1_2, "uppercase TLSV1.2 parsed")
	if include, is_include := curlrc_include_path("CONFIG = /etc/extra.curlrc"); true {
		testing.expect(t, is_include && include == "/etc/extra.curlrc", "uppercase CONFIG include parsed")
	}

	// Short forms, SOCKS spellings, later options winning, and an
	// explicit empty proxy (disables proxying, overriding env vars).
	cfg = {}
	parse_curlrc_proxy_into("-x http://first.example.com:3128\nsocks5 = 127.0.0.1:1080\n", &cfg)
	testing.expect(t, cfg.has_proxy && cfg.proxy == "socks5://127.0.0.1:1080", "later socks5 wins over -x")
	// socks5-hostname has no libcurl scheme of that name; it maps to
	// socks5h:// (proxy-side hostname resolution).
	cfg = {}
	parse_curlrc_proxy_into("socks5-hostname = localhost:1080\n", &cfg)
	testing.expect(t, cfg.has_proxy && cfg.proxy == "socks5h://localhost:1080", "socks5-hostname maps to socks5h scheme")
	cfg = {}
	parse_curlrc_proxy_into("proxy = \"\"\n", &cfg)
	testing.expect(t, cfg.has_proxy && cfg.proxy == "", "empty curlrc proxy disables proxying")
	cfg = {}
	parse_curlrc_proxy_into("--proxy1.0 proxy.example.com:8080\nproxy-anyauth\nno-proxytunnel\n", &cfg)
	testing.expect(t, cfg.has_proxy && cfg.proxy == "proxy.example.com:8080", "proxy1.0 host parsed")
	testing.expect(t, cfg.has_proxy_type && cfg.proxy_type == CURLPROXY_HTTP_1_0, "proxy1.0 type parsed")
	testing.expect(t, cfg.has_proxy_auth && cfg.proxy_auth == CURLAUTH_ANY, "proxy-anyauth parsed")
	testing.expect(t, cfg.has_proxytunnel && !cfg.proxytunnel, "no-proxytunnel parsed")
	// No proxy options: nothing forwarded, libcurl env vars apply.
	cfg = {}
	parse_curlrc_proxy_into("verbose\n", &cfg)
	testing.expect(t, !cfg.has_proxy && !cfg.has_noproxy, "no proxy options means no forwarding")
	// cacert/capath are parsed for CAINFO/CAPATH forwarding (libcurl
	// never reads .curlrc, so a custom issuer named only there would
	// fail verification). Later options win; quoted values unquote.
	cfg = {}
	parse_curlrc_proxy_into("cacert = /etc/first-ca.pem\n--cacert \"/etc/custom ca.pem\"\ncapath: /etc/ssl/certs\n", &cfg)
	testing.expect(t, cfg.has_cacert && cfg.cacert == "/etc/custom ca.pem", "curlrc cacert parsed, later wins")
	testing.expect(t, cfg.has_capath && cfg.capath == "/etc/ssl/certs", "curlrc capath parsed")
	cfg = {}
	parse_curlrc_proxy_into("verbose\n", &cfg)
	testing.expect(t, !cfg.has_cacert && !cfg.has_capath, "no CA options means env CA settings stand")
	// proxy-cacert/proxy-capath verify an HTTPS proxy itself and
	// must reach CURLOPT_PROXY_CAINFO/CAPATH (246/247), separately
	// from the origin cacert/capath. Later options win.
	testing.expect_value(t, int(option.PROXY_CAINFO), 10246)
	testing.expect_value(t, int(option.PROXY_CAPATH), 10247)
	cfg = {}
	parse_curlrc_proxy_into("proxy-cacert = /etc/first-proxy-ca.pem\n--proxy-cacert \"/etc/proxy ca.pem\"\nproxy-capath: /etc/proxy-certs\n", &cfg)
	testing.expect(t, cfg.has_proxy_cacert && cfg.proxy_cacert == "/etc/proxy ca.pem", "curlrc proxy-cacert parsed, later wins")
	testing.expect(t, cfg.has_proxy_capath && cfg.proxy_capath == "/etc/proxy-certs", "curlrc proxy-capath parsed")
	testing.expect(t, !cfg.has_cacert && !cfg.has_capath, "proxy CA options do not set origin CA")
	cfg = {}
	parse_curlrc_proxy_into("verbose\n", &cfg)
	testing.expect(t, !cfg.has_proxy_cacert && !cfg.has_proxy_capath, "no proxy CA options means nothing forwarded")
	testing.expect_value(t, int(option.MAXFILESIZE_LARGE), 30117)
	cfg = {}
	parse_curlrc_proxy_into("max-filesize = 2k\n", &cfg)
	testing.expect(t, cfg.has_max_filesize && !cfg.invalid_max_filesize && cfg.max_filesize == 2048, "max-filesize 2k parsed")
	cfg = {}
	parse_curlrc_proxy_into("max-filesize = 3M\n", &cfg)
	testing.expect(t, cfg.has_max_filesize && !cfg.invalid_max_filesize && cfg.max_filesize == 3*1024*1024, "max-filesize 3M parsed")
	cfg = {}
	parse_curlrc_proxy_into("max-filesize = 512b\n", &cfg)
	testing.expect(t, cfg.has_max_filesize && !cfg.invalid_max_filesize && cfg.max_filesize == 512, "max-filesize 512b parsed")
	cfg = {}
	parse_curlrc_proxy_into("max-filesize = -1\n", &cfg)
	testing.expect(t, !cfg.has_max_filesize && cfg.invalid_max_filesize, "negative max-filesize rejected")
	cfg = {}
	parse_curlrc_proxy_into("max-filesize = 10kb\n", &cfg)
	testing.expect(t, !cfg.has_max_filesize && cfg.invalid_max_filesize, "invalid max-filesize suffix rejected")
	cfg = {}
	parse_curlrc_proxy_into("max-filesize = 2.5M\n", &cfg)
	testing.expect(t, cfg.has_max_filesize && !cfg.invalid_max_filesize && cfg.max_filesize == 2*1024*1024+512*1024, "fractional max-filesize 2.5M parsed")
	cfg = {}
	parse_curlrc_proxy_into("max-filesize = 0.5k\n", &cfg)
	testing.expect(t, cfg.has_max_filesize && !cfg.invalid_max_filesize && cfg.max_filesize == 512, "fractional max-filesize 0.5k parsed")
	cfg = {}
	parse_curlrc_proxy_into("max-filesize = 2.M\n", &cfg)
	testing.expect(t, !cfg.has_max_filesize && cfg.invalid_max_filesize, "trailing-dot max-filesize rejected")
	cfg = {}
	parse_curlrc_proxy_into("max-filesize = 8192P\n", &cfg)
	testing.expect(t, !cfg.has_max_filesize && cfg.invalid_max_filesize, "overflowing max-filesize rejected")
	// Client cert/key for mutual TLS must be parsed for
	// SSLCERT/SSLKEY forwarding (25/87); cert file:password splits
	// into KEYPASSWD (26), later pass/cert-password wins, and a
	// later cert without a password keeps the earlier password.
	testing.expect_value(t, int(option.SSLCERT), 10025)
	testing.expect_value(t, int(option.SSLKEY), 10087)
	testing.expect_value(t, int(option.KEYPASSWD), 10026)
	cfg = {}
	parse_curlrc_proxy_into("cert = /etc/client.pem:secret\nkey = \"/etc/client key.pem\"\ncert-type = P12\nkey-type = DER\n", &cfg)
	testing.expect(t, cfg.has_cert && cfg.cert == "/etc/client.pem", "curlrc cert parsed without password")
	testing.expect(t, cfg.has_key_passwd && cfg.key_passwd == "secret", "cert password parsed")
	testing.expect(t, cfg.has_key && cfg.key == "/etc/client key.pem", "curlrc key parsed")
	testing.expect(t, cfg.has_cert_type && cfg.cert_type == "P12", "curlrc cert-type parsed")
	testing.expect(t, cfg.has_key_type && cfg.key_type == "DER", "curlrc key-type parsed")
	cfg = {}
	parse_curlrc_proxy_into("-E /etc/first.pem:one\npass = two\n--cert /etc/second.pem\n", &cfg)
	testing.expect(t, cfg.has_cert && cfg.cert == "/etc/second.pem", "later cert wins over -E")
	testing.expect(t, cfg.has_key_passwd && cfg.key_passwd == "two", "later pass wins, bare cert keeps password")
	// Single-pass decoding of escaped backslashes and colons applies
	// only to the cert filename; passwords stay verbatim for both
	// cert and proxy-cert.
	cfg = {}
	parse_curlrc_proxy_into("cert = '/etc/a\\\\b\\:c.pem:p\\\\w\\:1'\nproxy-cert = '/etc/d\\\\\\:e.pem:s\\\\ec'\n", &cfg)
	testing.expect_value(t, cfg.cert, "/etc/a\\b:c.pem")
	testing.expect_value(t, cfg.key_passwd, "p\\\\w\\:1")
	testing.expect_value(t, cfg.proxy_cert, "/etc/d\\:e.pem")
	testing.expect_value(t, cfg.proxy_key_passwd, "s\\\\ec")
	// A PKCS#11 cert URI stays whole (no file:password split)
	// and selects type ENG, as in the curl tool; an explicit
	// cert-type wins in either order, and a later file cert
	// drops the implicit ENG.
	cfg = {}
	parse_curlrc_proxy_into("cert = \"pkcs11:object=Client;type=cert\"\n", &cfg)
	testing.expect(t, cfg.has_cert && cfg.cert == "pkcs11:object=Client;type=cert", "pkcs11 cert URI preserved whole")
	testing.expect(t, !cfg.has_key_passwd, "pkcs11 URI remainder is not a password")
	testing.expect(t, cfg.has_cert_type && cfg.cert_type == "ENG", "pkcs11 cert selects ENG type")
	cfg = {}
	parse_curlrc_proxy_into("cert-type = PEM\ncert = \"PKCS11:object=Client\"\n", &cfg)
	testing.expect(t, cfg.cert == "PKCS11:object=Client" && cfg.cert_type == "PEM", "explicit cert-type before pkcs11 URI wins")
	cfg = {}
	parse_curlrc_proxy_into("cert = \"pkcs11:object=Client\"\ncert = /etc/client.pem\n", &cfg)
	testing.expect(t, cfg.cert == "/etc/client.pem" && !cfg.has_cert_type, "later file cert drops implicit ENG")
	// The bare scheme is a PKCS#11 URI too (empty path): it
	// stays whole with implicit ENG instead of splitting into
	// a certificate file named `pkcs11`. An explicit PROV
	// cert-type (provider-based OpenSSL) wins over the
	// implicit ENG.
	cfg = {}
	parse_curlrc_proxy_into("cert = \"pkcs11:\"\n", &cfg)
	testing.expect(t, cfg.has_cert && cfg.cert == "pkcs11:", "bare pkcs11: cert URI preserved whole")
	testing.expect(t, !cfg.has_key_passwd, "bare pkcs11: is not split as file:password")
	testing.expect(t, cfg.has_cert_type && cfg.cert_type == "ENG", "bare pkcs11: selects ENG type")
	cfg = {}
	parse_curlrc_proxy_into("cert-type = PROV\ncert = \"pkcs11:object=Client\"\n", &cfg)
	testing.expect(t, cfg.cert_type == "PROV", "explicit PROV cert-type wins over implicit ENG")
	cfg = {}
	parse_curlrc_proxy_into("proxy-cert = \"pkcs11:\"\n", &cfg)
	testing.expect(t, cfg.has_proxy_cert && cfg.proxy_cert == "pkcs11:", "bare pkcs11: proxy-cert URI preserved whole")
	testing.expect(t, cfg.has_proxy_cert_type && cfg.proxy_cert_type == "ENG", "bare pkcs11: proxy-cert selects ENG type")
	cfg = {}
	parse_curlrc_proxy_into("proxy-cert = \"pkcs11:object=Proxy;type=cert\"\n", &cfg)
	testing.expect(t, cfg.has_proxy_cert && cfg.proxy_cert == "pkcs11:object=Proxy;type=cert", "pkcs11 proxy-cert URI preserved whole")
	testing.expect(t, !cfg.has_proxy_key_passwd, "pkcs11 proxy URI remainder is not a password")
	testing.expect(t, cfg.has_proxy_cert_type && cfg.proxy_cert_type == "ENG", "pkcs11 proxy-cert selects ENG type")
	// An escaped colon in a cert filename stays in the
	// filename (unescaped); only the first unescaped colon
	// separates the password. Same for proxy-cert.
	cfg = {}
	parse_curlrc_proxy_into("cert = \"/tmp/cert\\\\:name.pem:pw\"\nproxy-cert = /tmp/p\\:x.pem\n", &cfg)
	testing.expect(t, cfg.cert == "/tmp/cert:name.pem", "escaped colon preserved in cert filename")
	testing.expect(t, cfg.has_key_passwd && cfg.key_passwd == "pw", "unescaped colon separates cert password")
	testing.expect(t, cfg.proxy_cert == "/tmp/p:x.pem" && !cfg.has_proxy_key_passwd, "escaped colon preserved in proxy-cert filename")
	// A trailing colon with an empty password suffix keeps the
	// password configured earlier, for cert and proxy-cert
	// alike (curl tool behavior); it does not clear it.
	cfg = {}
	parse_curlrc_proxy_into("pass = previous\ncert = /tmp/client.pem:\nproxy-pass = proxy-previous\nproxy-cert = /tmp/proxy.pem:\n", &cfg)
	testing.expect(t, cfg.cert == "/tmp/client.pem" && cfg.has_key_passwd && cfg.key_passwd == "previous", "empty cert password suffix keeps earlier pass")
	testing.expect(t, cfg.proxy_cert == "/tmp/proxy.pem" && cfg.has_proxy_key_passwd && cfg.proxy_key_passwd == "proxy-previous", "empty proxy-cert password suffix keeps earlier proxy-pass")
	cfg = {}
	parse_curlrc_proxy_into("verbose\n", &cfg)
	testing.expect(t, !cfg.has_cert && !cfg.has_key && !cfg.has_key_passwd, "no client-cert options means nothing forwarded")
	// Unquoted values stop at whitespace (curl tokenization): a
	// trailing comment is not part of the proxy URL, CA path, or
	// include path. Quoted values keep their spaces.
	cfg = {}
	parse_curlrc_proxy_into(
		"proxy = http://proxy.example:8080 #comment\n" +
		"cacert = /etc/ca.pem # comment\n" +
		"noproxy = localhost,127.0.0.1\t#comment\n",
		&cfg,
	)
	testing.expect(t, cfg.has_proxy && cfg.proxy == "http://proxy.example:8080", "unquoted proxy stops at whitespace")
	testing.expect(t, cfg.has_cacert && cfg.cacert == "/etc/ca.pem", "unquoted cacert stops at whitespace")
	testing.expect(t, cfg.has_noproxy && cfg.noproxy == "localhost,127.0.0.1", "unquoted noproxy stops at tab")
	if include, is_include := curlrc_include_path("config = /etc/extra.curlrc # comment"); true {
		testing.expect(t, is_include && include == "/etc/extra.curlrc", "unquoted include path stops at whitespace")
	}
	// Origin auth methods must reach CURLOPT_HTTPAUTH (107):
	// USERPWD alone defaults to Basic, so a Digest-only origin
	// configured with `digest` in .curlrc would reject the
	// transfer. Methods accumulate into the mask, as in the
	// curl tool; none configured keeps the libcurl Basic
	// default (nothing forwarded).
	testing.expect_value(t, int(option.HTTPAUTH), 107)
	cfg = {}
	parse_curlrc_proxy_into("user = bob:secret\ndigest\n", &cfg)
	testing.expect(t, cfg.has_http_auth && cfg.http_auth == CURLAUTH_DIGEST, "curlrc digest parsed")
	cfg = {}
	parse_curlrc_proxy_into("digest\nbasic\n", &cfg)
	testing.expect(t, cfg.has_http_auth && cfg.http_auth == (CURLAUTH_DIGEST | CURLAUTH_BASIC), "digest and basic accumulate")
	cfg = {}
	parse_curlrc_proxy_into("anyauth\n", &cfg)
	testing.expect(t, cfg.has_http_auth && cfg.http_auth == CURLAUTH_ANY, "curlrc anyauth parsed")
	cfg = {}
	parse_curlrc_proxy_into("negotiate\nntlm\n", &cfg)
	testing.expect(t, cfg.has_http_auth && cfg.http_auth == (CURLAUTH_NEGOTIATE | CURLAUTH_NTLM), "negotiate and ntlm accumulate")
	// Proxy auth does not accumulate: the curl tool selects a
	// single method (anyauth > negotiate > ntlm > digest >
	// basic, either order), so a combined mask must not let a
	// Basic-only proxy receive credentials the tool would have
	// withheld. Origin auth above still accumulates.
	cfg = {}
	parse_curlrc_proxy_into("proxy-digest\nproxy-basic\n", &cfg)
	testing.expect(t, cfg.has_proxy_auth && cfg.proxy_auth == CURLAUTH_DIGEST, "proxy digest selected over basic")
	cfg = {}
	parse_curlrc_proxy_into("proxy-basic\nproxy-digest\n", &cfg)
	testing.expect(t, cfg.has_proxy_auth && cfg.proxy_auth == CURLAUTH_DIGEST, "proxy digest selected over basic, reversed order")
	cfg = {}
	parse_curlrc_proxy_into("proxy-negotiate\nproxy-ntlm\n", &cfg)
	testing.expect(t, cfg.has_proxy_auth && cfg.proxy_auth == CURLAUTH_NEGOTIATE, "proxy negotiate selected over ntlm")
	cfg = {}
	parse_curlrc_proxy_into("proxy-basic\nproxy-anyauth\n", &cfg)
	testing.expect(t, cfg.has_proxy_auth && cfg.proxy_auth == CURLAUTH_ANY, "proxy anyauth selected over basic")
	// Negative options clear bits in order: anyauth then
	// no-basic must not forward BASIC (the tool's ANYSAFE), a
	// later basic re-enables it, and an emptied mask still
	// forwards (has_http_auth) so libcurl's Basic default
	// cannot resurrect an excluded method. =false clears too.
	cfg = {}
	parse_curlrc_proxy_into("user = alice:secret\nanyauth\nno-basic\n", &cfg)
	testing.expect(t, cfg.has_http_auth && cfg.http_auth == (CURLAUTH_ANY &~ CURLAUTH_BASIC), "no-basic clears BASIC from anyauth")
	testing.expect(t, cfg.http_auth & CURLAUTH_BASIC == 0, "excluded BASIC bit clear")
	cfg = {}
	parse_curlrc_proxy_into("anyauth\nno-basic\nbasic\n", &cfg)
	testing.expect(t, cfg.http_auth == CURLAUTH_ANY, "later basic re-enables after no-basic")
	cfg = {}
	parse_curlrc_proxy_into("no-basic\nanyauth\n", &cfg)
	testing.expect(t, cfg.http_auth == CURLAUTH_ANY, "anyauth after no-basic enables all")
	cfg = {}
	parse_curlrc_proxy_into("basic\nno-basic\n", &cfg)
	testing.expect(t, cfg.has_http_auth && cfg.http_auth == 0, "emptied mask still forwards")
	cfg = {}
	parse_curlrc_proxy_into("digest\ndigest = false\n", &cfg)
	testing.expect(t, cfg.invalid_auth_toggle, "digest=false is invalid, not a disable")
	testing.expect(t, cfg.has_http_auth && cfg.http_auth == CURLAUTH_DIGEST, "digest=false does not silently clear digest")
	cfg = {}
	parse_curlrc_proxy_into("ntlm-wb\nno-ntlm-wb\nnegotiate\nno-negotiate\nntlm\n", &cfg)
	testing.expect(t, cfg.http_auth == CURLAUTH_NTLM, "ntlm-wb/negotiate exclusions clear their bits")
	// Proxy exclusions recompute the selection from the enabled
	// set: no-proxy-basic does not demote proxy-anyauth. When
	// nothing remains selected, no PROXYAUTH is forwarded at
	// all (has_proxy_auth clear), as in the curl tool -- a lone
	// no-proxy-digest excludes Digest only and leaves the
	// default Basic proxy authentication the operator never
	// excluded, where PROXYAUTH=0 would disable it entirely.
	// A valued disabling line (`proxy-digest = false`) is invalid
	// (presence-only, like ssl-reqd), never a silent disable that
	// falls back to Basic auth.
	cfg = {}
	parse_curlrc_proxy_into("proxy-anyauth\nno-proxy-basic\n", &cfg)
	testing.expect(t, cfg.has_proxy_auth && cfg.proxy_auth == CURLAUTH_ANY, "no-proxy-basic keeps proxy-anyauth")
	cfg = {}
	parse_curlrc_proxy_into("proxy-digest\nproxy-basic\nno-proxy-digest\n", &cfg)
	testing.expect(t, cfg.has_proxy_auth && cfg.proxy_auth == CURLAUTH_BASIC, "proxy selection falls back after exclusion")
	cfg = {}
	parse_curlrc_proxy_into("no-proxy-digest\n", &cfg)
	testing.expect(t, !cfg.has_proxy_auth, "lone no-proxy-digest forwards no PROXYAUTH, Basic default stands")
	cfg = {}
	parse_curlrc_proxy_into("proxy-digest\nno-proxy-digest\n", &cfg)
	testing.expect(t, !cfg.has_proxy_auth, "excluding the only proxy method forwards no PROXYAUTH")
	cfg = {}
	parse_curlrc_proxy_into("proxy-user = alice:secret\nproxy-digest = false\n", &cfg)
	testing.expect(t, cfg.invalid_auth_toggle, "proxy-digest=false is invalid, not a disable")
	testing.expect(t, !cfg.has_proxy_auth, "proxy-digest=false does not enable any method")
	cfg = {}
	parse_curlrc_proxy_into("proxy-anyauth\nno-proxy-anyauth\n", &cfg)
	testing.expect(t, !cfg.has_proxy_auth, "no-proxy-anyauth forwards no PROXYAUTH")
	// pinnedpubkey must be preserved for CURLOPT_PINNEDPUBLICKEY
	// (10230); dropping it silently unpins the transfer.
	testing.expect_value(t, int(option.PINNEDPUBLICKEY), 10230)
	cfg = {}
	parse_curlrc_proxy_into("pinnedpubkey = sha256//AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=\n", &cfg)
	testing.expect(t, cfg.has_pinned_pubkey && cfg.pinned_pubkey == "sha256//AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=", "curlrc pinnedpubkey parsed")
	// proxy-pinnedpubkey pins the proxy connection itself, which
	// the origin pin does not cover: dropping it sends
	// Proxy-Authorization credentials to a proxy whose key the
	// pin rejects. It parses separately for
	// CURLOPT_PROXY_PINNEDPUBLICKEY (10263); later options win.
	testing.expect_value(t, int(option.PROXY_PINNEDPUBLICKEY), 10263)
	cfg = {}
	parse_curlrc_proxy_into(
		"proxy-pinnedpubkey = sha256//BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=\n" +
		"--proxy-pinnedpubkey sha256//CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC=\n",
		&cfg,
	)
	testing.expect(t, cfg.has_proxy_pinned_pubkey && cfg.proxy_pinned_pubkey == "sha256//CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC=", "curlrc proxy-pinnedpubkey parsed, later wins")
	testing.expect(t, !cfg.has_pinned_pubkey, "proxy pin does not set origin pin")
	cfg = {}
	parse_curlrc_proxy_into("verbose\n", &cfg)
	testing.expect(t, !cfg.has_proxy_pinned_pubkey, "no proxy pin means nothing forwarded")
	testing.expect(t, !cfg.has_http_auth, "no auth method means Basic default stands")
	// Protocol restrictions must reach PROTOCOLS_STR (10318) /
	// REDIR_PROTOCOLS_STR (10319), expanded from the curl-tool
	// modifier syntax libcurl itself rejects: dropping an
	// HTTPS-only .curlrc policy lets HTTP sources and redirects
	// proceed and sends forwarded USERPWD in cleartext.
	testing.expect_value(t, int(option.PROTOCOLS_STR), 10318)
	testing.expect_value(t, int(option.REDIR_PROTOCOLS_STR), 10319)
	cfg = {}
	parse_curlrc_proxy_into("proto = \"=https\"\nproto-redir = \"=https\"\n", &cfg)
	testing.expect(t, cfg.has_proto && cfg.proto == "https", "proto =https expands to https only")
	testing.expect(t, cfg.has_proto_redir && cfg.proto_redir == "https", "proto-redir =https expands to https only")
	cfg = {}
	parse_curlrc_proxy_into("proto-redir = \"-http\"\n", &cfg)
	testing.expect(t, cfg.has_proto_redir && cfg.proto_redir == "ftp,ftps,https", "proto-redir -http drops http from redirect defaults")
	cfg = {}
	parse_curlrc_proxy_into("proto = \"-http,-ftp\"\n", &cfg)
	testing.expect(
		t,
		cfg.has_proto && !strings.contains(cfg.proto, "http,") && strings.contains(cfg.proto, "https"),
		"proto -http,-ftp keeps https, drops http/ftp",
	)
	// Each occurrence restarts from the default set, as in the
	// curl tool: a later -ftp re-allows http an earlier =https
	// had excluded.
	cfg = {}
	parse_curlrc_proxy_into("proto = \"=https\"\nproto = \"-ftp\"\n", &cfg)
	testing.expect(t, cfg.has_proto && strings.contains(cfg.proto, "http,"), "later proto occurrence restarts from defaults")
	// Nothing allowed expands empty; apply refuses the transfer
	// instead of forwarding a list libcurl rejects.
	cfg = {}
	parse_curlrc_proxy_into("proto = \"-all\"\n", &cfg)
	testing.expect(t, cfg.has_proto && cfg.proto == "", "proto -all expands to empty allowed set")
	cfg = {}
	parse_curlrc_proxy_into("verbose\n", &cfg)
	testing.expect(t, !cfg.has_proto && !cfg.has_proto_redir, "no proto options means no restriction forwarded")
}

// A libcurl build without the configured auth method rejects
// HTTPAUTH/PROXYAUTH (CURLE_NOT_BUILT_IN) and keeps its default
// Basic mask: applying the config must report failure so both
// transfer paths refuse instead of sending the forwarded
// credentials as Basic. A fake setopt rejects one option at a time.
// The fake's state is process-global and `odin test src/http` runs
// tests in parallel (no ODIN_TEST_THREADS=1 for this package), so
// every test touching the fake_* globals below must hold this mutex
// for its full body; otherwise one test clearing fake_reject_enabled
// can land between another setting it and its apply call, silently
// un-rejecting the option under test.
@(private)
fake_setopt_mutex: sync.Mutex
@(private)
fake_rejected_option: option
@(private)
fake_reject_enabled: bool
@(private)
fake_netrc_seen: bool
@(private)
fake_netrc_value: c.long
@(private)
fake_netrc_file_seen: bool
@(private)
fake_proxy_capath_seen: bool
@(private)
fake_proxy_capath_value: [256]u8
@(private)
fake_proxy_capath_value_len: int
@(private)
fake_proxy_pin_seen: bool
@(private)
fake_ssh_known_hosts_seen: bool
// Captured SSH option values, copied like fake_hsts_value:
// the MD5 and SHA-256 pins are captured separately so a test
// can tell a wrong CURLOPT or pin string from the right one.
@(private)
fake_ssh_known_hosts_value: [256]u8
@(private)
fake_ssh_known_hosts_value_len: int
@(private)
fake_ssh_host_pub_md5_seen: bool
@(private)
fake_ssh_host_pub_md5_value: [256]u8
@(private)
fake_ssh_host_pub_md5_value_len: int
@(private)
fake_ssh_host_pub_sha256_seen: bool
@(private)
fake_ssh_host_pub_sha256_value: [256]u8
@(private)
fake_ssh_host_pub_sha256_value_len: int
@(private)
fake_use_ssl_seen: bool
@(private)
fake_use_ssl: c.long
@(private)
fake_cert_status_seen: bool
@(private)
fake_cert_status: c.long
@(private)
fake_crlfile_seen: bool
@(private)
fake_proxy_crlfile_seen: bool
@(private)
fake_maxredirs_seen: bool
@(private)
fake_maxredirs: c.long
@(private)
fake_http_auth_seen: bool
@(private)
fake_http_auth: c.long
@(private)
fake_proxy_auth_seen: bool
@(private)
fake_proxy_auth: c.long
@(private)
fake_ssl_version_seen: bool
@(private)
fake_ssl_version: c.long
@(private)
fake_proxy_ssl_version_seen: bool
@(private)
fake_proxy_ssl_version: c.long
// Simulates pre-7.85 libcurl: PROTOCOLS_STR/REDIR_PROTOCOLS_STR
// are unknown options, the legacy mask options are accepted and
// their values captured. Guarded by fake_setopt_mutex like the
// rest of the fake state.
@(private)
fake_reject_protocol_str: bool
@(private)
fake_protocols_mask: c.long
@(private)
fake_redir_protocols_mask: c.long
@(private)
fake_protocols_mask_seen: bool
@(private)
fake_redir_protocols_mask_seen: bool
@(private)
fake_proxy_cert_seen: bool
@(private)
fake_ciphers_seen: bool
@(private)
fake_tls13_ciphers_seen: bool
@(private)
fake_proxy_ciphers_seen: bool
@(private)
fake_proxy_tls13_ciphers_seen: bool
@(private)
fake_proxy_key_seen: bool
@(private)
fake_hsts_seen: bool
@(private)
fake_hsts_ctrl_seen: bool
@(private)
fake_hsts_ctrl: c.long
// Captured HSTS cache path (copied: the setopt cstring is freed
// by the caller right after the call).
@(private)
fake_hsts_value: [256]u8
@(private)
fake_hsts_value_len: int
@(private)
fake_default_protocol_seen: bool
// Captured DEFAULT_PROTOCOL value, copied like fake_hsts_value.
@(private)
fake_default_protocol_value: [256]u8
@(private)
fake_default_protocol_value_len: int
@(private)
fake_aws_sigv4_seen: bool
@(private)
fake_aws_sigv4_value: [256]u8
@(private)
fake_aws_sigv4_value_len: int
@(private)
fake_ssh_key_seen: bool
@(private)
fake_ssh_key_value: [256]u8
@(private)
fake_ssh_key_value_len: int
@(private)
fake_sslkey_seen: bool
@(private)
fake_bearer_seen: bool
@(private)
fake_cookie_seen: bool
@(private)
fake_cookie_value: [256]u8
@(private)
fake_cookie_value_len: int
@(private)
fake_cookiefile_seen: int
@(private)
fake_cookiefile_value: [256]u8
@(private)
fake_cookiefile_value_len: int
@(private)
fake_cookiejar_seen: int
@(private)
fake_cookiejar_value: [256]u8
@(private)
fake_cookiejar_value_len: int
@(private)
fake_bearer_value: [256]u8
@(private)
fake_bearer_value_len: int
@(private)
fake_timeout_seen: bool
@(private)
fake_timeout: c.long
@(private)
fake_timeout_ms_seen: bool
@(private)
fake_timeout_ms: c.long
@(private)
fake_low_speed_limit_seen: bool
@(private)
fake_low_speed_limit: c.long
@(private)
fake_low_speed_time_seen: bool
@(private)
fake_low_speed_time: c.long

@(private)
fake_easy_setopt :: proc "c" (handle: ^CURL, opt: option, #c_vararg args: ..any) -> code {
	if fake_reject_enabled && opt == fake_rejected_option {
		return code(4) // CURLE_NOT_BUILT_IN
	}
	if fake_reject_protocol_str && (opt == .PROTOCOLS_STR || opt == .REDIR_PROTOCOLS_STR) {
		return code(48) // CURLE_UNKNOWN_OPTION
	}
	if opt == .NETRC {
		ap: intrinsics.c_va_list
		intrinsics.c_va_start(&ap, args)
		fake_netrc_value = intrinsics.c_va_arg(&ap, c.long)
		intrinsics.c_va_end(&ap)
		fake_netrc_seen = true
	} else if opt == .NETRC_FILE {
		fake_netrc_file_seen = true
	} else if opt == .PROXY_CAPATH {
		ap: intrinsics.c_va_list
		intrinsics.c_va_start(&ap, args)
		value := intrinsics.c_va_arg(&ap, cstring)
		intrinsics.c_va_end(&ap)
		fake_proxy_capath_seen = true
		fake_proxy_capath_value_len = 0
		if value != nil {
			bytes := ([^]u8)(value)
			for fake_proxy_capath_value_len < len(fake_proxy_capath_value) && bytes[fake_proxy_capath_value_len] != 0 {
				fake_proxy_capath_value[fake_proxy_capath_value_len] = bytes[fake_proxy_capath_value_len]
				fake_proxy_capath_value_len += 1
			}
		}
	} else if opt == .PROXY_PINNEDPUBLICKEY {
		fake_proxy_pin_seen = true
	} else if opt == .SSH_KNOWNHOSTS || opt == .SSH_HOST_PUBLIC_KEY_MD5 || opt == .SSH_HOST_PUBLIC_KEY_SHA256 {
		ap: intrinsics.c_va_list
		intrinsics.c_va_start(&ap, args)
		value := intrinsics.c_va_arg(&ap, cstring)
		intrinsics.c_va_end(&ap)
		buf: ^[256]u8
		buf_len: ^int
		#partial switch opt {
		case .SSH_KNOWNHOSTS:
			fake_ssh_known_hosts_seen = true
			buf = &fake_ssh_known_hosts_value
			buf_len = &fake_ssh_known_hosts_value_len
		case .SSH_HOST_PUBLIC_KEY_MD5:
			fake_ssh_host_pub_md5_seen = true
			buf = &fake_ssh_host_pub_md5_value
			buf_len = &fake_ssh_host_pub_md5_value_len
		case .SSH_HOST_PUBLIC_KEY_SHA256:
			fake_ssh_host_pub_sha256_seen = true
			buf = &fake_ssh_host_pub_sha256_value
			buf_len = &fake_ssh_host_pub_sha256_value_len
		}
		buf_len^ = 0
		if value != nil {
			bytes := cast([^]u8)value
			for buf_len^ < len(buf^) && bytes[buf_len^] != 0 {
				buf^[buf_len^] = bytes[buf_len^]
				buf_len^ += 1
			}
		}
	} else if opt == .USE_SSL {
		ap: intrinsics.c_va_list
		intrinsics.c_va_start(&ap, args)
		fake_use_ssl = intrinsics.c_va_arg(&ap, c.long)
		intrinsics.c_va_end(&ap)
		fake_use_ssl_seen = true
	} else if opt == .SSL_VERIFYSTATUS {
		ap: intrinsics.c_va_list
		intrinsics.c_va_start(&ap, args)
		fake_cert_status = intrinsics.c_va_arg(&ap, c.long)
		intrinsics.c_va_end(&ap)
		fake_cert_status_seen = true
	} else if opt == .PROXY_SSLCERT {
		fake_proxy_cert_seen = true
	} else if opt == .PROXY_SSLKEY {
		fake_proxy_key_seen = true
	} else if opt == .HSTS_CTRL {
		ap: intrinsics.c_va_list
		intrinsics.c_va_start(&ap, args)
		fake_hsts_ctrl = intrinsics.c_va_arg(&ap, c.long)
		intrinsics.c_va_end(&ap)
		fake_hsts_ctrl_seen = true
	} else if opt == .HSTS {
		ap: intrinsics.c_va_list
		intrinsics.c_va_start(&ap, args)
		value := intrinsics.c_va_arg(&ap, cstring)
		intrinsics.c_va_end(&ap)
		fake_hsts_seen = true
		fake_hsts_value_len = 0
		if value != nil {
			bytes := cast([^]u8)value
			for fake_hsts_value_len < len(fake_hsts_value) && bytes[fake_hsts_value_len] != 0 {
				fake_hsts_value[fake_hsts_value_len] = bytes[fake_hsts_value_len]
				fake_hsts_value_len += 1
			}
		}
	} else if opt == .DEFAULT_PROTOCOL {
		ap: intrinsics.c_va_list
		intrinsics.c_va_start(&ap, args)
		value := intrinsics.c_va_arg(&ap, cstring)
		intrinsics.c_va_end(&ap)
		fake_default_protocol_seen = true
		fake_default_protocol_value_len = 0
		if value != nil {
			bytes := cast([^]u8)value
			for fake_default_protocol_value_len < len(fake_default_protocol_value) && bytes[fake_default_protocol_value_len] != 0 {
				fake_default_protocol_value[fake_default_protocol_value_len] = bytes[fake_default_protocol_value_len]
				fake_default_protocol_value_len += 1
			}
		}
	} else if opt == .TIMEOUT || opt == .TIMEOUT_MS || opt == .LOW_SPEED_LIMIT || opt == .LOW_SPEED_TIME {
		ap: intrinsics.c_va_list
		intrinsics.c_va_start(&ap, args)
		value := intrinsics.c_va_arg(&ap, c.long)
		intrinsics.c_va_end(&ap)
		#partial switch opt {
		case .TIMEOUT:
			fake_timeout_seen = true
			fake_timeout = value
		case .TIMEOUT_MS:
			fake_timeout_ms_seen = true
			fake_timeout_ms = value
		case .LOW_SPEED_LIMIT:
			fake_low_speed_limit_seen = true
			fake_low_speed_limit = value
		case .LOW_SPEED_TIME:
			fake_low_speed_time_seen = true
			fake_low_speed_time = value
		}
	} else if opt == .AWS_SIGV4 || opt == .SSH_PRIVATE_KEYFILE || opt == .XOAUTH2_BEARER || opt == .COOKIE || opt == .COOKIEFILE || opt == .COOKIEJAR {
		ap: intrinsics.c_va_list
		intrinsics.c_va_start(&ap, args)
		value := intrinsics.c_va_arg(&ap, cstring)
		intrinsics.c_va_end(&ap)
		buf: ^[256]u8
		buf_len: ^int
		if opt == .AWS_SIGV4 {
			fake_aws_sigv4_seen = true
			buf = &fake_aws_sigv4_value
			buf_len = &fake_aws_sigv4_value_len
		} else if opt == .XOAUTH2_BEARER {
			fake_bearer_seen = true
			buf = &fake_bearer_value
			buf_len = &fake_bearer_value_len
		} else if opt == .COOKIE {
			fake_cookie_seen = true
			buf = &fake_cookie_value
			buf_len = &fake_cookie_value_len
		} else if opt == .COOKIEFILE {
			fake_cookiefile_seen += 1
			buf = &fake_cookiefile_value
			buf_len = &fake_cookiefile_value_len
		} else if opt == .COOKIEJAR {
			fake_cookiejar_seen += 1
			buf = &fake_cookiejar_value
			buf_len = &fake_cookiejar_value_len
		} else {
			fake_ssh_key_seen = true
			buf = &fake_ssh_key_value
			buf_len = &fake_ssh_key_value_len
		}
		buf_len^ = 0
		if value != nil {
			bytes := cast([^]u8)value
			for buf_len^ < len(buf^) && bytes[buf_len^] != 0 {
				buf^[buf_len^] = bytes[buf_len^]
				buf_len^ += 1
			}
		}
	} else if opt == .SSLKEY {
		fake_sslkey_seen = true
	} else if opt == .SSL_CIPHER_LIST {
		fake_ciphers_seen = true
	} else if opt == .TLS13_CIPHERS {
		fake_tls13_ciphers_seen = true
	} else if opt == .PROXY_SSL_CIPHER_LIST {
		fake_proxy_ciphers_seen = true
	} else if opt == .PROXY_TLS13_CIPHERS {
		fake_proxy_tls13_ciphers_seen = true
	} else if opt == .CRLFILE {
		fake_crlfile_seen = true
	} else if opt == .PROXY_CRLFILE {
		fake_proxy_crlfile_seen = true
	} else if opt == .MAXREDIRS {
		ap: intrinsics.c_va_list
		intrinsics.c_va_start(&ap, args)
		fake_maxredirs = intrinsics.c_va_arg(&ap, c.long)
		intrinsics.c_va_end(&ap)
		fake_maxredirs_seen = true
	} else if opt == .HTTPAUTH || opt == .PROXYAUTH || opt == .SSLVERSION || opt == .PROXY_SSLVERSION {
		ap: intrinsics.c_va_list
		intrinsics.c_va_start(&ap, args)
		value := intrinsics.c_va_arg(&ap, c.long)
		intrinsics.c_va_end(&ap)
		#partial switch opt {
		case .HTTPAUTH:
			fake_http_auth_seen = true
			fake_http_auth = value
		case .PROXYAUTH:
			fake_proxy_auth_seen = true
			fake_proxy_auth = value
		case .SSLVERSION:
			fake_ssl_version_seen = true
			fake_ssl_version = value
		case .PROXY_SSLVERSION:
			fake_proxy_ssl_version_seen = true
			fake_proxy_ssl_version = value
		}
	} else if opt == .PROTOCOLS || opt == .REDIR_PROTOCOLS {
		ap: intrinsics.c_va_list
		intrinsics.c_va_start(&ap, args)
		mask := intrinsics.c_va_arg(&ap, c.long)
		intrinsics.c_va_end(&ap)
		if opt == .PROTOCOLS {
			fake_protocols_mask_seen = true
			fake_protocols_mask = mask
		} else {
			fake_redir_protocols_mask_seen = true
			fake_redir_protocols_mask = mask
		}
	}
	return .E_OK
}

@(test)
test_apply_curlrc_config_rejected_auth_refuses :: proc(t: ^testing.T) {
	sync.mutex_lock(&fake_setopt_mutex)
	defer sync.mutex_unlock(&fake_setopt_mutex)
	api := Curl_API{easy_setopt = fake_easy_setopt}
	cfg: Curlrc_Proxy
	parse_curlrc_proxy_into("user = bob:secret\nntlm\nproxy-user = alice:secret\nproxy-ntlm\n", &cfg)
	fake_reject_enabled = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg), "accepted auth methods apply cleanly")
	fake_reject_enabled = true
	fake_rejected_option = .HTTPAUTH
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg), "rejected HTTPAUTH must refuse the transfer")
	fake_rejected_option = .PROXYAUTH
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg), "rejected PROXYAUTH must refuse the transfer")
	// A pin libcurl cannot apply must likewise refuse rather
	// than proceed unpinned.
	cfg = {}
	parse_curlrc_proxy_into("pinnedpubkey = sha256//AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=\n", &cfg)
	fake_rejected_option = .PINNEDPUBLICKEY
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg), "rejected PINNEDPUBLICKEY must refuse the transfer")
	fake_reject_enabled = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg), "accepted pin applies cleanly")
	// The proxy pin reaches the handle as
	// PROXY_PINNEDPUBLICKEY and likewise refuses when libcurl
	// rejects it, rather than sending proxy credentials to an
	// unpinned proxy.
	cfg = {}
	parse_curlrc_proxy_into("proxy-pinnedpubkey = sha256//AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=\n", &cfg)
	fake_proxy_pin_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg), "accepted proxy pin applies cleanly")
	testing.expect(t, fake_proxy_pin_seen, "proxy pin forwarded to libcurl handle")
	fake_reject_enabled = true
	fake_rejected_option = .PROXY_PINNEDPUBLICKEY
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg), "rejected PROXY_PINNEDPUBLICKEY must refuse the transfer")
	fake_reject_enabled = false
	// ssl-reqd forwards as USE_SSL=CURLUSESSL_ALL (119/3) on the
	// shared apply path: without it an FTP source refusing TLS
	// still receives the forwarded USERPWD password in
	// plaintext. A rejected USE_SSL refuses the transfer, and a
	// later no-ssl-reqd forwards the explicit disable.
	testing.expect_value(t, int(option.USE_SSL), 119)
	cfg = {}
	parse_curlrc_proxy_into("user = bob:secret\nssl-reqd\n", &cfg)
	testing.expect(t, cfg.has_ssl_reqd && cfg.ssl_reqd, "ssl-reqd parsed")
	fake_use_ssl_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg), "accepted ssl-reqd applies cleanly")
	testing.expect(t, fake_use_ssl_seen, "USE_SSL forwarded to libcurl handle")
	testing.expect_value(t, fake_use_ssl, CURLUSESSL_ALL)
	fake_reject_enabled = true
	fake_rejected_option = .USE_SSL
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg), "rejected USE_SSL must refuse the transfer")
	fake_reject_enabled = false
	cfg = {}
	parse_curlrc_proxy_into("ssl-reqd\nno-ssl-reqd\n", &cfg)
	testing.expect(t, cfg.has_ssl_reqd && !cfg.ssl_reqd, "no-ssl-reqd clears the requirement")
	fake_use_ssl_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg), "cleared ssl-reqd applies cleanly")
	testing.expect(t, fake_use_ssl_seen, "USE_SSL disable forwarded")
	testing.expect_value(t, fake_use_ssl, CURLUSESSL_NONE)
	// Presence-only: a valued form is invalid and apply refuses
	// (before forwarding user/USE_SSL), never a disable that
	// would send the FTP password in plaintext. A later bare
	// toggle clears the invalid state.
	cfg = {}
	parse_curlrc_proxy_into("user = bob:secret\nssl-reqd = false\n", &cfg)
	testing.expect(t, cfg.invalid_ssl_reqd, "ssl-reqd=false is invalid, not a disable")
	fake_use_ssl_seen = false
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg), "invalid ssl-reqd must refuse the transfer")
	testing.expect(t, !fake_use_ssl_seen, "invalid ssl-reqd forwards no USE_SSL disable")
	cfg = {}
	parse_curlrc_proxy_into("ssl-reqd = false\nssl-reqd\n", &cfg)
	testing.expect(t, !cfg.invalid_ssl_reqd && cfg.has_ssl_reqd && cfg.ssl_reqd, "later bare ssl-reqd clears invalid valued form")
	cfg = {}
	parse_curlrc_proxy_into("no-ftp-ssl-reqd = true\n", &cfg)
	testing.expect(t, cfg.invalid_ssl_reqd, "valued no-ftp-ssl-reqd is invalid too")
	// The former spelling ftp-ssl-reqd (and its negation)
	// behaves exactly like ssl-reqd/no-ssl-reqd, including
	// forwarding USE_SSL=CURLUSESSL_ALL so libcurl refuses
	// an FTP source that will not do TLS before PASS.
	cfg = {}
	parse_curlrc_proxy_into("user = bob:secret\nftp-ssl-reqd\n", &cfg)
	testing.expect(t, cfg.has_ssl_reqd && cfg.ssl_reqd, "ftp-ssl-reqd parsed")
	fake_use_ssl_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg), "accepted ftp-ssl-reqd applies cleanly")
	testing.expect(t, fake_use_ssl_seen, "ftp-ssl-reqd forwards USE_SSL")
	testing.expect_value(t, fake_use_ssl, CURLUSESSL_ALL)
	cfg = {}
	parse_curlrc_proxy_into("ftp-ssl-reqd\nno-ftp-ssl-reqd\n", &cfg)
	testing.expect(t, cfg.has_ssl_reqd && !cfg.ssl_reqd, "no-ftp-ssl-reqd clears the requirement")
	cfg = {}
	parse_curlrc_proxy_into("verbose\n", &cfg)
	testing.expect(t, !cfg.has_ssl_reqd, "no ssl-reqd option means no USE_SSL forwarding")
	// cert-status forwards as SSL_VERIFYSTATUS (232) on the
	// shared apply path: without it a revoked certificate the
	// status check would refuse is accepted. A rejected
	// SSL_VERIFYSTATUS refuses, and no-cert-status forwards
	// the explicit disable, like ssl-reqd.
	testing.expect_value(t, int(option.SSL_VERIFYSTATUS), 232)
	cfg = {}
	parse_curlrc_proxy_into("cert-status\n", &cfg)
	testing.expect(t, cfg.has_cert_status && cfg.cert_status, "cert-status parsed")
	fake_cert_status_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg), "accepted cert-status applies cleanly")
	testing.expect(t, fake_cert_status_seen, "SSL_VERIFYSTATUS forwarded to libcurl handle")
	testing.expect_value(t, fake_cert_status, c.long(1))
	fake_reject_enabled = true
	fake_rejected_option = .SSL_VERIFYSTATUS
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg), "rejected SSL_VERIFYSTATUS must refuse the transfer")
	fake_reject_enabled = false
	cfg = {}
	parse_curlrc_proxy_into("cert-status\nno-cert-status\n", &cfg)
	testing.expect(t, cfg.has_cert_status && !cfg.cert_status, "no-cert-status clears the check")
	fake_cert_status_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg), "cleared cert-status applies cleanly")
	testing.expect(t, fake_cert_status_seen, "SSL_VERIFYSTATUS disable forwarded")
	testing.expect_value(t, fake_cert_status, c.long(0))
	cfg = {}
	parse_curlrc_proxy_into("cert-status = false\n", &cfg)
	testing.expect(t, cfg.invalid_cert_status, "cert-status=false is invalid, not a disable")
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg), "invalid cert-status must refuse the transfer")
	cfg = {}
	parse_curlrc_proxy_into("cert-status = false\nno-cert-status\n", &cfg)
	testing.expect(t, !cfg.invalid_cert_status && cfg.has_cert_status && !cfg.cert_status, "later bare no-cert-status clears invalid valued form")
	cfg = {}
	parse_curlrc_proxy_into("verbose\n", &cfg)
	testing.expect(t, !cfg.has_cert_status, "no cert-status option means no SSL_VERIFYSTATUS forwarding")
	fake_cert_status_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg), "no cert-status applies cleanly")
	testing.expect(t, !fake_cert_status_seen, "SSL_VERIFYSTATUS not forwarded when unconfigured")
	// crlfile forwards as CRLFILE (10169) and, as in the curl
	// tool, also covers the proxy as PROXY_CRLFILE (10260)
	// unless proxy-crlfile is set explicitly. Either list
	// being rejected refuses; empty values clear (forward
	// nothing on a fresh handle, like cacert).
	testing.expect_value(t, int(option.CRLFILE), 10169)
	testing.expect_value(t, int(option.PROXY_CRLFILE), 10260)
	cfg = {}
	parse_curlrc_proxy_into("crlfile = /etc/first-crl.pem\n--crlfile \"/etc/custom crl.pem\"\n", &cfg)
	testing.expect(t, cfg.has_crlfile && cfg.crlfile == "/etc/custom crl.pem", "crlfile parsed, later wins")
	fake_crlfile_seen = false
	fake_proxy_crlfile_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg), "accepted crlfile applies cleanly")
	testing.expect(t, fake_crlfile_seen, "CRLFILE forwarded to libcurl handle")
	testing.expect(t, fake_proxy_crlfile_seen, "crlfile also forwarded as PROXY_CRLFILE")
	fake_reject_enabled = true
	fake_rejected_option = .CRLFILE
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg), "rejected CRLFILE must refuse the transfer")
	fake_rejected_option = .PROXY_CRLFILE
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg), "rejected PROXY_CRLFILE must refuse the transfer")
	fake_reject_enabled = false
	cfg = {}
	parse_curlrc_proxy_into("crlfile = /etc/crl.pem\nproxy-crlfile = /etc/proxy-crl.pem\n", &cfg)
	testing.expect(t, cfg.has_proxy_crlfile && cfg.proxy_crlfile == "/etc/proxy-crl.pem", "proxy-crlfile parsed")
	fake_crlfile_seen = false
	fake_proxy_crlfile_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg), "explicit proxy-crlfile applies cleanly")
	testing.expect(t, fake_crlfile_seen && fake_proxy_crlfile_seen, "both CRL lists forwarded")
	cfg = {}
	parse_curlrc_proxy_into("crlfile = /etc/crl.pem\nproxy-crlfile = \"\"\n", &cfg)
	fake_crlfile_seen = false
	fake_proxy_crlfile_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg), "cleared proxy-crlfile applies cleanly")
	testing.expect(t, fake_crlfile_seen, "origin CRLFILE still forwarded")
	testing.expect(t, !fake_proxy_crlfile_seen, "empty proxy-crlfile clears only the proxy list")
	cfg = {}
	parse_curlrc_proxy_into("crlfile = /etc/crl.pem\ncrlfile = \"\"\n", &cfg)
	fake_crlfile_seen = false
	fake_proxy_crlfile_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg), "cleared crlfile applies cleanly")
	testing.expect(t, !fake_crlfile_seen && !fake_proxy_crlfile_seen, "empty crlfile forwards no CRL list")
	// ciphers/tls13-ciphers/proxy-ciphers/proxy-tls13-ciphers
	// forward as SSL_CIPHER_LIST (10083) / TLS13_CIPHERS
	// (10276) / PROXY_SSL_CIPHER_LIST (10259) /
	// PROXY_TLS13_CIPHERS (10277); any list libcurl rejects
	// refuses rather than negotiating an excluded suite.
	testing.expect_value(t, int(option.SSL_CIPHER_LIST), 10083)
	testing.expect_value(t, int(option.TLS13_CIPHERS), 10276)
	testing.expect_value(t, int(option.PROXY_SSL_CIPHER_LIST), 10259)
	testing.expect_value(t, int(option.PROXY_TLS13_CIPHERS), 10277)
	cfg = {}
	parse_curlrc_proxy_into("ciphers = ECDHE-RSA-AES128-GCM-SHA256\ntls13-ciphers = TLS_AES_128_GCM_SHA256\nproxy-ciphers = ECDHE-ECDSA-AES256-GCM-SHA384\nproxy-tls13-ciphers = TLS_CHACHA20_POLY1305_SHA256\n", &cfg)
	testing.expect(t, cfg.has_ciphers && cfg.ciphers == "ECDHE-RSA-AES128-GCM-SHA256", "ciphers parsed")
	testing.expect(t, cfg.has_tls13_ciphers && cfg.tls13_ciphers == "TLS_AES_128_GCM_SHA256", "tls13-ciphers parsed")
	testing.expect(t, cfg.has_proxy_ciphers && cfg.proxy_ciphers == "ECDHE-ECDSA-AES256-GCM-SHA384", "proxy-ciphers parsed")
	testing.expect(t, cfg.has_proxy_tls13_ciphers && cfg.proxy_tls13_ciphers == "TLS_CHACHA20_POLY1305_SHA256", "proxy-tls13-ciphers parsed")
	fake_ciphers_seen = false
	fake_tls13_ciphers_seen = false
	fake_proxy_ciphers_seen = false
	fake_proxy_tls13_ciphers_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg), "accepted cipher lists apply cleanly")
	testing.expect(t, fake_ciphers_seen && fake_tls13_ciphers_seen && fake_proxy_ciphers_seen && fake_proxy_tls13_ciphers_seen, "all cipher lists forwarded")
	fake_reject_enabled = true
	fake_rejected_option = .SSL_CIPHER_LIST
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg), "rejected SSL_CIPHER_LIST must refuse the transfer")
	fake_rejected_option = .TLS13_CIPHERS
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg), "rejected TLS13_CIPHERS must refuse the transfer")
	fake_rejected_option = .PROXY_SSL_CIPHER_LIST
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg), "rejected PROXY_SSL_CIPHER_LIST must refuse the transfer")
	fake_rejected_option = .PROXY_TLS13_CIPHERS
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg), "rejected PROXY_TLS13_CIPHERS must refuse the transfer")
	fake_reject_enabled = false
	// Empty cipher lists must be forwarded explicitly instead of dropped.
	cfg = {}
	parse_curlrc_proxy_into("ciphers = \"\"\ntls13-ciphers = \"\"\nproxy-ciphers = \"\"\nproxy-tls13-ciphers = \"\"\n", &cfg)
	fake_ciphers_seen = false
	fake_tls13_ciphers_seen = false
	fake_proxy_ciphers_seen = false
	fake_proxy_tls13_ciphers_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg), "empty cipher lists apply cleanly")
	testing.expect(t, fake_ciphers_seen && fake_tls13_ciphers_seen && fake_proxy_ciphers_seen && fake_proxy_tls13_ciphers_seen, "empty cipher lists forwarded")
	// max-redirs forwards verbatim as MAXREDIRS (68) from the
	// shared apply (the only place it is set, so a stricter
	// configured limit is not overwritten by the default cap
	// of 50 on either transfer path); unconfigured keeps 50,
	// 0 refuses redirects, -1 is unlimited, and a configured
	// limit above 50 wins as configured. An unparseable value
	// refuses instead of silently using the default, unless a
	// later valid value replaces it.
	testing.expect_value(t, int(option.MAXREDIRS), 68)
	cfg = {}
	parse_curlrc_proxy_into("verbose\n", &cfg)
	fake_maxredirs_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg), "unconfigured max-redirs applies cleanly")
	testing.expect(t, fake_maxredirs_seen, "MAXREDIRS forwarded to libcurl handle")
	testing.expect_value(t, fake_maxredirs, c.long(50))
	cfg = {}
	parse_curlrc_proxy_into("max-redirs = 3\n", &cfg)
	testing.expect(t, cfg.has_max_redirs && cfg.max_redirs == 3, "max-redirs parsed")
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg), "stricter max-redirs applies cleanly")
	testing.expect_value(t, fake_maxredirs, c.long(3))
	cfg = {}
	parse_curlrc_proxy_into("--max-redirs 0\n", &cfg)
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg), "max-redirs 0 applies cleanly")
	testing.expect_value(t, fake_maxredirs, c.long(0))
	cfg = {}
	parse_curlrc_proxy_into("max-redirs: -1\n", &cfg)
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg), "max-redirs -1 applies cleanly")
	testing.expect_value(t, fake_maxredirs, c.long(-1))
	cfg = {}
	parse_curlrc_proxy_into("max-redirs = 100\n", &cfg)
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg), "max-redirs above default applies cleanly")
	testing.expect_value(t, fake_maxredirs, c.long(100))
	fake_reject_enabled = true
	fake_rejected_option = .MAXREDIRS
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg), "rejected MAXREDIRS must refuse the transfer")
	fake_reject_enabled = false
	cfg = {}
	parse_curlrc_proxy_into("max-redirs = abc\n", &cfg)
	testing.expect(t, cfg.invalid_max_redirs, "unparseable max-redirs flagged")
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg), "unparseable max-redirs must refuse the transfer")
	cfg = {}
	parse_curlrc_proxy_into("max-redirs = -5\n", &cfg)
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg), "max-redirs below -1 must refuse the transfer")
	cfg = {}
	parse_curlrc_proxy_into("max-redirs\n", &cfg)
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg), "max-redirs without a value must refuse the transfer")
	cfg = {}
	parse_curlrc_proxy_into("max-redirs = 3\nmax-redirs = abc\n", &cfg)
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg), "later unparseable max-redirs must refuse the transfer")
	cfg = {}
	parse_curlrc_proxy_into("max-redirs = abc\nmax-redirs = 5\n", &cfg)
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg), "later valid max-redirs replaces the invalid one")
	testing.expect_value(t, fake_maxredirs, c.long(5))
	// SSH sources verify the host key before authentication:
	// a configured knownhosts/hostpub pin forwards checked on
	// an sftp/scp URL, an explicitly cleared knownhosts with
	// no pin refuses instead of authenticating unchecked, and
	// none of it is set for an HTTPS transfer (a libcurl
	// without SSH must not break ordinary downloads).
	testing.expect_value(t, int(option.SSH_KNOWNHOSTS), 10183)
	testing.expect_value(t, int(option.SSH_HOST_PUBLIC_KEY_MD5), 10162)
	testing.expect_value(t, int(option.SSH_HOST_PUBLIC_KEY_SHA256), 10311)
	testing.expect(t, curlrc_url_is_ssh("sftp://example.com/app.tar.gz", ""), "sftp URL is an SSH source")
	testing.expect(t, curlrc_url_is_ssh("SCP://example.com/app.tar.gz", ""), "scp scheme is case-insensitive")
	testing.expect(t, !curlrc_url_is_ssh("https://example.com/app.tar.gz", "sftp"), "explicit scheme wins over proto-default")
	testing.expect(t, curlrc_url_is_ssh("example.com/app.tar.gz", "sftp"), "scheme-less URL takes proto-default")
	testing.expect(t, !curlrc_url_is_ssh("example.com/app.tar.gz", ""), "scheme-less URL without proto-default is not SSH")
	testing.expect(t, curlrc_url_is_ssh("source.example:22/pkg.tar.gz", "sftp"), "scheme-less host:port URL takes proto-default sftp")
	testing.expect(t, !curlrc_url_is_ssh("source.example:443/pkg.tar.gz", "https"), "scheme-less host:port URL takes proto-default https")
	testing.expect_value(t, ssh_default_known_hosts("/home/tester"), "/home/tester/.ssh/known_hosts")
	testing.expect_value(t, ssh_default_known_hosts(""), "")
	// With HOME unset the passwd entry supplies the home
	// directory; a set HOME always wins.
	testing.expect_value(t, ssh_home_dir_from("/home/env", "/home/passwd"), "/home/env")
	testing.expect_value(t, ssh_home_dir_from("", "/home/passwd"), "/home/passwd")
	testing.expect_value(t, ssh_home_dir_from("", ""), "")
	// A symlinked known-hosts file (dotfiles-managed ~/.ssh)
	// counts as the regular file it points at; a directory or
	// a missing path does not.
	kh_dir, kh_derr := os.make_directory_temp("", "ubrew-known-hosts-*", context.allocator)
	testing.expect(t, kh_derr == nil, "make known-hosts temp dir")
	if kh_derr == nil {
		defer {
			_ = os.remove_all(kh_dir)
			delete(kh_dir)
		}
		target := fmt.tprintf("%s/known_hosts.real", kh_dir)
		link := fmt.tprintf("%s/known_hosts", kh_dir)
		// Setup failures must fail the test, not silently skip
		// the symlink-acceptance assertions.
		testing.expect(t, os.write_entire_file_from_string(target, "example.com ssh-ed25519 AAAA\n") == nil, "seed known_hosts target")
		testing.expect(t, os.symlink(target, link) == nil, "seed known_hosts symlink")
		testing.expect(t, ssh_known_hosts_is_file(link), "symlinked known_hosts accepted")
		testing.expect(t, ssh_known_hosts_is_file(target), "regular known_hosts accepted")
		testing.expect(t, !ssh_known_hosts_is_file(kh_dir), "directory is not a known-hosts file")
		testing.expect(t, !ssh_known_hosts_is_file(fmt.tprintf("%s/missing", kh_dir)), "missing known_hosts rejected")
	}
	cfg = {}
	parse_curlrc_proxy_into("user = bob:secret\nknownhosts = /tmp/known_hosts\nhostpubsha256 = AAAA\n", &cfg)
	testing.expect(t, cfg.has_known_hosts && cfg.known_hosts == "/tmp/known_hosts", "knownhosts parsed")
	testing.expect(t, cfg.has_host_pub_sha256 && cfg.host_pub_sha256 == "AAAA", "hostpubsha256 parsed")
	fake_ssh_known_hosts_seen = false
	fake_ssh_host_pub_md5_seen = false
	fake_ssh_host_pub_sha256_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg, "sftp://example.com/app.tar.gz"), "verified sftp source applies")
	testing.expect(t, fake_ssh_known_hosts_seen, "SSH_KNOWNHOSTS forwarded for sftp")
	testing.expect_value(t, string(fake_ssh_known_hosts_value[:fake_ssh_known_hosts_value_len]), "/tmp/known_hosts")
	testing.expect(t, fake_ssh_host_pub_sha256_seen, "SHA-256 host-key pin forwarded for sftp")
	testing.expect_value(t, string(fake_ssh_host_pub_sha256_value[:fake_ssh_host_pub_sha256_value_len]), "AAAA")
	testing.expect(t, !fake_ssh_host_pub_md5_seen, "MD5 pin not set when only SHA-256 configured")
	fake_ssh_known_hosts_seen = false
	fake_ssh_host_pub_md5_seen = false
	fake_ssh_host_pub_sha256_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg, "https://example.com/app.tar.gz"), "https source applies")
	testing.expect(t, !fake_ssh_known_hosts_seen && !fake_ssh_host_pub_md5_seen && !fake_ssh_host_pub_sha256_seen, "no SSH options set for https")
	fake_reject_enabled = true
	fake_rejected_option = .SSH_KNOWNHOSTS
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg, "scp://example.com/app.tar.gz"), "rejected SSH_KNOWNHOSTS must refuse the transfer")
	fake_reject_enabled = false
	// Cleared knownhosts and no pin: refuse the SSH source
	// rather than send credentials to an unverified host.
	cfg = {}
	parse_curlrc_proxy_into("user = bob:secret\nknownhosts = \"\"\n", &cfg)
	testing.expect(t, cfg.has_known_hosts && len(cfg.known_hosts) == 0, "empty knownhosts clears the file")
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg, "sftp://example.com/app.tar.gz"), "unverified sftp source refused")
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg, "https://example.com/app.tar.gz"), "https source unaffected by cleared knownhosts")
	// A pin alone is a verification source.
	cfg = {}
	parse_curlrc_proxy_into("knownhosts = \"\"\nhostpubmd5 = 0123456789abcdef0123456789abcdef\n", &cfg)
	fake_ssh_host_pub_md5_seen = false
	fake_ssh_host_pub_sha256_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg, "sftp://example.com/app.tar.gz"), "pinned sftp source applies without known-hosts")
	testing.expect(t, fake_ssh_host_pub_md5_seen, "MD5 host-key pin forwarded")
	testing.expect_value(t, string(fake_ssh_host_pub_md5_value[:fake_ssh_host_pub_md5_value_len]), "0123456789abcdef0123456789abcdef")
	testing.expect(t, !fake_ssh_host_pub_sha256_seen, "SHA-256 pin not set when only MD5 configured")
	// proto-redir reaching SSH only demands host-key config when
	// the transfer can actually redirect there: a file-only
	// initial protocol cannot, even with proto-redir = all and
	// no known-hosts/pin; an https initial protocol still can.
	cfg = {}
	parse_curlrc_proxy_into("proto = \"=file\"\nproto-redir = all\nknownhosts = \"\"\n", &cfg)
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg, "file:///tmp/pkg.tar.gz"), "file-only transfer needs no SSH config despite proto-redir all")
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg, "https://example.com/pkg.tar.gz"), "proto=file cannot start https, so no SSH redirect is reachable")
	cfg = {}
	parse_curlrc_proxy_into("proto-redir = all\nknownhosts = \"\"\n", &cfg)
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg, "https://example.com/pkg.tar.gz"), "https redirectable to SSH still requires verification")
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg, "file:///tmp/pkg.tar.gz"), "file URL cannot redirect to SSH")
}

@(test)
test_apply_curlrc_config_anyauth_mask_and_tls_version :: proc(t: ^testing.T) {
	sync.mutex_lock(&fake_setopt_mutex)
	defer sync.mutex_unlock(&fake_setopt_mutex)
	api := Curl_API{easy_setopt = fake_easy_setopt}
	fake_reject_enabled = false
	// CURLAUTH_ANY excludes DIGEST_IE (bit 4) and HTTPSIG
	// (bit 8, libcurl 8.22+) in curl.h:
	// (~((1 << 4) | (1 << 8))) & 0xffffffff, asserted as an
	// independent numeric literal so redefining the constant
	// cannot make this pass vacuously. anyauth/proxy-anyauth
	// must forward exactly that mask, not all 32 bits.
	testing.expect_value(t, CURLAUTH_ANY, c.long(4294967023))
	testing.expect(t, CURLAUTH_ANY & c.long(1 << 4) == 0, "DIGEST_IE bit clear in CURLAUTH_ANY")
	testing.expect(t, CURLAUTH_ANY & c.long(1 << 8) == 0, "HTTPSIG bit clear in CURLAUTH_ANY")
	cfg: Curlrc_Proxy
	parse_curlrc_proxy_into("anyauth\nproxy-anyauth\n", &cfg)
	fake_http_auth_seen = false
	fake_proxy_auth_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg), "anyauth config applies cleanly")
	testing.expect(t, fake_http_auth_seen, "HTTPAUTH forwarded to libcurl handle")
	testing.expect_value(t, fake_http_auth, c.long(4294967023))
	testing.expect(t, fake_proxy_auth_seen, "PROXYAUTH forwarded to libcurl handle")
	testing.expect_value(t, fake_proxy_auth, c.long(4294967023))
	// Excluding BASIC from anyauth keeps DIGEST_IE/HTTPSIG excluded.
	cfg = {}
	parse_curlrc_proxy_into("anyauth\nno-basic\n", &cfg)
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg), "anyauth/no-basic applies cleanly")
	testing.expect_value(t, fake_http_auth, c.long(4294967022))
	// TLS floor spellings forward as SSLVERSION (32) with the
	// CURL_SSLVERSION_* values, asserted numerically: tlsv1/-1
	// is 1, tlsv1.0..1.3 are 4..7. Long names are
	// case-insensitive in the curl tool, and a trailing
	// `= false` does not clear a presence-only floor.
	testing.expect_value(t, int(option.SSLVERSION), 32)
	testing.expect_value(t, int(option.PROXY_SSLVERSION), 250)
	floors := []struct {
		config:   string,
		expected: c.long,
	}{
		{"tlsv1\n", 1},
		{"-1\n", 1},
		{"--tlsv1.0\n", 4},
		{"tlsv1.1\n", 5},
		{"tlsv1.2\n", 6},
		{"TLSV1.3\n", 7},
		{"tlsv1.2 = false\n", 6},
		{"tlsv1.3\ntlsv1.2\n", 6}, // later floor wins
	}
	for floor in floors {
		cfg = {}
		parse_curlrc_proxy_into(floor.config, &cfg)
		testing.expect(t, cfg.has_ssl_version, "TLS floor parsed")
		fake_ssl_version_seen = false
		testing.expect(t, apply_curlrc_config(&api, nil, &cfg), "TLS floor applies cleanly")
		testing.expect(t, fake_ssl_version_seen, "SSLVERSION forwarded to libcurl handle")
		testing.expect_value(t, fake_ssl_version, floor.expected)
	}
	// tls-max encodes the ceiling << 16 (default is 1 << 16,
	// not 0) and composes with the floor in either order;
	// a later floor/ceiling replaces only its own half.
	ceilings := []struct {
		config:   string,
		expected: c.long,
	}{
		{"tls-max = 1.0\n", 262144},
		{"tls-max = 1.1\n", 327680},
		{"tls-max = 1.2\n", 393216},
		{"tls-max = 1.3\n", 458752},
		{"tls-max = default\n", 65536},
		{"tlsv1.2\ntls-max = 1.3\n", 458758},
		{"tls-max = 1.3\ntlsv1.2\n", 458758},
		{"tlsv1.2\ntls-max = default\n", 65542},
		{"tlsv1.3\ntls-max = 1.2\ntlsv1.0\n", 393220},
		{"tls-max = 1.3\ntlsv1.2\ntls-max = 1.2\n", 393222},
	}
	for ceiling in ceilings {
		cfg = {}
		parse_curlrc_proxy_into(ceiling.config, &cfg)
		testing.expect(t, cfg.has_ssl_version && !cfg.invalid_ssl_version, "tls-max parsed")
		fake_ssl_version_seen = false
		testing.expect(t, apply_curlrc_config(&api, nil, &cfg), "tls-max applies cleanly")
		testing.expect(t, fake_ssl_version_seen, "SSLVERSION ceiling forwarded to libcurl handle")
		testing.expect_value(t, fake_ssl_version, ceiling.expected)
	}
	// An untranslatable tls-max refuses the transfer (before
	// touching the handle) instead of negotiating unbounded,
	// unless a later valid tls-max replaces it.
	invalids := []string{"tls-max = foo\n", "tls-max = 1\n", "tls-max = 1.4\n", "tls-max\n", "tls-max = DEFAULT\n", "tls-max = 1.3\ntls-max = foo\n"}
	for invalid in invalids {
		cfg = {}
		parse_curlrc_proxy_into(invalid, &cfg)
		testing.expect(t, cfg.invalid_ssl_version, "untranslatable tls-max flagged")
		fake_ssl_version_seen = false
		testing.expect(t, !apply_curlrc_config(&api, nil, &cfg), "untranslatable tls-max must refuse the transfer")
		testing.expect(t, !fake_ssl_version_seen, "SSLVERSION not forwarded for invalid tls-max")
	}
	cfg = {}
	parse_curlrc_proxy_into("tls-max = foo\ntls-max = 1.3\n", &cfg)
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg), "later valid tls-max replaces the invalid one")
	testing.expect_value(t, fake_ssl_version, c.long(458752))
	// A rejected SSLVERSION refuses rather than negotiating
	// below the configured floor.
	cfg = {}
	parse_curlrc_proxy_into("tlsv1.3\n", &cfg)
	fake_reject_enabled = true
	fake_rejected_option = .SSLVERSION
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg), "rejected SSLVERSION must refuse the transfer")
	fake_reject_enabled = false
	// proxy-tlsv1 forwards separately as PROXY_SSLVERSION,
	// without setting the origin floor, and likewise refuses
	// when rejected.
	cfg = {}
	parse_curlrc_proxy_into("proxy-tlsv1\n", &cfg)
	testing.expect(t, cfg.has_proxy_ssl_version && !cfg.has_ssl_version, "proxy-tlsv1 parsed separately")
	fake_proxy_ssl_version_seen = false
	fake_ssl_version_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg), "proxy-tlsv1 applies cleanly")
	testing.expect(t, fake_proxy_ssl_version_seen, "PROXY_SSLVERSION forwarded to libcurl handle")
	testing.expect_value(t, fake_proxy_ssl_version, c.long(1))
	testing.expect(t, !fake_ssl_version_seen, "proxy-tlsv1 does not set origin SSLVERSION")
	fake_reject_enabled = true
	fake_rejected_option = .PROXY_SSLVERSION
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg), "rejected PROXY_SSLVERSION must refuse the transfer")
	fake_reject_enabled = false
	// Unconfigured means nothing forwarded; `sslversion` is
	// not a curlrc option and sslv2/sslv3 are ignored by the
	// modern curl tool, so neither sets a floor here.
	cfg = {}
	parse_curlrc_proxy_into("verbose\nsslversion = 6\nsslv3\n-3\n", &cfg)
	testing.expect(t, !cfg.has_ssl_version && !cfg.has_proxy_ssl_version, "no TLS floor means nothing forwarded")
	fake_ssl_version_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg), "no TLS floor applies cleanly")
	testing.expect(t, !fake_ssl_version_seen, "SSLVERSION not forwarded when unconfigured")
}

@(test)
test_apply_curlrc_config_proxy_cert_and_hsts :: proc(t: ^testing.T) {
	sync.mutex_lock(&fake_setopt_mutex)
	defer sync.mutex_unlock(&fake_setopt_mutex)
	api := Curl_API{easy_setopt = fake_easy_setopt}
	// HTTPS-proxy client certificate settings parse separately
	// from the origin cert/key and forward as the
	// CURLOPT_PROXY_SSL* family (10254-10258); proxy-cert
	// file:password splits into the proxy key password, a later
	// proxy-pass wins, and a bare later proxy-cert keeps it.
	testing.expect_value(t, int(option.PROXY_SSLCERT), 10254)
	testing.expect_value(t, int(option.PROXY_SSLCERTTYPE), 10255)
	testing.expect_value(t, int(option.PROXY_SSLKEY), 10256)
	testing.expect_value(t, int(option.PROXY_SSLKEYTYPE), 10257)
	testing.expect_value(t, int(option.PROXY_KEYPASSWD), 10258)
	cfg: Curlrc_Proxy
	parse_curlrc_proxy_into(
		"cert = /etc/origin.pem\n" +
		"proxy-cert = /etc/proxy.pem:first\n" +
		"proxy-cert-type = PEM\n" +
		"proxy-key = \"/etc/proxy key.pem\"\n" +
		"proxy-key-type = DER\n" +
		"proxy-pass = second\n",
		&cfg,
	)
	testing.expect(t, cfg.has_proxy_cert && cfg.proxy_cert == "/etc/proxy.pem", "proxy-cert parsed without password")
	testing.expect(t, cfg.has_proxy_key_passwd && cfg.proxy_key_passwd == "second", "later proxy-pass wins")
	testing.expect(t, cfg.has_proxy_cert_type && cfg.proxy_cert_type == "PEM", "proxy-cert-type parsed")
	testing.expect(t, cfg.has_proxy_key && cfg.proxy_key == "/etc/proxy key.pem", "proxy-key parsed")
	testing.expect(t, cfg.has_proxy_key_type && cfg.proxy_key_type == "DER", "proxy-key-type parsed")
	testing.expect(t, cfg.has_cert && cfg.cert == "/etc/origin.pem" && !cfg.has_key_passwd, "origin cert stays separate from proxy cert")
	fake_reject_enabled = false
	fake_proxy_cert_seen = false
	fake_proxy_key_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg, "https://example.com/app.tar.gz"), "proxy cert config applies")
	testing.expect(t, fake_proxy_cert_seen, "PROXY_SSLCERT forwarded to libcurl handle")
	testing.expect(t, fake_proxy_key_seen, "PROXY_SSLKEY forwarded to libcurl handle")
	fake_reject_enabled = true
	fake_rejected_option = .PROXY_SSLCERT
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg, "https://example.com/app.tar.gz"), "rejected PROXY_SSLCERT must refuse the transfer")
	fake_reject_enabled = false
	cfg = {}
	parse_curlrc_proxy_into("verbose\n", &cfg)
	testing.expect(t, !cfg.has_proxy_cert && !cfg.has_proxy_key && !cfg.has_proxy_key_passwd, "no proxy-cert options means nothing forwarded")

	// Explicit HSTS cache forwards as HSTS_CTRL=CURLHSTS_ENABLE
	// (299/1) plus HSTS=<cache> (10300) on the shared apply
	// path both download paths use, so a matching unexpired
	// entry upgrades the HTTP URL before the forwarded origin
	// credentials are sent. Rejection refuses rather than
	// sending them over plaintext.
	testing.expect_value(t, int(option.HSTS_CTRL), 299)
	testing.expect_value(t, int(option.HSTS), 10300)
	cfg = {}
	parse_curlrc_proxy_into("user = bob:secret\nhsts = /etc/curl/hsts-cache\n", &cfg)
	testing.expect(t, cfg.has_hsts && cfg.hsts == "/etc/curl/hsts-cache", "hsts cache parsed")
	fake_hsts_seen = false
	fake_hsts_ctrl_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg, "http://example.com/app.tar.gz"), "hsts config applies")
	testing.expect(t, fake_hsts_ctrl_seen, "HSTS_CTRL forwarded to libcurl handle")
	testing.expect_value(t, fake_hsts_ctrl, CURLHSTS_ENABLE)
	testing.expect(t, fake_hsts_seen, "HSTS cache forwarded to libcurl handle")
	testing.expect_value(t, string(fake_hsts_value[:fake_hsts_value_len]), "/etc/curl/hsts-cache")
	fake_reject_enabled = true
	fake_rejected_option = .HSTS
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg, "http://example.com/app.tar.gz"), "rejected HSTS must refuse credential-bearing HTTP")
	fake_rejected_option = .HSTS_CTRL
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg, "http://example.com/app.tar.gz"), "rejected HSTS_CTRL must refuse credential-bearing HTTP")
	fake_reject_enabled = false
	// `hsts = ""` is in-memory HSTS, not a clear: enablement
	// forwards with the empty filename.
	cfg = {}
	parse_curlrc_proxy_into("hsts = \"\"\n", &cfg)
	testing.expect(t, cfg.has_hsts && cfg.hsts == "", "empty hsts enables in-memory HSTS")
	fake_hsts_seen = false
	fake_hsts_ctrl_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg, "http://example.com/app.tar.gz"), "in-memory hsts applies")
	testing.expect(t, fake_hsts_ctrl_seen, "in-memory HSTS_CTRL forwarded")
	testing.expect(t, fake_hsts_seen, "empty HSTS filename forwarded")
	testing.expect_value(t, fake_hsts_value_len, 0)
	fake_reject_enabled = true
	fake_rejected_option = .HSTS
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg, "http://example.com/app.tar.gz"), "rejected empty HSTS must refuse")
	fake_reject_enabled = false
	cfg = {}
	parse_curlrc_proxy_into("hsts = /etc/curl/hsts-cache\nno-hsts\n", &cfg)
	testing.expect(t, !cfg.has_hsts, "no-hsts disables HSTS")
	fake_hsts_seen = false
	fake_hsts_ctrl_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg, "http://example.com/app.tar.gz"), "cleared hsts applies cleanly")
	testing.expect(t, !fake_hsts_seen && !fake_hsts_ctrl_seen, "no-hsts forwards neither cache nor control")
	cfg = {}
	parse_curlrc_proxy_into("verbose\n", &cfg)
	testing.expect(t, !cfg.has_hsts, "no hsts option means no HSTS forwarding")
}

@(test)
test_apply_curlrc_config_proto_default :: proc(t: ^testing.T) {
	sync.mutex_lock(&fake_setopt_mutex)
	defer sync.mutex_unlock(&fake_setopt_mutex)
	api := Curl_API{easy_setopt = fake_easy_setopt}
	// `proto-default = https` must reach the handle as
	// CURLOPT_DEFAULT_PROTOCOL (10238) on the shared apply path
	// both download paths use: without it libcurl guesses HTTP
	// for a scheme-less source and sends the forwarded USERPWD
	// in cleartext, where the curl tool used HTTPS. The fake
	// captures the forwarded value; libcurl resolving a
	// scheme-less URL under it to https (not http) is its
	// documented DEFAULT_PROTOCOL behaviour.
	testing.expect_value(t, int(option.DEFAULT_PROTOCOL), 10238)
	cfg: Curlrc_Proxy
	parse_curlrc_proxy_into("user = bob:secret\nproto-default = https\n", &cfg)
	testing.expect(t, cfg.has_user && cfg.user == "bob:secret", "user parsed")
	testing.expect(t, cfg.has_proto_default && cfg.proto_default == "https", "proto-default parsed")
	fake_reject_enabled = false
	fake_default_protocol_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg, "example.com/app.tar.gz"), "proto-default config applies to scheme-less URL")
	testing.expect(t, fake_default_protocol_seen, "DEFAULT_PROTOCOL forwarded to libcurl handle")
	testing.expect_value(t, string(fake_default_protocol_value[:fake_default_protocol_value_len]), "https")
	// Rejection refuses rather than guessing HTTP with the
	// forwarded credentials.
	fake_reject_enabled = true
	fake_rejected_option = .DEFAULT_PROTOCOL
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg, "example.com/app.tar.gz"), "rejected DEFAULT_PROTOCOL must refuse the transfer")
	fake_reject_enabled = false
	// Later option wins, as in the curl tool.
	cfg = {}
	parse_curlrc_proxy_into("proto-default = https\nproto-default = ftp\n", &cfg)
	fake_default_protocol_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg, "example.com/app.tar.gz"), "later proto-default applies")
	testing.expect_value(t, string(fake_default_protocol_value[:fake_default_protocol_value_len]), "ftp")
	// An explicitly empty value forwards verbatim (the curl
	// tool does the same): libcurl then refuses a scheme-less
	// URL instead of guessing HTTP, where forwarding nothing
	// would restore that guess.
	cfg = {}
	parse_curlrc_proxy_into("proto-default = https\nproto-default = \"\"\n", &cfg)
	testing.expect(t, cfg.has_proto_default && cfg.proto_default == "", "empty proto-default parsed")
	fake_default_protocol_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg, "example.com/app.tar.gz"), "empty proto-default applies")
	testing.expect(t, fake_default_protocol_seen, "empty DEFAULT_PROTOCOL forwarded, not dropped")
	testing.expect_value(t, fake_default_protocol_value_len, 0)
	// A bare or `=`-blank proto-default sets nothing in the
	// curl tool and does not clear an earlier value (unlike
	// the quoted empty value above, which forwards verbatim).
	cfg = {}
	parse_curlrc_proxy_into("proto-default\n", &cfg)
	testing.expect(t, !cfg.has_proto_default, "bare proto-default sets nothing")
	cfg = {}
	parse_curlrc_proxy_into("proto-default = https\nproto-default\nproto-default =\n", &cfg)
	testing.expect(t, cfg.has_proto_default && cfg.proto_default == "https", "later bare proto-default keeps earlier value")
	cfg = {}
	parse_curlrc_proxy_into("verbose\n", &cfg)
	testing.expect(t, !cfg.has_proto_default, "no proto-default option means no DEFAULT_PROTOCOL forwarding")
	fake_default_protocol_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg, "example.com/app.tar.gz"), "unconfigured proto-default applies cleanly")
	testing.expect(t, !fake_default_protocol_seen, "no DEFAULT_PROTOCOL forwarded when unconfigured")
}

@(test)
test_apply_curlrc_config_protocol_mask_fallback :: proc(t: ^testing.T) {
	sync.mutex_lock(&fake_setopt_mutex)
	defer sync.mutex_unlock(&fake_setopt_mutex)
	// PROTOCOLS_STR/REDIR_PROTOCOLS_STR (10318/10319) need
	// libcurl 7.85; older libcurl.so.4 (Ubuntu 22.04's 7.81)
	// rejects them, so the same restriction must reach the
	// legacy mask options PROTOCOLS/REDIR_PROTOCOLS (181/182)
	// instead of refusing every transfer. apply_curlrc_config
	// is the shared path for single (configure_common) and
	// parallel (spawn_slot) transfers.
	testing.expect_value(t, int(option.PROTOCOLS), 181)
	testing.expect_value(t, int(option.REDIR_PROTOCOLS), 182)
	api := Curl_API{easy_setopt = fake_easy_setopt}
	cfg: Curlrc_Proxy
	parse_curlrc_proxy_into("proto = \"=https\"\nproto-redir = \"-http\"\n", &cfg)
	fake_reject_enabled = false
	fake_reject_protocol_str = true
	fake_protocols_mask_seen = false
	fake_redir_protocols_mask_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg), "pre-7.85 libcurl accepts mask fallback")
	testing.expect(t, fake_protocols_mask_seen, "PROTOCOLS mask forwarded")
	testing.expect_value(t, fake_protocols_mask, c.long(1 << 1)) // https only
	testing.expect(t, fake_redir_protocols_mask_seen, "REDIR_PROTOCOLS mask forwarded")
	// ftp | ftps | https, http dropped from redirect defaults.
	testing.expect_value(t, fake_redir_protocols_mask, c.long((1 << 2) | (1 << 3) | (1 << 1)))
	// The full default set maps too (proto = -http keeps every
	// other protocol, including ones outside the fetch subset):
	// the mask must not silently narrow the configured set.
	cfg = {}
	parse_curlrc_proxy_into("proto = \"-http\"\n", &cfg)
	fake_protocols_mask_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg), "full-set mask fallback applies")
	if mask, ok := curlrc_protocol_mask(cfg.proto); true {
		testing.expect(t, ok, "expanded default set is representable")
		testing.expect_value(t, fake_protocols_mask, mask)
		testing.expect(t, mask & (1 << 0) == 0, "http bit clear")
		testing.expect(t, mask & (1 << 5) != 0, "sftp bit kept")
		testing.expect(t, mask & (1 << 29) != 0, "gophers bit kept")
	}
	// Empty and unrepresentable sets refuse rather than weaken:
	// no mask is forwarded for them.
	cfg = {}
	parse_curlrc_proxy_into("proto = \"-all\"\n", &cfg)
	fake_protocols_mask_seen = false
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg), "empty allowed set refuses")
	testing.expect(t, !fake_protocols_mask_seen, "no mask forwarded for empty set")
	cfg = {proto = "ipfs", has_proto = true}
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg), "unrepresentable protocol refuses")
	testing.expect(t, !fake_protocols_mask_seen, "no mask forwarded for unrepresentable set")
	if _, ok := curlrc_protocol_mask(""); true {
		testing.expect(t, !ok, "empty list has no mask")
	}
	if _, ok := curlrc_protocol_mask("https,ipfs"); true {
		testing.expect(t, !ok, "unknown name has no mask")
	}
	// Modern libcurl: _STR accepted, no mask fallback needed.
	cfg = {}
	parse_curlrc_proxy_into("proto = \"=https\"\nproto-redir = \"=https\"\n", &cfg)
	fake_reject_protocol_str = false
	fake_protocols_mask_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg), "modern libcurl accepts _STR")
	testing.expect(t, !fake_protocols_mask_seen, "no mask fallback when _STR works")
	// Loopback fixture isolation (the test process sets
	// curlrc_ensure_loopback_bypass at startup): an https-only
	// .curlrc must not disable the http://127.0.0.1 fixtures,
	// while the same config still restricts a non-loopback URL
	// to https only. The mask fallback makes the forwarded set
	// observable.
	fake_reject_protocol_str = true
	fake_protocols_mask_seen = false
	fake_redir_protocols_mask_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg, "http://127.0.0.1:8123/listing.json"), "loopback fixture applies")
	testing.expect_value(t, fake_protocols_mask, c.long((1 << 0) | (1 << 1))) // http | https
	testing.expect_value(t, fake_redir_protocols_mask, c.long((1 << 0) | (1 << 1)))
	fake_protocols_mask_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg, "https://example.com/listing.json"), "live URL applies")
	testing.expect_value(t, fake_protocols_mask, c.long(1 << 1)) // https only, restriction intact
	testing.expect(t, cfg.proto == "https", "loopback adjustment does not mutate shared config")
	fake_reject_protocol_str = false
	// Loopback fixtures bypass the proxy, so .curlrc
	// proxy-headers are not forwarded for them: forwarding
	// populated the process-global proxy-header cache from a
	// fixture test, leaving the entry allocated past its end.
	cfg = {}
	parse_curlrc_proxy_into("proxy-header = \"X-Proxy-Auth: token\"\n", &cfg)
	testing.expect(t, len(cfg.proxy_headers) == 1, "proxy-header parsed for loopback check")
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg, "http://127.0.0.1:8123/listing.json"), "loopback proxy-header config applies")
	testing.expect(t, cfg.borrowed_proxy_list == nil, "loopback fixture borrows no proxy-header list")
}

@(test)
test_curlrc_origin_headers_and_netrc :: proc(t: ^testing.T) {
	sync.mutex_lock(&fake_setopt_mutex)
	defer sync.mutex_unlock(&fake_setopt_mutex)
	// Origin headers configured in .curlrc merge ahead of the
	// caller-supplied headers on both transfer paths; dropping
	// them breaks authenticated endpoints the curl tool reached.
	testing.expect_value(t, int(option.NETRC), 51)
	testing.expect_value(t, int(option.NETRC_FILE), 10118)
	cfg: Curlrc_Proxy
	parse_curlrc_proxy_into(
		"header = \"Authorization: Bearer token\"\n" +
		"-H \"X-Custom: value\"\n" +
		"proxy-header = \"X-Proxy-Auth: token\"\n",
		&cfg,
	)
	testing.expect_value(t, len(cfg.headers), 2)
	testing.expect_value(t, cfg.headers[0], "Authorization: Bearer token")
	testing.expect_value(t, cfg.headers[1], "X-Custom: value")
	merged := merge_curlrc_headers(cfg.headers[:], []string{"Accept: application/json"})
	testing.expect_value(t, len(merged), 3)
	testing.expect_value(t, merged[0], "Authorization: Bearer token")
	testing.expect_value(t, merged[2], "Accept: application/json")
	// Netrc mode and file forward to libcurl, required vs
	// optional preserved; a netrc-file alone implies required.
	api := Curl_API{easy_setopt = fake_easy_setopt}
	fake_reject_enabled = false
	cfg = {}
	parse_curlrc_proxy_into("netrc-optional\nnetrc-file = /etc/custom.netrc\n", &cfg)
	testing.expect(t, cfg.has_netrc && cfg.netrc == CURL_NETRC_OPTIONAL, "netrc-optional parsed")
	testing.expect(t, cfg.has_netrc_file && cfg.netrc_file == "/etc/custom.netrc", "netrc-file parsed")
	fake_netrc_seen = false
	fake_netrc_value = -1
	fake_netrc_file_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg), "netrc config applies")
	testing.expect(t, fake_netrc_seen && fake_netrc_file_seen, "netrc mode and file forwarded")
	testing.expect_value(t, fake_netrc_value, CURL_NETRC_OPTIONAL)
	// netrc-optional keeps precedence even when netrc follows it.
	cfg = {}
	parse_curlrc_proxy_into("netrc-optional\nnetrc\n", &cfg)
	fake_netrc_seen = false
	fake_netrc_value = -1
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg), "netrc-optional then netrc applies")
	testing.expect(t, fake_netrc_seen, "netrc forwarded")
	testing.expect_value(t, fake_netrc_value, CURL_NETRC_OPTIONAL)
	// capath falls back to PROXY_CAPATH when proxy-capath is absent.
	cfg = {}
	parse_curlrc_proxy_into("capath = /etc/origin-certs\n", &cfg)
	fake_proxy_capath_seen = false
	fake_proxy_capath_value_len = 0
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg), "capath fallback applies")
	testing.expect(t, fake_proxy_capath_seen, "PROXY_CAPATH forwarded from capath fallback")
	testing.expect_value(t, string(fake_proxy_capath_value[:fake_proxy_capath_value_len]), "/etc/origin-certs")
	cfg = {}
	parse_curlrc_proxy_into("netrc-file = /etc/custom.netrc\n", &cfg)
	fake_netrc_seen = false
	fake_netrc_value = -1
	fake_netrc_file_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg), "netrc-file config applies")
	testing.expect(t, fake_netrc_seen && fake_netrc_file_seen, "netrc-file alone forwards mode and file")
	testing.expect_value(t, fake_netrc_value, CURL_NETRC_REQUIRED)
	cfg = {}
	parse_curlrc_proxy_into("-n\n", &cfg)
	testing.expect(t, cfg.has_netrc && cfg.netrc == CURL_NETRC_REQUIRED, "-n parses as required netrc")
	cfg = {}
	parse_curlrc_proxy_into("verbose\n", &cfg)
	testing.expect(t, !cfg.has_netrc && !cfg.has_netrc_file && len(cfg.headers) == 0, "no header/netrc options means nothing forwarded")
}

@(test)
test_curlrc_candidates_order :: proc(t: ^testing.T) {
	// Curl's search order: CURL_HOME first, then the XDG file before
	// $HOME/.curlrc when both exist.
	candidates := curlrc_candidates("/curlhome", "/xdg", "/home")
	testing.expect_value(t, len(candidates), 3)
	testing.expect_value(t, candidates[0], "/curlhome/.curlrc")
	testing.expect_value(t, candidates[1], "/xdg/curlrc")
	testing.expect_value(t, candidates[2], "/home/.curlrc")
	// Without XDG_CONFIG_HOME the default XDG location stays a
	// fallback after $HOME/.curlrc.
	candidates = curlrc_candidates("", "", "/home")
	testing.expect_value(t, len(candidates), 2)
	testing.expect_value(t, candidates[0], "/home/.curlrc")
	testing.expect_value(t, candidates[1], "/home/.config/curlrc")
	testing.expect_value(t, len(curlrc_candidates("", "", "")), 0)
	// With HOME unset the passwd home still supplies a final
	// .curlrc candidate (curl's getpwuid fallback), after
	// CURL_HOME and XDG, but no .config/curlrc under it: the
	// default XDG location derives from $HOME, which is unset.
	candidates = curlrc_candidates("", "", "", "/passwd")
	testing.expect_value(t, len(candidates), 1)
	testing.expect_value(t, candidates[0], "/passwd/.curlrc")
	candidates = curlrc_candidates("/curlhome", "/xdg", "", "/passwd")
	testing.expect_value(t, len(candidates), 3)
	testing.expect_value(t, candidates[0], "/curlhome/.curlrc")
	testing.expect_value(t, candidates[1], "/xdg/curlrc")
	testing.expect_value(t, candidates[2], "/passwd/.curlrc")
	candidates = curlrc_candidates("", "", "", "")
	testing.expect_value(t, len(candidates), 0)
	// A set HOME wins outright: the passwd home is not
	// consulted, so no candidate is added for it.
	candidates = curlrc_candidates("", "", "/home", "/passwd")
	testing.expect_value(t, len(candidates), 2)
	testing.expect_value(t, candidates[0], "/home/.curlrc")
	testing.expect_value(t, candidates[1], "/home/.config/curlrc")
	// With CURL_HOME set and XDG unset, the default-XDG
	// fallback derives from CURL_HOME, after $HOME/.curlrc.
	candidates = curlrc_candidates("/curlhome", "", "/home")
	testing.expect_value(t, len(candidates), 3)
	testing.expect_value(t, candidates[0], "/curlhome/.curlrc")
	testing.expect_value(t, candidates[1], "/home/.curlrc")
	testing.expect_value(t, candidates[2], "/curlhome/.config/curlrc")
}

@(test)
test_curlrc_header_file_expansion :: proc(t: ^testing.T) {
	sync.mutex_lock(&fake_setopt_mutex)
	defer sync.mutex_unlock(&fake_setopt_mutex)
	// `header = @path` / `proxy-header = @path` expand the file
	// into one header per line during config loading, as the
	// curl tool does; appending the literal `@path` would send
	// a bogus header and drop the configured credentials.
	dir, derr := os.make_directory_temp("", "ubrew-curlrc-headers-*", context.allocator)
	testing.expect(t, derr == nil, "make_directory_temp should succeed")
	if derr != nil do return
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	headers_path := fmt.tprintf("%s/headers.txt", dir)
	proxy_path := fmt.tprintf("%s/proxy-headers.txt", dir)
	// Blank line skipped, CRLF stripped, whitespace-only line
	// kept verbatim, final line needs no trailing newline.
	testing.expect(t, os.write_entire_file_from_string(headers_path, "Authorization: Bearer token\n\nX-File: one\r\n   \nX-Last: two") == nil, "seed header file")
	testing.expect(t, os.write_entire_file_from_string(proxy_path, "X-Proxy-Auth: token\n") == nil, "seed proxy header file")
	cfg: Curlrc_Proxy
	parse_curlrc_proxy_into(
		fmt.tprintf("header = \"X-Inline: before\"\nheader = @%s\n-H \"X-Inline: after\"\nproxy-header = \"@%s\"\n", headers_path, proxy_path),
		&cfg,
	)
	testing.expect(t, !cfg.invalid_header_file, "readable header files are not invalid")
	testing.expect_value(t, len(cfg.headers), 6)
	if len(cfg.headers) == 6 {
		testing.expect_value(t, cfg.headers[0], "X-Inline: before")
		testing.expect_value(t, cfg.headers[1], "Authorization: Bearer token")
		testing.expect_value(t, cfg.headers[2], "X-File: one")
		testing.expect_value(t, cfg.headers[3], "   ")
		testing.expect_value(t, cfg.headers[4], "X-Last: two")
		testing.expect_value(t, cfg.headers[5], "X-Inline: after")
	}
	testing.expect_value(t, len(cfg.proxy_headers), 1)
	if len(cfg.proxy_headers) == 1 {
		testing.expect_value(t, cfg.proxy_headers[0], "X-Proxy-Auth: token")
	}
	// An unreadable header file refuses the transfer instead of
	// sending it without the configured headers, and appends no
	// literal `@path` header. The flag is sticky: a later
	// readable header does not clear it.
	api := Curl_API{easy_setopt = fake_easy_setopt}
	fake_reject_enabled = false
	cfg = {}
	parse_curlrc_proxy_into(fmt.tprintf("header = @%s/missing.txt\nheader = \"X-Inline: after\"\n", dir), &cfg)
	testing.expect(t, cfg.invalid_header_file, "unreadable header file flagged")
	testing.expect_value(t, len(cfg.headers), 1)
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg), "unreadable header file must refuse the transfer")
	cfg = {}
	parse_curlrc_proxy_into(fmt.tprintf("proxy-header = @%s/missing.txt\n", dir), &cfg)
	testing.expect(t, cfg.invalid_header_file, "unreadable proxy-header file flagged")
	testing.expect_value(t, len(cfg.proxy_headers), 0)
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg), "unreadable proxy-header file must refuse the transfer")
	// `@` with no path and `@-` (stdin) refuse rather than
	// append a literal or consume the process's stdin.
	cfg = {}
	parse_curlrc_proxy_into("header = @\n", &cfg)
	testing.expect(t, cfg.invalid_header_file, "bare @ header flagged")
	cfg = {}
	parse_curlrc_proxy_into("header = @-\n", &cfg)
	testing.expect(t, cfg.invalid_header_file, "@- header flagged, stdin not consumed")
}

@(private)
fake_slist_free_count: int

@(private)
fake_slist_append :: proc "c" (list: ^slist, str: cstring) -> ^slist {
	context = runtime.default_context()
	node := new(slist, context.allocator)
	node.data, _ = strings.clone_to_cstring(string(str), context.allocator)
	if list == nil {
		return node
	}
	tail := list
	for tail.next != nil {
		tail = tail.next
	}
	tail.next = node
	return list
}

@(private)
fake_slist_free_all :: proc "c" (list: ^slist) {
	context = runtime.default_context()
	fake_slist_free_count += 1
	for node := list; node != nil; {
		next := node.next
		delete(node.data, context.allocator)
		free(node, context.allocator)
		node = next
	}
}

@(test)
test_proxy_header_list_retires_replaced_entries :: proc(t: ^testing.T) {
	// Replacing the cached proxy-header list (a changed
	// .curlrc) must free the previous slist once no handle
	// borrows it, not leak one list per change; a list still
	// borrowed by an in-flight transfer survives until its
	// release. The fake drives an isolated cache instance:
	// real fixture transfers through a developer .curlrc
	// proxy-header use the production cache in parallel and
	// must neither enter this cache (polluting the fake
	// free count when replaced) nor be freed through the
	// fake API in cleanup.
	sync.mutex_lock(&fake_setopt_mutex)
	defer sync.mutex_unlock(&fake_setopt_mutex)
	api := Curl_API{slist_append = fake_slist_append, slist_free_all = fake_slist_free_all}
	cache: Proxy_Header_Cache
	fake_slist_free_count = 0
	first := proxy_header_list_in(&cache, &api, []string{"X-Proxy-Auth: one"})
	testing.expect(t, first != nil, "first proxy header list built")
	again := proxy_header_list_in(&cache, &api, []string{"X-Proxy-Auth: one"})
	testing.expect(t, again == first, "unchanged headers reuse the cached list")
	proxy_header_release_in(&cache, &api, again)
	second := proxy_header_list_in(&cache, &api, []string{"X-Proxy-Auth: two"})
	testing.expect(t, second != nil && second != first, "changed headers build a new list")
	testing.expect_value(t, fake_slist_free_count, 0)
	proxy_header_release_in(&cache, &api, first)
	testing.expect_value(t, fake_slist_free_count, 1)
	proxy_header_release_in(&cache, &api, second)
	third := proxy_header_list_in(&cache, &api, []string{"X-Proxy-Auth: three"})
	testing.expect(t, third != nil, "third proxy header list built")
	testing.expect_value(t, fake_slist_free_count, 2)
	proxy_header_release_in(&cache, &api, third)
	proxy_header_release_in(&cache, &api, nil)
	// Free the isolated cache's remaining entry through the
	// fake API (retired entries are all settled).
	sync.mutex_lock(&cache.mu)
	testing.expect_value(t, len(cache.retired), 0)
	if cache.current != nil {
		proxy_header_free_entry(&api, cache.current)
		cache.current = nil
	}
	delete(cache.retired)
	cache.retired = nil
	sync.mutex_unlock(&cache.mu)
	testing.expect_value(t, fake_slist_free_count, 3)
}

@(test)
test_discard_part_path_retains_failed_removal :: proc(t: ^testing.T) {
	// A staging file whose removal fails keeps its path in
	// the retained list for the batch-end retry instead of
	// being cleared and orphaned; a successful removal frees
	// the path and retains nothing.
	retained := make([dynamic]string, context.allocator)
	defer delete(retained)
	dir, derr := os.make_directory_temp("", "ubrew-discard-part-*", context.allocator)
	testing.expect(t, derr == nil, "make_directory_temp should succeed")
	if derr != nil do return
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	part := strings.clone(fmt.tprintf("%s/.ubrew_dl_test.part", dir), context.allocator)
	testing.expect(t, os.write_entire_file_from_string(part, "bytes") == nil, "seed staging file")
	testing.expect(t, discard_part_path(&retained, part), "removable staging file discarded")
	testing.expect_value(t, len(retained), 0)
	missing := strings.clone(fmt.tprintf("%s/no-such-dir/.ubrew_dl_test.part", dir), context.allocator)
	testing.expect(t, !discard_part_path(&retained, missing), "failed removal reported")
	testing.expect_value(t, len(retained), 1)
	if len(retained) == 1 {
		testing.expect_value(t, retained[0], missing)
		delete(retained[0], context.allocator)
	}
}

@(test)
test_fetch_parallel_outcome_staging_failure_wins :: proc(t: ^testing.T) {
	// A staging cleanup failure after a 304 must not report Ok, and
	// after a 404 must not report the speculative-probe Not_Found.
	testing.expect_value(t, fetch_parallel_outcome(true, false, true), Fetch_Parallel_Outcome.Failed)
	testing.expect_value(t, fetch_parallel_outcome(false, true, true), Fetch_Parallel_Outcome.Failed)
	testing.expect_value(t, fetch_parallel_outcome(true, false, false), Fetch_Parallel_Outcome.Ok)
	testing.expect_value(t, fetch_parallel_outcome(false, true, false), Fetch_Parallel_Outcome.Not_Found)
	testing.expect_value(t, fetch_parallel_outcome(false, false, false), Fetch_Parallel_Outcome.Failed)
}

@(test)
test_fetch_parallel_rejects_empty_or_mismatched :: proc(t: ^testing.T) {
	testing.expect(t, !fetch_parallel(nil, nil), "empty slice must return false")
	testing.expect(t, !fetch_parallel([]string{"https://example.com"}, nil), "mismatched lengths must return false")
}

// Completed 404 candidate misses classify as Not_Found (and their
// error bodies never reach the destination), transport failures as
// Failed, and successes as Ok, so speculative-probe callers can
// reuse a stale cache after all-404 without masking network errors.
@(test)
test_fetch_parallel_outcomes_classify :: proc(t: ^testing.T) {
	if _, loaded := ensure_curl(); !loaded do return
	dir, derr := os.make_directory_temp("", "ubrew-http-outcomes-*", context.allocator)
	testing.expect(t, derr == nil, "make_directory_temp should succeed")
	if derr != nil do return
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	out_path, _ := filepath.join({dir, "listing.json"}, context.allocator)
	defer delete(out_path)
	testing.expect(t, os.write_entire_file_from_string(out_path, "[cached]") == nil, "seed cache file")

	// 404: completed miss, destination untouched.
	port, server, state, sok := start_loopback_server(
		t,
		[]string{"HTTP/1.1 404 Not Found\r\nConnection: close\r\nContent-Length: 22\r\n\r\n{\"message\":\"Not Found\"}"},
	)
	if !sok do return
	outcomes := make([]Fetch_Parallel_Outcome, 1, context.allocator)
	defer delete(outcomes)
	ok := fetch_parallel_outcomes(
		[]string{fmt.tprintf("http://127.0.0.1:%d/listing.json", port)},
		[]string{out_path},
		connect_timeout = 5,
		timeout = 10,
		outcomes = outcomes,
	)
	stop_loopback_server(server, state)
	testing.expect(t, !ok, "404 batch must not report all-ok")
	testing.expect_value(t, outcomes[0], Fetch_Parallel_Outcome.Not_Found)
	data, rerr := os.read_entire_file(out_path, context.allocator)
	testing.expect(t, rerr == nil, "destination should still exist")
	if rerr == nil {
		defer delete(data, context.allocator)
		testing.expect_value(t, string(data), "[cached]")
	}

	// Transport failure (nothing listening): Failed, not Not_Found.
	ok = fetch_parallel_outcomes(
		[]string{"http://127.0.0.1:1/listing.json"},
		[]string{out_path},
		connect_timeout = 5,
		timeout = 10,
		outcomes = outcomes,
	)
	testing.expect(t, !ok, "transport failure must not report all-ok")
	testing.expect_value(t, outcomes[0], Fetch_Parallel_Outcome.Failed)

	// Success: Ok and the body is promoted.
	port, server, state, sok = start_loopback_server(
		t,
		[]string{"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 2\r\n\r\n[]"},
	)
	if !sok do return
	ok = fetch_parallel_outcomes(
		[]string{fmt.tprintf("http://127.0.0.1:%d/listing.json", port)},
		[]string{out_path},
		connect_timeout = 5,
		timeout = 10,
		outcomes = outcomes,
	)
	stop_loopback_server(server, state)
	testing.expect(t, ok, "200 batch should report all-ok")
	testing.expect_value(t, outcomes[0], Fetch_Parallel_Outcome.Ok)
}

// isolate_loopback_from_proxy adds 127.0.0.1 to no_proxy/NO_PROXY for the
// test process: libcurl honours an inherited http_proxy for loopback URLs
// (no built-in exemption), which would route fixture requests to a proxy
// that never reaches the loopback server. Not restored afterward: tests
// run on parallel threads, so one loopback test restoring the original
// value could re-expose another still running; the added loopback entry
// is harmless to the remaining tests. Production proxy behaviour is
// untouched.
// The environment bypass alone is not enough: apply_curlrc_proxy sets
// an explicit CURLOPT_NOPROXY from the developer's .curlrc, which
// overrides the environment, so a curlrc bypass list without loopback
// would still route fixtures to the proxy. Merge loopback into any
// forwarded curlrc bypass list for the whole test process as well —
// without suppressing the proxy/CA settings the live tests need.
// Runs once at process startup, before the test runner spawns parallel
// workers: setenv racing other workers' getenv (live_tests_enabled,
// libcurl proxy lookup) is not thread-safe under glibc.
@(init)
isolate_loopback_from_proxy_init :: proc "contextless" () {
	context = runtime.default_context()
	curlrc_ensure_loopback_bypass = true
	isolate_loopback_from_proxy()
}

// effective_no_proxy seeds an unset/blank spelling from the other:
// libcurl prefers lowercase no_proxy, so writing loopback-only there
// would shadow an inherited NO_PROXY bypass list entirely.
@(private)
effective_no_proxy :: proc(primary, fallback: string) -> string {
	if len(strings.trim_space(primary)) == 0 {
		return fallback
	}
	return primary
}

@(private)
isolate_loopback_from_proxy :: proc() {
	lower := os.get_env("no_proxy", context.temp_allocator)
	upper := os.get_env("NO_PROXY", context.temp_allocator)
	_ = os.set_env("no_proxy", noproxy_with_loopback(effective_no_proxy(lower, upper)))
	_ = os.set_env("NO_PROXY", noproxy_with_loopback(effective_no_proxy(upper, lower)))
}

@(test)
test_noproxy_with_loopback :: proc(t: ^testing.T) {
	testing.expect_value(t, noproxy_with_loopback(""), "127.0.0.1")
	testing.expect_value(t, noproxy_with_loopback("example.com"), "example.com,127.0.0.1")
	testing.expect_value(t, noproxy_with_loopback("example.com, 127.0.0.1"), "example.com, 127.0.0.1")
	testing.expect_value(t, noproxy_with_loopback("*"), "*")
	// Bypass-all is only the complete value: a "*" list entry does
	// not bypass loopback in libcurl, so the entry is still added.
	testing.expect_value(t, noproxy_with_loopback("example.com,*"), "example.com,*,127.0.0.1")
	testing.expect_value(t, effective_no_proxy("", "example.com"), "example.com")
	testing.expect_value(t, effective_no_proxy("  ", "example.com"), "example.com")
	testing.expect_value(t, effective_no_proxy("a.com", "b.com"), "a.com")
}

@(private)
Serve_Responses :: struct {
	listener:       net.TCP_Socket,
	responses:      []string,
	accept_timeout: time.Duration,
}

// accept_bounded waits at most timeout for one connection. SO_RCVTIMEO does
// not bound accept() on macOS/BSD, so poll a non-blocking listener instead;
// otherwise a client that never connects hangs thread.join forever there.
@(private)
accept_bounded :: proc(listener: net.TCP_Socket, timeout: time.Duration) -> (net.TCP_Socket, bool) {
	start := time.tick_now()
	for {
		client, _, aerr := net.accept_tcp(listener)
		if aerr == nil {
			// Accepted sockets may inherit O_NONBLOCK (Darwin); the recv
			// loop below wants blocking-with-timeout semantics everywhere.
			_ = net.set_blocking(client, true)
			_ = net.set_option(client, .Receive_Timeout, 5 * time.Second)
			return client, true
		}
		if aerr != .Would_Block && aerr != .Interrupted {
			return {}, false
		}
		if time.tick_since(start) >= timeout {
			return {}, false
		}
		time.sleep(10 * time.Millisecond)
	}
}

@(private)
serve_responses :: proc(data: rawptr) {
	req := (^Serve_Responses)(data)
	for response in req.responses {
		client, ok := accept_bounded(req.listener, req.accept_timeout)
		if !ok do return
		request: [4096]u8
		n := 0
		for n < len(request) {
			got, rerr := net.recv_tcp(client, request[n:])
			if rerr != nil || got == 0 do break
			n += got
			if strings.contains(string(request[:n]), "\r\n\r\n") do break
		}
		_, _ = net.send_tcp(client, transmute([]u8)response)
		net.close(client)
	}
}

// start_loopback_server serves each canned response to one connection, in
// order. The accept deadline exceeds the client timeouts used below so a
// slow-but-working fetch cannot lose the race, while still bounding join.
@(private)
start_loopback_server :: proc(
	t: ^testing.T,
	responses: []string,
	accept_timeout := 15 * time.Second,
) -> (port: int, server: ^thread.Thread, state: ^Serve_Responses, ok: bool) {
	listener, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil, "loopback listener should start")
	if lerr != nil do return 0, nil, nil, false
	if berr := net.set_blocking(listener, false); berr != nil {
		testing.expect(t, false, "listener should switch to non-blocking")
		net.close(listener)
		return 0, nil, nil, false
	}
	endpoint, eerr := net.bound_endpoint(listener)
	testing.expect(t, eerr == nil, "listener endpoint should resolve")
	if eerr != nil {
		net.close(listener)
		return 0, nil, nil, false
	}
	state = new(Serve_Responses)
	state^ = Serve_Responses{listener = listener, responses = responses, accept_timeout = accept_timeout}
	server = thread.create_and_start_with_data(state, serve_responses)
	return endpoint.port, server, state, true
}

@(private)
stop_loopback_server :: proc(server: ^thread.Thread, state: ^Serve_Responses) {
	thread.join(server)
	thread.destroy(server)
	net.close(state.listener)
	free(state)
}

@(test)
test_loopback_server_returns_without_client :: proc(t: ^testing.T) {
	_, server, state, ok := start_loopback_server(t, []string{"HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"}, 200 * time.Millisecond)
	if !ok do return
	start := time.tick_now()
	stop_loopback_server(server, state)
	testing.expect(t, time.tick_since(start) < 5 * time.Second, "server join must be bounded when no client connects")
}

// A 304 (here forced with a caller-supplied conditional header) carries no
// body, so it must not replace the cached destination with the empty staging
// file. Uses a loopback server; skipped when libcurl is not installed.
@(test)
test_fetch_to_file_keeps_destination_on_304 :: proc(t: ^testing.T) {
	if _, loaded := ensure_curl(); !loaded do return

	dir, derr := os.make_directory_temp("", "ubrew-http-304-*", context.allocator)
	testing.expect(t, derr == nil, "make_directory_temp should succeed")
	if derr != nil do return
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	out_path, _ := filepath.join({dir, "cached.json"}, context.allocator)
	defer delete(out_path)
	testing.expect(t, os.write_entire_file_from_string(out_path, "cached") == nil, "seed cache file")

	port, server, state, sok := start_loopback_server(
		t,
		[]string{"HTTP/1.1 304 Not Modified\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"},
	)
	if !sok do return
	defer stop_loopback_server(server, state)

	url := fmt.tprintf("http://127.0.0.1:%d/cached.json", port)
	ok := fetch_to_file(url, out_path, []string{"If-None-Match: \"abc\""}, connect_timeout = 5, timeout = 10)
	testing.expect(t, ok, "304 is a successful conditional fetch")

	data, rerr := os.read_entire_file(out_path, context.allocator)
	testing.expect(t, rerr == nil, "destination should still exist")
	if rerr == nil {
		defer delete(data, context.allocator)
		testing.expect_value(t, string(data), "cached")
	}
	infos, ierr := os.read_directory_by_path(dir, -1, context.allocator)
	if ierr == nil {
		defer os.file_info_slice_delete(infos, context.allocator)
		testing.expect_value(t, len(infos), 1) // no leftover .part staging file
	}
}

// A 404 must fail the fetch and leave the destination untouched
// (FAILONERROR aborts at the status line; the error body never
// reaches the destination or a leftover staging file).
@(test)
test_fetch_to_file_rejects_404 :: proc(t: ^testing.T) {
	if _, loaded := ensure_curl(); !loaded do return

	dir, derr := os.make_directory_temp("", "ubrew-http-404-*", context.allocator)
	testing.expect(t, derr == nil, "make_directory_temp should succeed")
	if derr != nil do return
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	out_path, _ := filepath.join({dir, "cached.json"}, context.allocator)
	defer delete(out_path)
	testing.expect(t, os.write_entire_file_from_string(out_path, "cached") == nil, "seed cache file")

	port, server, state, sok := start_loopback_server(
		t,
		[]string{"HTTP/1.1 404 Not Found\r\nConnection: close\r\nContent-Length: 22\r\n\r\n{\"message\":\"Not Found\"}"},
	)
	if !sok do return
	defer stop_loopback_server(server, state)

	url := fmt.tprintf("http://127.0.0.1:%d/missing.json", port)
	ok := fetch_to_file(url, out_path, connect_timeout = 5, timeout = 10)
	testing.expect(t, !ok, "404 fetch must fail")

	data, rerr := os.read_entire_file(out_path, context.allocator)
	testing.expect(t, rerr == nil, "destination should still exist")
	if rerr == nil {
		defer delete(data, context.allocator)
		testing.expect_value(t, string(data), "cached")
	}
	infos, ierr := os.read_directory_by_path(dir, -1, context.allocator)
	if ierr == nil {
		defer os.file_info_slice_delete(infos, context.allocator)
		testing.expect_value(t, len(infos), 1) // no leftover .part staging file
	}
}

// Live HTTPS integration tests — opt-in via UBREW_LIVE_TESTS=1 (`mise run test-http-live`).
@(test)
test_fetch_to_file_downloads_over_https :: proc(t: ^testing.T) {
	if !live_tests_enabled() do return
	dir, derr := os.make_directory_temp("", "ubrew-http-test-*", context.allocator)
	testing.expect(t, derr == nil, "make_directory_temp should succeed")
	if derr != nil do return
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	out_path, _ := filepath.join({dir, "cask.json"}, context.allocator)
	defer delete(out_path)

	ok := fetch_to_file("https://formulae.brew.sh/api/cask.json", out_path)
	testing.expect(t, ok, "fetch_to_file should succeed over HTTPS")
	if !ok do return
	st, err := os.stat(out_path, context.allocator)
	testing.expect(t, err == nil, "stat should succeed")
	testing.expect(t, st.size > 100000, "downloaded file should be substantial")
}

@(test)
test_fetch_buffer_over_https :: proc(t: ^testing.T) {
	if !live_tests_enabled() do return
	buf := make([]u8, 32 * 1024 * 1024, context.allocator)
	defer delete(buf)
	n, ok := fetch_buffer("https://formulae.brew.sh/api/cask.json", buf)
	testing.expect(t, ok, "fetch_buffer should succeed")
	if !ok do return
	testing.expect(t, n > 100000, "buffered body should be substantial")
	trimmed := strings.trim_space(string(buf[:n]))
	testing.expect(t, len(trimmed) > 0 && trimmed[0] == '[', "body should start with [")
}

@(test)
test_fetch_parallel_downloads :: proc(t: ^testing.T) {
	if !live_tests_enabled() do return
	dir, derr := os.make_directory_temp("", "ubrew-http-par-*", context.allocator)
	testing.expect(t, derr == nil, "make_directory_temp should succeed")
	if derr != nil do return
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	out1, _ := filepath.join({dir, "cask.json"}, context.allocator)
	out2, _ := filepath.join({dir, "formula.json"}, context.allocator)
	defer delete(out1)
	defer delete(out2)

	urls := []string{
		"https://formulae.brew.sh/api/cask.json",
		"https://formulae.brew.sh/api/formula.json",
	}
	outs := []string{out1, out2}
	ok := fetch_parallel(urls, outs)
	testing.expect(t, ok, "fetch_parallel should succeed")
	for out_path in outs {
		st, err := os.stat(out_path, context.allocator)
		testing.expect(t, err == nil, "stat should succeed")
		testing.expect(t, st.size > 100000, "each file should be substantial")
	}
}

@(test)
test_head_content_length_offline :: proc(t: ^testing.T) {
	if _, loaded := ensure_curl(); !loaded do return

	cases := []struct {
		responses: []string,
		expected:  i64,
	}{
		{[]string{"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 1234\r\n\r\n"}, 1234},
		// Error pages carry their own Content-Length; it is not the artifact size.
		{[]string{"HTTP/1.1 404 Not Found\r\nConnection: close\r\nContent-Length: 1234\r\n\r\n"}, 0},
		{[]string{"HTTP/1.1 500 Server Error\r\nConnection: close\r\nContent-Length: 99\r\n\r\n"}, 0},
		{
			[]string{
				"HTTP/1.1 302 Found\r\nConnection: close\r\nLocation: /gone\r\nContent-Length: 0\r\n\r\n",
				"HTTP/1.1 404 Not Found\r\nConnection: close\r\nContent-Length: 4321\r\n\r\n",
			},
			0,
		},
	}
	for c in cases {
		port, server, state, sok := start_loopback_server(t, c.responses)
		if !sok do continue
		url := fmt.tprintf("http://127.0.0.1:%d/artifact.tar.gz", port)
		n := head_content_length(url, connect_timeout = 5, timeout = 10)
		stop_loopback_server(server, state)
		testing.expect_value(t, n, c.expected)
	}
}

@(test)
test_head_content_length_returns_length :: proc(t: ^testing.T) {
	if !live_tests_enabled() do return
	n := head_content_length("https://formulae.brew.sh/api/cask.json")
	testing.expect(t, n > 0, "head_content_length should return a positive length")
}

// aws-sigv4 beside `user` must sign, never send the secret as
// Basic: the SigV4 bit joins the HTTPAUTH mask (no BASIC unless
// separately configured) and the provider string forwards as
// CURLOPT_AWS_SIGV4 (10305). A libcurl rejecting it, or an empty
// provider, refuses the transfer. For sftp/scp the configured
// `key` additionally forwards as SSH_PRIVATE_KEYFILE (10153);
// SSLKEY alone is TLS-only and libcurl would try only default
// SSH key files.
@(test)
test_apply_curlrc_aws_sigv4_and_ssh_key :: proc(t: ^testing.T) {
	sync.mutex_lock(&fake_setopt_mutex)
	defer sync.mutex_unlock(&fake_setopt_mutex)
	api := Curl_API{easy_setopt = fake_easy_setopt}
	testing.expect_value(t, int(option.AWS_SIGV4), 10305)
	testing.expect_value(t, int(option.SSH_PRIVATE_KEYFILE), 10153)
	cfg: Curlrc_Proxy
	parse_curlrc_proxy_into("user = AKID:SECRET\naws-sigv4 = \"aws:amz:us-east-1:s3\"\n", &cfg)
	testing.expect(t, cfg.has_aws_sigv4 && cfg.aws_sigv4 == "aws:amz:us-east-1:s3", "aws-sigv4 parsed")
	testing.expect(t, cfg.has_http_auth && cfg.http_auth == CURLAUTH_AWS_SIGV4, "SigV4 bit only, no Basic")
	fake_reject_enabled = false
	fake_aws_sigv4_seen = false
	fake_http_auth_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg, "https://example.com/x"), "aws-sigv4 applies cleanly")
	testing.expect(t, fake_aws_sigv4_seen, "AWS_SIGV4 forwarded")
	testing.expect_value(t, string(fake_aws_sigv4_value[:fake_aws_sigv4_value_len]), "aws:amz:us-east-1:s3")
	testing.expect(t, fake_http_auth_seen && fake_http_auth & CURLAUTH_BASIC == 0, "no Basic mask carries the secret")
	testing.expect(t, fake_http_auth & CURLAUTH_AWS_SIGV4 != 0, "SigV4 mask forwarded")
	fake_reject_enabled = true
	fake_rejected_option = .AWS_SIGV4
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg, "https://example.com/x"), "rejected AWS_SIGV4 must refuse, not fall back to Basic")
	fake_reject_enabled = false
	cfg = {}
	parse_curlrc_proxy_into("basic\naws-sigv4 = \"aws:amz:eu-west-1:s3\"\n", &cfg)
	testing.expect(t, cfg.http_auth == (CURLAUTH_BASIC | CURLAUTH_AWS_SIGV4), "basic beside aws-sigv4 accumulates, as in the tool")
	cfg = {}
	parse_curlrc_proxy_into("user = AKID:SECRET\naws-sigv4 = \"\"\n", &cfg)
	testing.expect(t, cfg.invalid_aws_sigv4, "empty aws-sigv4 provider is invalid")
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg, "https://example.com/x"), "empty provider refuses instead of Basic")
	cfg = {}
	parse_curlrc_proxy_into("aws-sigv4 = \"\"\naws-sigv4 = \"aws:amz:us-east-1:s3\"\n", &cfg)
	testing.expect(t, !cfg.invalid_aws_sigv4, "later valid aws-sigv4 clears invalid")
	// SSH key: sftp source with a host pin (so host-key
	// verification passes) forwards key as SSH_PRIVATE_KEYFILE
	// and still as SSLKEY for TLS.
	cfg = {}
	parse_curlrc_proxy_into("key = /home/u/.ssh/id_test\nhostpubsha256 = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=\n", &cfg)
	fake_ssh_key_seen = false
	fake_sslkey_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg, "sftp://example.com/x"), "sftp config applies cleanly")
	testing.expect(t, fake_ssh_key_seen, "SSH_PRIVATE_KEYFILE forwarded for sftp")
	testing.expect_value(t, string(fake_ssh_key_value[:fake_ssh_key_value_len]), "/home/u/.ssh/id_test")
	testing.expect(t, fake_sslkey_seen, "SSLKEY still forwarded")
	fake_reject_enabled = true
	fake_rejected_option = .SSH_PRIVATE_KEYFILE
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg, "sftp://example.com/x"), "rejected SSH_PRIVATE_KEYFILE must refuse")
	fake_reject_enabled = false
	fake_ssh_key_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg, "https://example.com/x"), "https config applies cleanly")
	testing.expect(t, !fake_ssh_key_seen, "no SSH key option on https transfers")
}

// cookie/-b forwards literal cookies as CURLOPT_COOKIE
// (10022, repeated literals joined with ';') and cookie
// files as CURLOPT_COOKIEFILE (10031, each in order, empty
// included), through the shared apply both transfer paths
// use; a libcurl rejecting either refuses the transfer.
@(test)
test_apply_curlrc_cookie :: proc(t: ^testing.T) {
	sync.mutex_lock(&fake_setopt_mutex)
	defer sync.mutex_unlock(&fake_setopt_mutex)
	api := Curl_API{easy_setopt = fake_easy_setopt}
	testing.expect_value(t, int(option.COOKIE), 10022)
	testing.expect_value(t, int(option.COOKIEFILE), 10031)
	cfg: Curlrc_Proxy
	parse_curlrc_proxy_into("cookie = \"session=abc\"\n-b theme=dark\ncookie = /tmp/cookies.txt\ncookie = \"\"\n", &cfg)
	testing.expect(t, cfg.has_cookie && cfg.cookie == "session=abc;theme=dark", "literal cookies joined")
	testing.expect_value(t, len(cfg.cookie_files), 2)
	fake_reject_enabled = false
	fake_cookie_seen = false
	fake_cookiefile_seen = 0
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg, "https://example.com/x"), "cookie config applies cleanly")
	testing.expect(t, fake_cookie_seen, "COOKIE forwarded")
	testing.expect_value(t, string(fake_cookie_value[:fake_cookie_value_len]), "session=abc;theme=dark")
	testing.expect_value(t, fake_cookiefile_seen, 2)
	testing.expect_value(t, string(fake_cookiefile_value[:fake_cookiefile_value_len]), "")
	fake_reject_enabled = true
	fake_rejected_option = .COOKIE
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg, "https://example.com/x"), "rejected COOKIE must refuse")
	fake_rejected_option = .COOKIEFILE
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg, "https://example.com/x"), "rejected COOKIEFILE must refuse")
	fake_reject_enabled = false
}

// cookie-jar/-c forwards CURLOPT_COOKIEJAR (10082) and enables the
// cookie engine with an empty CURLOPT_COOKIEFILE when no cookie file
// is configured so Set-Cookie headers during redirects are captured.
@(test)
test_apply_curlrc_cookie_jar :: proc(t: ^testing.T) {
	sync.mutex_lock(&fake_setopt_mutex)
	defer sync.mutex_unlock(&fake_setopt_mutex)
	api := Curl_API{easy_setopt = fake_easy_setopt}
	testing.expect_value(t, int(option.COOKIEJAR), 10082)
	cfg: Curlrc_Proxy
	parse_curlrc_proxy_into("-c /tmp/out-jar.txt\n", &cfg)
	testing.expect(t, cfg.has_cookie_jar && cfg.cookie_jar == "/tmp/out-jar.txt", "-c parsed as cookie-jar")
	fake_reject_enabled = false
	fake_cookiefile_seen = 0
	fake_cookiejar_seen = 0
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg, "https://example.com/x"), "cookie-jar applies cleanly")
	testing.expect_value(t, fake_cookiefile_seen, 1)
	testing.expect_value(t, string(fake_cookiefile_value[:fake_cookiefile_value_len]), "")
	testing.expect_value(t, fake_cookiejar_seen, 1)
	testing.expect_value(t, string(fake_cookiejar_value[:fake_cookiejar_value_len]), "/tmp/out-jar.txt")
	fake_reject_enabled = true
	fake_rejected_option = .COOKIEJAR
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg, "https://example.com/x"), "rejected COOKIEJAR must refuse")
	fake_reject_enabled = false
	fake_cookiefile_seen = 0
	fake_cookiejar_seen = 0
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg, "https://example.com/x", true), "deferred cookie-jar applies cleanly")
	testing.expect_value(t, fake_cookiefile_seen, 1)
	testing.expect_value(t, fake_cookiejar_seen, 0)
}

@(test)
test_write_cookie_jar_atomic_preserves_on_failure :: proc(t: ^testing.T) {
	testing.expect_value(t, int(INFO.COOKIELIST), 0x400000 + 28)
	dir, derr := os.make_directory_temp("", "ubrew-cookiejar-atomic-*", context.allocator)
	testing.expect(t, derr == nil, "make_directory_temp should succeed")
	if derr != nil do return
	defer {
		_ = os.chmod(dir, os.perm(0o755))
		_ = os.remove_all(dir)
		delete(dir)
	}
	jar_path, _ := filepath.join({dir, "cookies.txt"}, context.allocator)
	defer delete(jar_path)
	testing.expect(t, write_cookie_jar_atomic(jar_path, []string{"127.0.0.1\tFALSE\t/\tFALSE\t0\tfirst\t1"}), "initial atomic write succeeds")
	data1, err1 := os.read_entire_file(jar_path, context.allocator)
	testing.expect(t, err1 == nil, "read initial jar")
	if err1 == nil {
		defer delete(data1, context.allocator)
		testing.expect(t, strings.contains(string(data1), "first\t1"), "initial cookie present")
	}
	if posix.getuid() == 0 {
		return
	}
	testing.expect(t, os.chmod(dir, os.perm(0o555)) == nil, "make dir read-only")
	testing.expect(t, !write_cookie_jar_atomic(jar_path, []string{"127.0.0.1\tFALSE\t/\tFALSE\t0\tsecond\t2"}), "write in read-only dir must fail")
	data2, err2 := os.read_entire_file(jar_path, context.allocator)
	testing.expect(t, err2 == nil, "existing jar preserved after failed atomic write")
	if err2 == nil {
		defer delete(data2, context.allocator)
		testing.expect(t, strings.contains(string(data2), "first\t1"), "existing cookie intact")
		testing.expect(t, !strings.contains(string(data2), "second\t2"), "failed write did not leak")
	}
}

@(test)
test_cookie_jar_easy_reset_preserves_domainless_and_deletions :: proc(t: ^testing.T) {
	api, loaded := ensure_curl()
	if !loaded || api.easy_reset == nil do return
	dir, derr := os.make_directory_temp("", "ubrew-cookiejar-reset-*", context.allocator)
	testing.expect(t, derr == nil, "make_directory_temp should succeed")
	if derr != nil do return
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	hdr_path, _ := filepath.join({dir, "headers.txt"}, context.allocator)
	defer delete(hdr_path)
	old_path, _ := filepath.join({dir, "old.txt"}, context.allocator)
	defer delete(old_path)
	out_path, _ := filepath.join({dir, "out.txt"}, context.allocator)
	defer delete(out_path)
	testing.expect(t, os.write_entire_file_from_string(hdr_path, "Set-Cookie: session=abc; Path=/\n") == nil, "seed domainless cookie")
	testing.expect(t, os.write_entire_file_from_string(old_path, "127.0.0.1\tFALSE\t/\tFALSE\t0\told\tkeep\n") == nil, "seed jar cookie")

	Cookie_Echo_Server :: struct {
		listener: net.TCP_Socket,
		port:     int,
	}
	listener, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil, "listen loopback")
	if lerr != nil do return
	defer net.close(listener)
	if berr := net.set_blocking(listener, false); berr != nil {
		testing.expect(t, false, "listener should switch to non-blocking")
		return
	}
	ep, eerr := net.bound_endpoint(listener)
	testing.expect(t, eerr == nil, "bound endpoint")
	if eerr != nil do return
	echo_state := Cookie_Echo_Server{listener = listener, port = ep.port}
	server_proc :: proc(data: rawptr) {
		st := (^Cookie_Echo_Server)(data)
		for idx in 0 ..< 2 {
			client, ok := accept_bounded(st.listener, 15 * time.Second)
			if !ok do return
			req_buf: [4096]u8
			n := 0
			for n < len(req_buf) {
				got, rerr := net.recv_tcp(client, req_buf[n:])
				if rerr != nil || got == 0 do break
				n += got
				if strings.contains(string(req_buf[:n]), "\r\n\r\n") do break
			}
			body := string(req_buf[:n])
			resp := ""
			if idx == 0 {
				resp = fmt.tprintf("HTTP/1.1 200 OK\r\nConnection: close\r\nSet-Cookie: c1=v1; Path=/\r\nSet-Cookie: old=; Path=/; Max-Age=0\r\nContent-Length: %d\r\n\r\n%s", len(body), body)
			} else {
				resp = fmt.tprintf("HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: %d\r\n\r\n%s", len(body), body)
			}
			_, _ = net.send_tcp(client, transmute([]u8)resp)
			net.close(client)
		}
	}
	srv := thread.create_and_start_with_data(&echo_state, server_proc)
	testing.expect(t, srv != nil, "start echo server")
	if srv == nil do return
	defer {
		thread.join(srv)
		thread.destroy(srv)
	}

	h := api.easy_init()
	testing.expect(t, h != nil, "easy_init succeeds")
	if h == nil do return
	defer api.easy_cleanup(h)

	url_c := strings.clone_to_cstring(fmt.tprintf("http://127.0.0.1:%d/step1", echo_state.port), context.allocator)
	defer delete(url_c, context.allocator)
	hdr_c := strings.clone_to_cstring(hdr_path, context.allocator)
	defer delete(hdr_c, context.allocator)
	old_c := strings.clone_to_cstring(old_path, context.allocator)
	defer delete(old_c, context.allocator)

	buf1: [4096]u8
	ss1 := buffer_sink_state{buf = buf1[:]}
	api.easy_setopt(h, .URL, url_c)
	api.easy_setopt(h, .COOKIEFILE, hdr_c)
	api.easy_setopt(h, .COOKIEFILE, old_c)
	api.easy_setopt(h, .CONNECTTIMEOUT, c.long(5))
	api.easy_setopt(h, .TIMEOUT, c.long(10))
	api.easy_setopt(h, .WRITEDATA, &ss1)
	api.easy_setopt(h, .WRITEFUNCTION, write_to_buffer_cb)
	testing.expect_value(t, api.easy_perform(h), code.E_OK)

	api.easy_reset(h)
	url2_c := strings.clone_to_cstring(fmt.tprintf("http://127.0.0.1:%d/step2", echo_state.port), context.allocator)
	defer delete(url2_c, context.allocator)
	buf2: [4096]u8
	ss2 := buffer_sink_state{buf = buf2[:]}
	api.easy_setopt(h, .URL, url2_c)
	api.easy_setopt(h, .CONNECTTIMEOUT, c.long(5))
	api.easy_setopt(h, .TIMEOUT, c.long(10))
	api.easy_setopt(h, .WRITEDATA, &ss2)
	api.easy_setopt(h, .WRITEFUNCTION, write_to_buffer_cb)
	testing.expect_value(t, api.easy_perform(h), code.E_OK)

	testing.expect(t, persist_cookie_jar_from_handle(api, h, out_path, true), "atomic persist succeeds")
	jar_data, jerr := os.read_entire_file(out_path, context.allocator)
	testing.expect(t, jerr == nil, "read persisted jar")
	if jerr == nil {
		defer delete(jar_data, context.allocator)
		testing.expect(t, strings.contains(string(jar_data), "c1\tv1"), "new cookie persisted")
		testing.expect(t, !strings.contains(string(jar_data), "old\tkeep"), "expired cookie removed")
	}
	req2 := string(buf2[:ss2.n])
	testing.expect(t, strings.contains(req2, "session=abc"), "domainless cookie preserved across easy_reset")
	testing.expect(t, strings.contains(req2, "c1=v1"), "response cookie sent on second request")
	testing.expect(t, !strings.contains(req2, "old=keep"), "expired cookie not sent on second request")

	// Empty cookie store with force_write=false still rewrites a
	// pre-existing jar (matching curl -c semantics) so stale cookies
	// do not survive on disk, while leaving a nonexistent target absent.
	empty_h := api.easy_init()
	testing.expect(t, empty_h != nil, "empty easy_init succeeds")
	if empty_h == nil do return
	defer api.easy_cleanup(empty_h)
	stale_path, _ := filepath.join({dir, "stale.txt"}, context.allocator)
	defer delete(stale_path)
	absent_path, _ := filepath.join({dir, "absent.txt"}, context.allocator)
	defer delete(absent_path)
	testing.expect(t, os.write_entire_file_from_string(stale_path, "127.0.0.1\tFALSE\t/\tFALSE\t0\tstale\t1\n") == nil, "seed stale jar")
	testing.expect(t, persist_cookie_jar_from_handle(api, empty_h, stale_path, false), "rewrite stale jar")
	stale_after, serr := os.read_entire_file(stale_path, context.allocator)
	testing.expect(t, serr == nil, "read rewritten stale jar")
	if serr == nil {
		defer delete(stale_after, context.allocator)
		testing.expect(t, !strings.contains(string(stale_after), "stale\t1"), "stale cookie cleared")
	}
	testing.expect(t, persist_cookie_jar_from_handle(api, empty_h, absent_path, false), "skip nonexistent jar")
	testing.expect(t, !os.exists(absent_path), "nonexistent jar not created for empty store")

	// Loopback fixtures must never touch a developer's configured
	// cookie-jar, while live non-loopback transfers keep it intact.
	loop_cfg := Curlrc_Proxy{cookie_jar = "/tmp/dev-cookies.txt", has_cookie_jar = true}
	isolate_cookie_jar_for_loopback(&loop_cfg, "http://127.0.0.1:8080/cached.json")
	testing.expect(t, !loop_cfg.has_cookie_jar && len(loop_cfg.cookie_jar) == 0, "loopback fixture clears cookie-jar")
	live_cfg := Curlrc_Proxy{cookie_jar = "/tmp/dev-cookies.txt", has_cookie_jar = true}
	isolate_cookie_jar_for_loopback(&live_cfg, "https://example.com/pkg.tar.gz")
	testing.expect(t, live_cfg.has_cookie_jar && live_cfg.cookie_jar == "/tmp/dev-cookies.txt", "live transfer preserves cookie-jar")
}

// oauth2-bearer forwards the token as CURLOPT_XOAUTH2_BEARER
// (10220) with the Bearer bit in the HTTPAUTH mask, through the
// shared apply both transfer paths use; a libcurl rejecting it
// refuses the transfer. max-time parses to TIMEOUT_MS (155)
// milliseconds and applies only when the caller timeout is zero:
// an explicit caller timeout wins, and the low-speed fallback
// remains when neither supplies a deadline.
@(test)
test_apply_curlrc_oauth2_bearer_and_max_time :: proc(t: ^testing.T) {
	sync.mutex_lock(&fake_setopt_mutex)
	defer sync.mutex_unlock(&fake_setopt_mutex)
	api := Curl_API{easy_setopt = fake_easy_setopt}
	testing.expect_value(t, int(option.XOAUTH2_BEARER), 10220)
	testing.expect_value(t, int(option.TIMEOUT_MS), 155)
	cfg: Curlrc_Proxy
	parse_curlrc_proxy_into("oauth2-bearer = tok123\nmax-time = 2.5\n", &cfg)
	testing.expect(t, cfg.has_oauth2_bearer && cfg.oauth2_bearer == "tok123", "oauth2-bearer parsed")
	testing.expect(t, cfg.has_http_auth && cfg.http_auth == CURLAUTH_BEARER, "Bearer bit only, no Basic")
	testing.expect(t, cfg.has_max_time && cfg.max_time_ms == 2500, "max-time 2.5 parsed to 2500ms")
	fake_reject_enabled = false
	fake_bearer_seen = false
	fake_http_auth_seen = false
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg, "https://example.com/x"), "oauth2-bearer applies cleanly")
	testing.expect(t, fake_bearer_seen, "XOAUTH2_BEARER forwarded")
	testing.expect_value(t, string(fake_bearer_value[:fake_bearer_value_len]), "tok123")
	testing.expect(t, fake_http_auth_seen && fake_http_auth & CURLAUTH_BEARER != 0, "Bearer mask forwarded")
	testing.expect(t, fake_http_auth & CURLAUTH_BASIC == 0, "no Basic mask beside bearer")
	fake_reject_enabled = true
	fake_rejected_option = .XOAUTH2_BEARER
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg, "https://example.com/x"), "rejected XOAUTH2_BEARER must refuse")
	fake_reject_enabled = false
	// Deadline precedence, shared by single and parallel paths.
	fake_timeout_seen = false
	fake_timeout_ms_seen = false
	fake_low_speed_limit_seen = false
	fake_low_speed_time_seen = false
	apply_transfer_timeout(&api, nil, 0, cfg.max_time_ms, cfg.has_max_time)
	testing.expect(t, fake_timeout_ms_seen && fake_timeout_ms == 2500, "configured max-time applies at caller timeout 0")
	testing.expect(t, !fake_timeout_seen && !fake_low_speed_limit_seen && !fake_low_speed_time_seen, "no caller timeout or low-speed beside max-time")
	fake_timeout_ms_seen = false
	apply_transfer_timeout(&api, nil, 30, cfg.max_time_ms, cfg.has_max_time)
	testing.expect(t, fake_timeout_seen && fake_timeout == 30, "explicit caller timeout wins over max-time")
	testing.expect(t, !fake_timeout_ms_seen && !fake_low_speed_limit_seen && !fake_low_speed_time_seen, "max-time not applied beside caller timeout")
	fake_timeout_seen = false
	apply_transfer_timeout(&api, nil, 0, 0, false)
	testing.expect(t, fake_low_speed_limit_seen && fake_low_speed_limit == 1, "low-speed limit 1 in fallback")
	testing.expect(t, fake_low_speed_time_seen && fake_low_speed_time == 60, "low-speed time 60 in fallback")
	testing.expect(t, !fake_timeout_seen && !fake_timeout_ms_seen, "no deadline option in fallback")
	// Decimal conversion is exact, not binary-float truncated:
	// 1.001s is 1001ms (float multiplication gives 1000.999...),
	// while genuine sub-millisecond residue still truncates.
	cfg = {}
	parse_curlrc_proxy_into("max-time = 1.001\n", &cfg)
	testing.expect(t, cfg.has_max_time && cfg.max_time_ms == 1001, "max-time 1.001 parsed to 1001ms")
	cfg = {}
	parse_curlrc_proxy_into("max-time = 4.004\n", &cfg)
	testing.expect(t, cfg.has_max_time && cfg.max_time_ms == 4004, "max-time 4.004 parsed to 4004ms")
	cfg = {}
	parse_curlrc_proxy_into("max-time = 1.0019\n", &cfg)
	testing.expect(t, cfg.has_max_time && cfg.max_time_ms == 1001, "sub-millisecond residue truncates, not rounds")
	cfg = {}
	parse_curlrc_proxy_into("max-time = 1.0009\n", &cfg)
	testing.expect(t, cfg.has_max_time && cfg.max_time_ms == 1000, "1.0009 truncates to 1000ms")
	cfg = {}
	parse_curlrc_proxy_into("max-time = 2.5e-3\n", &cfg)
	testing.expect(t, cfg.has_max_time && cfg.max_time_ms == 2, "exponent form 2.5e-3 parsed to 2ms")
	cfg = {}
	parse_curlrc_proxy_into("max-time = 1e16\n", &cfg)
	testing.expect(t, cfg.invalid_max_time, "max-time beyond cap refused")
	// The short -m form maps to max-time too.
	cfg = {}
	parse_curlrc_proxy_into("-m 4\n", &cfg)
	testing.expect(t, cfg.has_max_time && cfg.max_time_ms == 4000, "-m short form parsed as max-time")
	// max-time = 0 clears an earlier value, as in the tool.
	cfg = {}
	parse_curlrc_proxy_into("max-time = 2\nmax-time = 0\n", &cfg)
	testing.expect(t, !cfg.has_max_time && !cfg.invalid_max_time, "max-time 0 clears the deadline")
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg, "https://example.com/x"), "cleared max-time applies cleanly")
	// Unparseable or negative max-time refuses; a later valid
	// value replaces it.
	cfg = {}
	parse_curlrc_proxy_into("max-time = abc\n", &cfg)
	testing.expect(t, cfg.invalid_max_time, "unparseable max-time flagged")
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg, "https://example.com/x"), "unparseable max-time must refuse")
	cfg = {}
	parse_curlrc_proxy_into("max-time = -1\n", &cfg)
	testing.expect(t, !apply_curlrc_config(&api, nil, &cfg, "https://example.com/x"), "negative max-time must refuse")
	cfg = {}
	parse_curlrc_proxy_into("max-time = abc\nmax-time = 3\n", &cfg)
	testing.expect(t, cfg.has_max_time && cfg.max_time_ms == 3000, "later valid max-time replaces invalid")
	testing.expect(t, apply_curlrc_config(&api, nil, &cfg, "https://example.com/x"), "replaced max-time applies cleanly")
}
