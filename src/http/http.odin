package http

import "core:c"
import "core:dynlib"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"

// In-process HTTP client backed by libcurl, loaded lazily on first network
// call via core:dynlib (dlopen). Non-network commands (`version`, `list`,
// `info`, `search`, `autoremove`, etc.) pay zero dynamic-linking overhead and
// never touch libcurl/OpenSSL/LDAP/SSH shared libraries at startup.
//
// C callbacks cannot rely on Odin's implicit `context`, so they use `proc "c"`
// and carry state explicitly through `outstream: rawptr`. File downloads write
// directly to a POSIX fd (zero per-chunk heap growth); in-memory fetches write
// into a caller-provided `[]u8` backing buffer.

// ── Minimal libcurl C ABI (mirrors vendor:curl) ──────────────────────────

CURL  :: struct {}
CURLM :: struct {}

slist :: struct {
	data: cstring,
	next: ^slist,
}

off_t :: i64

code :: enum c.int {
	E_OK = 0,
}

Mcode :: enum c.int {
	CALL_MULTI_PERFORM = -1,
	OK                 = 0,
}

MSG :: enum c.int {
	NONE = 0,
	DONE = 1,
}

Msg :: struct {
	msg:         MSG,
	easy_handle: ^CURL,
	data: struct #raw_union {
		whatever: rawptr,
		result:   code,
	},
}

OPTTYPE_LONG          :: 0
OPTTYPE_OBJECTPOINT   :: 10000
OPTTYPE_FUNCTIONPOINT :: 20000
OPTTYPE_OFF_T         :: 30000

option :: enum c.int {
	WRITEDATA       = OPTTYPE_OBJECTPOINT   + 1,
	URL             = OPTTYPE_OBJECTPOINT   + 2,
	WRITEFUNCTION   = OPTTYPE_FUNCTIONPOINT + 11,
	TIMEOUT         = OPTTYPE_LONG          + 13,
	TIMEOUT_MS      = OPTTYPE_LONG          + 155,
	USERAGENT        = OPTTYPE_OBJECTPOINT   + 18,
	LOW_SPEED_LIMIT  = OPTTYPE_LONG          + 19,
	LOW_SPEED_TIME   = OPTTYPE_LONG          + 20,
	HTTPHEADER       = OPTTYPE_OBJECTPOINT   + 23,
	HEADERDATA      = OPTTYPE_OBJECTPOINT   + 29,
	TIMECONDITION    = OPTTYPE_LONG          + 33,
	NOPROGRESS       = OPTTYPE_LONG          + 43,
	NOBODY           = OPTTYPE_LONG          + 44,
	FAILONERROR      = OPTTYPE_LONG          + 45,
	FOLLOWLOCATION   = OPTTYPE_LONG          + 52,
	XFERINFODATA     = OPTTYPE_OBJECTPOINT   + 57,
	CAINFO           = OPTTYPE_OBJECTPOINT   + 65,
	CAPATH           = OPTTYPE_OBJECTPOINT   + 97,
	MAXREDIRS        = OPTTYPE_LONG          + 68,
	CONNECTTIMEOUT   = OPTTYPE_LONG          + 78,
	HEADERFUNCTION   = OPTTYPE_FUNCTIONPOINT + 79,
	HTTP_VERSION     = OPTTYPE_LONG          + 84,
	NOSIGNAL         = OPTTYPE_LONG          + 99,
	ACCEPT_ENCODING  = OPTTYPE_OBJECTPOINT   + 102,
	XFERINFOFUNCTION = OPTTYPE_FUNCTIONPOINT + 219,
	TIMEVALUE_LARGE  = OPTTYPE_OFF_T         + 270,
	MAXFILESIZE_LARGE = OPTTYPE_OFF_T        + 117,
	PROXY            = OPTTYPE_OBJECTPOINT   + 4,
	USERPWD          = OPTTYPE_OBJECTPOINT   + 5,
	PROXYUSERPWD     = OPTTYPE_OBJECTPOINT   + 6,
	HTTPPROXYTUNNEL  = OPTTYPE_LONG          + 61,
	PROXYTYPE        = OPTTYPE_LONG          + 101,
	PROXYAUTH        = OPTTYPE_LONG          + 111,
	NOPROXY          = OPTTYPE_OBJECTPOINT   + 177,
	PROXYHEADER      = OPTTYPE_OBJECTPOINT   + 228,
	PRE_PROXY        = OPTTYPE_OBJECTPOINT   + 262,
	PROXY_CAINFO     = OPTTYPE_OBJECTPOINT   + 246,
	PROXY_CAPATH     = OPTTYPE_OBJECTPOINT   + 247,
	SSLCERT          = OPTTYPE_OBJECTPOINT   + 25,
	KEYPASSWD        = OPTTYPE_OBJECTPOINT   + 26,
	SSLCERTTYPE      = OPTTYPE_OBJECTPOINT   + 86,
	SSLKEY           = OPTTYPE_OBJECTPOINT   + 87,
	SSLKEYTYPE       = OPTTYPE_OBJECTPOINT   + 88,
	HTTPAUTH         = OPTTYPE_LONG          + 107,
	NETRC            = OPTTYPE_LONG          + 51,
	NETRC_FILE       = OPTTYPE_OBJECTPOINT   + 118,
	COOKIE           = OPTTYPE_OBJECTPOINT   + 22,
	COOKIEFILE       = OPTTYPE_OBJECTPOINT   + 31,
	COOKIEJAR        = OPTTYPE_OBJECTPOINT   + 82,
	PINNEDPUBLICKEY  = OPTTYPE_OBJECTPOINT   + 230,
	PROXY_PINNEDPUBLICKEY = OPTTYPE_OBJECTPOINT + 263,
	PROTOCOLS_STR    = OPTTYPE_OBJECTPOINT   + 318,
	REDIR_PROTOCOLS_STR = OPTTYPE_OBJECTPOINT + 319,
	// Legacy protocol-mask options, deprecated in 7.85 in favour
	// of the _STR forms above but the only restriction older
	// libcurl (e.g. Ubuntu 22.04's 7.81) accepts.
	PROTOCOLS        = OPTTYPE_LONG          + 181,
	REDIR_PROTOCOLS  = OPTTYPE_LONG          + 182,
	USE_SSL          = OPTTYPE_LONG          + 119,
	// TLS version floor/ceiling (`tlsv1*`/`tls-max`), encoded
	// as CURL_SSLVERSION_* (floor in the low bits, ceiling
	// shifted << 16). Number from curl.h.
	SSLVERSION       = OPTTYPE_LONG          + 32,
	// OCSP-stapling verification (`cert-status`) and CRL
	// revocation lists (`crlfile`/`proxy-crlfile`); numbers
	// from curl.h (CRLFILE/PROXY_CRLFILE are STRINGPOINT,
	// i.e. OBJECTPOINT).
	SSL_VERIFYSTATUS = OPTTYPE_LONG          + 232,
	CRLFILE          = OPTTYPE_OBJECTPOINT   + 169,
	PROXY_CRLFILE    = OPTTYPE_OBJECTPOINT   + 260,
	// HTTPS-proxy client certificate (`proxy-cert`/`proxy-key`
	// and types/password), separate from the origin SSLCERT
	// family above: an HTTPS proxy requiring mutual TLS rejects
	// the transfer without them. Numbers from curl.h.
	PROXY_SSLCERT     = OPTTYPE_OBJECTPOINT  + 254,
	PROXY_SSLCERTTYPE = OPTTYPE_OBJECTPOINT  + 255,
	PROXY_SSLKEY      = OPTTYPE_OBJECTPOINT  + 256,
	PROXY_SSLKEYTYPE  = OPTTYPE_OBJECTPOINT  + 257,
	PROXY_KEYPASSWD   = OPTTYPE_OBJECTPOINT  + 258,
	// Cipher restrictions (`ciphers`/`tls13-ciphers`/
	// `proxy-ciphers`/`proxy-tls13-ciphers`): origin TLS
	// <=1.2, origin TLS 1.3, HTTPS-proxy TLS <=1.2, and
	// HTTPS-proxy TLS 1.3 lists. Numbers from curl.h.
	SSL_CIPHER_LIST       = OPTTYPE_OBJECTPOINT + 83,
	PROXY_SSL_CIPHER_LIST = OPTTYPE_OBJECTPOINT + 259,
	TLS13_CIPHERS         = OPTTYPE_OBJECTPOINT + 276,
	PROXY_TLS13_CIPHERS   = OPTTYPE_OBJECTPOINT + 277,
	// HTTPS-proxy TLS version floor (`proxy-tlsv1`), separate
	// from the origin SSLVERSION above. Number from curl.h.
	PROXY_SSLVERSION  = OPTTYPE_LONG         + 250,
	// HSTS cache (`hsts = <file>`): without forwarding, an HTTP
	// URL the configured cache would upgrade to HTTPS instead
	// sends forwarded origin credentials in plaintext.
	HSTS_CTRL         = OPTTYPE_LONG         + 299,
	HSTS              = OPTTYPE_OBJECTPOINT  + 300,
	// Default protocol for scheme-less URLs (`proto-default`),
	// forwarded as CURLOPT_DEFAULT_PROTOCOL. Number from curl.h.
	DEFAULT_PROTOCOL  = OPTTYPE_OBJECTPOINT  + 238,
	// SSH host-key verification for sftp/scp sources: without a
	// known-hosts file or a host-key pin, libcurl accepts any
	// host key, so an impersonated source server receives the
	// forwarded credentials before checksum verification.
	// Numbers from curl.h.
	AWS_SIGV4                  = OPTTYPE_OBJECTPOINT + 305,
	XOAUTH2_BEARER             = OPTTYPE_OBJECTPOINT + 220,
	SSH_PRIVATE_KEYFILE        = OPTTYPE_OBJECTPOINT + 153,
	SSH_KNOWNHOSTS             = OPTTYPE_OBJECTPOINT + 183,
	SSH_HOST_PUBLIC_KEY_MD5    = OPTTYPE_OBJECTPOINT + 162,
	SSH_HOST_PUBLIC_KEY_SHA256 = OPTTYPE_OBJECTPOINT + 311,
}

INFO_LONG  :: 0x200000
INFO_SLIST :: 0x400000

INFO :: enum c.int {
	RESPONSE_CODE   = INFO_LONG  + 2,
	CONDITION_UNMET = INFO_LONG  + 35,
	COOKIELIST      = INFO_SLIST + 28,
}

HTTP_VERSION_2TLS   :: 4
TIMECOND_IFMODSINCE :: 1
CURL_GLOBAL_DEFAULT :: c.long(3)
MAX_PARALLEL_WINDOW :: 50

// ── Lazy libcurl loader ──────────────────────────────────────────────────

Curl_API :: struct {
	global_init:         proc "c" (flags: c.long) -> code,
	easy_init:           proc "c" () -> ^CURL,
	easy_reset:          proc "c" (handle: ^CURL),
	easy_cleanup:        proc "c" (handle: ^CURL),
	easy_setopt:         proc "c" (handle: ^CURL, opt: option, #c_vararg args: ..any) -> code,
	easy_perform:        proc "c" (handle: ^CURL) -> code,
	easy_getinfo:        proc "c" (handle: ^CURL, info: INFO, #c_vararg args: ..any) -> code,
	slist_append:        proc "c" (list: ^slist, str: cstring) -> ^slist,
	slist_free_all:      proc "c" (list: ^slist),
	multi_init:          proc "c" () -> ^CURLM,
	multi_cleanup:       proc "c" (multi: ^CURLM) -> Mcode,
	multi_add_handle:    proc "c" (multi: ^CURLM, easy: ^CURL) -> Mcode,
	multi_remove_handle: proc "c" (multi: ^CURLM, easy: ^CURL) -> Mcode,
	multi_perform:       proc "c" (multi: ^CURLM, running: ^c.int) -> Mcode,
	multi_poll:          proc "c" (multi: ^CURLM, extra_fds: rawptr, extra_nfds: c.uint, timeout_ms: c.int, ret: ^c.int) -> Mcode,
	multi_info_read:     proc "c" (multi: ^CURLM, msgs_in_queue: ^c.int) -> ^Msg,
}

@(private)
g_curl_mu: sync.Mutex
@(private)
g_curl_loaded: bool
@(private)
g_curl_ok: bool
@(private)
g_curl_lib: dynlib.Library
@(private)
g_curl: Curl_API

@(private)
ensure_curl :: proc() -> (^Curl_API, bool) {
	sync.guard(&g_curl_mu)
	if g_curl_loaded {
		return &g_curl, g_curl_ok
	}
	defer { g_curl_loaded = true }

	when ODIN_OS == .Darwin {
		// ponytail: restrict lookup to trusted system/Homebrew paths; add other trusted absolute prefixes here rather than a bare name that searches the working directory.
		candidates := []string{"/usr/lib/libcurl.4.dylib", "/opt/homebrew/lib/libcurl.dylib", "/usr/local/lib/libcurl.dylib"}
	} else {
		candidates := []string{"libcurl.so.4", "libcurl.so"}
	}

	lib: dynlib.Library
	loaded := false
	for name in candidates {
		if l, ok := dynlib.load_library(name); ok {
			lib = l
			loaded = true
			break
		}
	}
	if !loaded {
		fmt.eprintf("Error: failed to load libcurl: %s\n", dynlib.last_error())
		return nil, false
	}

	load_sym :: proc(l: dynlib.Library, name: string, $T: typeid) -> (T, bool) {
		p, ok := dynlib.symbol_address(l, name)
		if !ok || p == nil {
			return nil, false
		}
		return cast(T)p, true
	}

	ok: bool
	if g_curl.global_init, ok         = load_sym(lib, "curl_global_init",         type_of(g_curl.global_init));         !ok do return nil, false
	if g_curl.easy_init, ok           = load_sym(lib, "curl_easy_init",           type_of(g_curl.easy_init));           !ok do return nil, false
	if g_curl.easy_cleanup, ok        = load_sym(lib, "curl_easy_cleanup",        type_of(g_curl.easy_cleanup));        !ok do return nil, false
	if g_curl.easy_setopt, ok         = load_sym(lib, "curl_easy_setopt",         type_of(g_curl.easy_setopt));         !ok do return nil, false
	if g_curl.easy_perform, ok        = load_sym(lib, "curl_easy_perform",        type_of(g_curl.easy_perform));        !ok do return nil, false
	if g_curl.easy_getinfo, ok        = load_sym(lib, "curl_easy_getinfo",        type_of(g_curl.easy_getinfo));        !ok do return nil, false
	if g_curl.slist_append, ok        = load_sym(lib, "curl_slist_append",        type_of(g_curl.slist_append));        !ok do return nil, false
	if g_curl.slist_free_all, ok      = load_sym(lib, "curl_slist_free_all",      type_of(g_curl.slist_free_all));      !ok do return nil, false
	if g_curl.multi_init, ok          = load_sym(lib, "curl_multi_init",          type_of(g_curl.multi_init));          !ok do return nil, false
	if g_curl.multi_cleanup, ok       = load_sym(lib, "curl_multi_cleanup",       type_of(g_curl.multi_cleanup));       !ok do return nil, false
	if g_curl.multi_add_handle, ok    = load_sym(lib, "curl_multi_add_handle",    type_of(g_curl.multi_add_handle));    !ok do return nil, false
	if g_curl.multi_remove_handle, ok = load_sym(lib, "curl_multi_remove_handle", type_of(g_curl.multi_remove_handle)); !ok do return nil, false
	if g_curl.multi_perform, ok       = load_sym(lib, "curl_multi_perform",       type_of(g_curl.multi_perform));       !ok do return nil, false
	if g_curl.multi_info_read, ok     = load_sym(lib, "curl_multi_info_read",     type_of(g_curl.multi_info_read));     !ok do return nil, false
	// curl_multi_poll was added in libcurl 7.66.0; keep it optional so older
	// hosts still support single-file downloads and HEAD requests.
	if mp, mp_ok := load_sym(lib, "curl_multi_poll", type_of(g_curl.multi_poll)); mp_ok {
		g_curl.multi_poll = mp
	}
	if er, er_ok := load_sym(lib, "curl_easy_reset", type_of(g_curl.easy_reset)); er_ok {
		g_curl.easy_reset = er
	}

	if g_curl.global_init(CURL_GLOBAL_DEFAULT) != .E_OK {
		return nil, false
	}

	g_curl_lib = lib
	g_curl_ok = true
	return &g_curl, true
}

// ── Streaming callbacks ──────────────────────────────────────────────────

file_sink_state :: struct {
	fd: posix.FD,
}

write_to_file_cb :: proc "c" (buffer: [^]byte, size: c.size_t, nitems: c.size_t, outstream: rawptr) -> c.size_t {
	ss := cast(^file_sink_state)outstream
	total := size * nitems
	if total == 0 {
		return 0
	}
	remaining := total
	ptr := buffer
	for remaining > 0 {
		n := posix.write(ss.fd, ptr, c.size_t(remaining))
		if n < 0 {
			return 0 // write error: abort transfer
		}
		remaining -= uint(n)
		ptr = ptr[n:]
	}
	return total
}

buffer_sink_state :: struct {
	buf: []u8,
	n:   int,
}

write_to_buffer_cb :: proc "c" (buffer: [^]byte, size: c.size_t, nitems: c.size_t, outstream: rawptr) -> c.size_t {
	ss := cast(^buffer_sink_state)outstream
	total := size * nitems
	if total == 0 {
		return 0
	}
	if ss.n + int(total) > len(ss.buf) {
		return 0 // buffer too small: abort
	}
	copy(ss.buf[ss.n:], buffer[:total])
	ss.n += int(total)
	return total
}

write_discard_cb :: proc "c" (_buffer: [^]byte, size: c.size_t, nitems: c.size_t, _outstream: rawptr) -> c.size_t {
	return size * nitems
}

// ── Helpers ──────────────────────────────────────────────────────────────

build_headers_slist :: proc(api: ^Curl_API, headers: []string) -> (^slist, bool) {
	list: ^slist = nil
	for hdr in headers {
		cstr, err := strings.clone_to_cstring(hdr, context.allocator)
		if err != nil {
			if list != nil do api.slist_free_all(list)
			return nil, false
		}
		next := api.slist_append(list, cstr)
		delete(cstr, context.allocator)
		if next == nil {
			if list != nil do api.slist_free_all(list)
			return nil, false
		}
		list = next
	}
	return list, true
}

// ca_bundle_from_env picks the CA bundle the previous curl-CLI download
// paths would have used: CURL_CA_BUNDLE is a curl-tool variable libcurl
// itself ignores, and SSL_CERT_FILE is honoured only by some TLS
// backends, so both must reach CURLOPT_CAINFO explicitly or downloads
// behind a custom issuer fail verification after the move in-process.
// CURL_CA_BUNDLE wins, matching the curl tool. Pure for tests.
ca_bundle_from_env :: proc(curl_ca_bundle, ssl_cert_file: string) -> string {
	if len(curl_ca_bundle) > 0 {
		return curl_ca_bundle
	}
	return ssl_cert_file
}

// ca_path_from_env picks the CA directory to forward as CURLOPT_CAPATH.
// SSL_CERT_DIR is honoured only by some TLS backends, and setting
// CAINFO can suppress a backend's default directory lookup, so the
// directory must be forwarded explicitly alongside any bundle or
// certificates trusted only through it fail verification. Pure.
ca_path_from_env :: proc(ssl_cert_dir: string) -> string {
	return ssl_cert_dir
}

@(private)
apply_ca_bundle :: proc(api: ^Curl_API, h: ^CURL) {
	bundle := ca_bundle_from_env(
		os.get_env("CURL_CA_BUNDLE", context.temp_allocator),
		os.get_env("SSL_CERT_FILE", context.temp_allocator),
	)
	if len(bundle) > 0 {
		bundle_c, err := strings.clone_to_cstring(bundle, context.allocator)
		if err == nil {
			api.easy_setopt(h, .CAINFO, bundle_c)
			delete(bundle_c, context.allocator)
		}
	}
	ca_path := ca_path_from_env(os.get_env("SSL_CERT_DIR", context.temp_allocator))
	if len(ca_path) > 0 {
		ca_path_c, err := strings.clone_to_cstring(ca_path, context.allocator)
		if err == nil {
			api.easy_setopt(h, .CAPATH, ca_path_c)
			delete(ca_path_c, context.allocator)
		}
	}
}

// Curlrc_Proxy carries the proxy and CA settings a `.curlrc`
// configured for the curl tool. Libcurl does not read `.curlrc`, so
// without forwarding these, downloads that previously went through a
// curlrc-only proxy (the curl subprocess read the file) silently go
// direct and fail on networks that require that proxy, and a custom
// issuer named only by cacert/capath (or, for an HTTPS proxy,
// proxy-cacert/proxy-capath) fails verification. Proxy
// environment variables need no forwarding: libcurl reads them itself
// when CURLOPT_PROXY is unset, and an explicit curlrc proxy (even an
// empty one, which disables proxying) overrides them, matching the
// curl tool. The same precedence applies to CA settings: an explicit
// curlrc cacert/capath overrides the env-derived CAINFO/CAPATH from
// apply_ca_bundle (CURL_CA_BUNDLE is only the curl tool's fallback
// when no cacert is configured, and it does not read SSL_CERT_FILE /
// SSL_CERT_DIR at all), so apply_curlrc_proxy runs after
// apply_ca_bundle at both call sites.
Curlrc_Proxy :: struct {
	proxy:           string,
	has_proxy:       bool,
	proxy_type:      c.long, // CURLOPT_PROXYTYPE, when has_proxy_type
	has_proxy_type:  bool,
	noproxy:         string,
	has_noproxy:     bool,
	proxy_user:      string,
	has_proxy_user:  bool,
	// Origin credentials (`user`/`-u`), forwarded as
	// CURLOPT_USERPWD, separate from proxy_user above.
	user:            string,
	has_user:        bool,
	// Origin authentication method (`basic`/`digest`/`negotiate`/
	// `ntlm`/`anyauth`), forwarded as CURLOPT_HTTPAUTH. Without
	// it, USERPWD defaults to Basic, so a Digest-only origin
	// configured in .curlrc rejects the transfer.
	http_auth:       c.long,
	has_http_auth:   bool,
	// AWS SigV4 signing (`aws-sigv4 = provider1[:provider2[:region[:service]]]`),
	// forwarded as CURLOPT_AWS_SIGV4 with the CURLAUTH_AWS_SIGV4
	// bit added to the HTTPAUTH mask, as in the curl tool.
	// Without forwarding, `user = ACCESS:SECRET` beside it went
	// out as Basic credentials — the signing secret itself sent
	// to the origin as a password. An empty provider (bare
	// `aws-sigv4`, `aws-sigv4 = ""`, or a leading colon) is
	// invalid_aws_sigv4: the tool errors on it, and apply
	// refuses rather than sign with a guessed provider or fall
	// back to Basic. A later valid value clears the flag.
	aws_sigv4:         string,
	has_aws_sigv4:     bool,
	invalid_aws_sigv4: bool,
	// OAuth 2.0 bearer token (`oauth2-bearer`), forwarded as
	// CURLOPT_XOAUTH2_BEARER with the CURLAUTH_BEARER bit added
	// to the HTTPAUTH mask, as in the curl tool. Without
	// forwarding, an endpoint requiring the configured token
	// rejects the download unauthenticated. The token forwards
	// verbatim, empty included, as the tool emits it.
	oauth2_bearer:     string,
	has_oauth2_bearer: bool,
	// Cookie authentication (`cookie`/`-b`): a value containing
	// '=' is a literal cookie string forwarded as
	// CURLOPT_COOKIE (repeated literals join with ';', as in
	// the curl tool); any other value names a cookie file
	// forwarded as CURLOPT_COOKIEFILE, each file in order
	// (an empty value enables the cookie engine). Without
	// forwarding, an archive endpoint requiring the configured
	// session cookie receives an unauthenticated request.
	cookie:         string,
	has_cookie:     bool,
	cookie_files:   [dynamic]string,
	// Cookie jar output (`cookie-jar`/`-c`), forwarded as
	// CURLOPT_COOKIEJAR. When no cookie file is configured, an
	// empty CURLOPT_COOKIEFILE enables libcurl's cookie engine
	// so Set-Cookie headers on responses and redirects are
	// captured and written out.
	cookie_jar:     string,
	has_cookie_jar: bool,
	max_filesize:         i64,
	has_max_filesize:     bool,
	invalid_max_filesize: bool,
	// Protocol restrictions (`proto`/`proto-redir`), expanded to
	// the explicit comma-separated list CURLOPT_PROTOCOLS_STR /
	// CURLOPT_REDIR_PROTOCOLS_STR accept (libcurl rejects the
	// curl-tool `=https`/`-http` modifier syntax). Without
	// forwarding, an HTTPS-only .curlrc policy is silently
	// dropped and HTTP sources/redirects proceed, sending any
	// forwarded USERPWD in cleartext.
	proto:           string,
	has_proto:       bool,
	proto_redir:     string,
	has_proto_redir: bool,
	// Default protocol for scheme-less URLs (`proto-default`),
	// forwarded as CURLOPT_DEFAULT_PROTOCOL. Without it libcurl
	// guesses HTTP for a scheme-less source, sending any
	// forwarded USERPWD in cleartext where the curl tool with
	// `proto-default = https` used HTTPS.
	proto_default:     string,
	has_proto_default: bool,
	// Required TLS for cleartext-capable schemes (`ssl-reqd`),
	// forwarded as CURLOPT_USE_SSL=CURLUSESSL_ALL. Without it an
	// FTP source can refuse TLS and still receive the forwarded
	// USERPWD password in plaintext, where the curl tool with
	// ssl-reqd aborted before sending it. has_ssl_reqd stays set
	// when a later no-ssl-reqd clears the requirement, so the
	// explicit disable is forwarded too. The toggle is
	// presence-only in the curl tool: a valued form
	// (`ssl-reqd = false`) is trailing garbage it warns about
	// (newer curl aborts), never a disable, so it sets
	// invalid_ssl_reqd and apply refuses the transfer rather
	// than forwarding CURLUSESSL_NONE and sending forwarded
	// FTP credentials in plaintext. A later bare toggle clears
	// the invalid flag, like invalid_max_redirs.
	ssl_reqd:         bool,
	has_ssl_reqd:     bool,
	invalid_ssl_reqd: bool,
	// Certificate-status (OCSP-stapling) verification
	// (`cert-status`), forwarded as CURLOPT_SSL_VERIFYSTATUS.
	// Without it a revoked certificate whose status response
	// the curl tool would have rejected is accepted.
	// has_cert_status stays set when a later no-cert-status
	// clears it, like ssl_reqd above. Presence-only like
	// ssl-reqd: a valued form sets invalid_cert_status and
	// apply refuses instead of disabling the status check.
	cert_status:         bool,
	has_cert_status:     bool,
	invalid_cert_status: bool,
	// invalid_auth_toggle: a valued auth toggle such as
	// `proxy-digest = false` or `digest = false` is invalid in
	// the curl tool (presence-only, never a boolean); apply
	// refuses rather than silently leaving Basic auth enabled.
	invalid_auth_toggle: bool,
	// TLS version floor/ceiling (`tlsv1`/`-1`, `tlsv1.0` ..
	// `tlsv1.3`, `tls-max`), forwarded as CURLOPT_SSLVERSION
	// with the CURL_SSLVERSION_* encoding (floor in the low
	// bits, ceiling << 16), so a later floor preserves an
	// earlier ceiling and vice versa, as in the curl tool.
	// Without it a configured TLS 1.2/1.3 floor (or a tls-max
	// ceiling) is silently dropped and the transfer negotiates
	// whatever libcurl defaults allow. An untranslatable
	// tls-max value sets invalid_ssl_version and apply refuses
	// the transfer rather than negotiate outside the configured
	// bounds; a later valid tls-max clears it.
	ssl_version:         c.long,
	has_ssl_version:     bool,
	invalid_ssl_version: bool,
	// HTTPS-proxy TLS version floor (`proxy-tlsv1`, the only
	// proxy spelling the curl tool has), forwarded as
	// CURLOPT_PROXY_SSLVERSION, separate from the origin
	// floor above.
	proxy_ssl_version:     c.long,
	has_proxy_ssl_version: bool,
	// Cipher restrictions (`ciphers` for TLS <=1.2,
	// `tls13-ciphers` for TLS 1.3, `proxy-ciphers` and
	// `proxy-tls13-ciphers` for the HTTPS-proxy connection),
	// forwarded as CURLOPT_SSL_CIPHER_LIST /
	// CURLOPT_TLS13_CIPHERS / CURLOPT_PROXY_SSL_CIPHER_LIST /
	// CURLOPT_PROXY_TLS13_CIPHERS. Without forwarding, a
	// suite the operator excluded can be negotiated when
	// libcurl's defaults permit it; the TLS version bounds
	// above do not enforce cipher policy.
	ciphers:           string,
	has_ciphers:       bool,
	tls13_ciphers:     string,
	has_tls13_ciphers: bool,
	proxy_ciphers:        string,
	has_proxy_ciphers:    bool,
	proxy_tls13_ciphers:     string,
	has_proxy_tls13_ciphers: bool,
	// Redirect limit (`max-redirs`), forwarded verbatim as
	// CURLOPT_MAXREDIRS (0 refuses redirects, -1 is libcurl's
	// unlimited): an explicitly configured limit wins over
	// ubrew's default cap of 50, stricter or looser. An
	// unparseable or < -1 value sets invalid_max_redirs and
	// apply refuses the transfer rather than silently running
	// with the default cap; a later valid value clears it.
	max_redirs:         c.long,
	has_max_redirs:     bool,
	invalid_max_redirs: bool,
	// Overall transfer deadline (`max-time`, seconds, fractional
	// allowed), forwarded as CURLOPT_TIMEOUT_MS when the caller
	// leaves its own timeout at zero: an explicit caller timeout
	// wins, and the low-speed stall fallback applies only when
	// neither supplies a deadline (see apply_transfer_timeout).
	// `max-time = 0` clears an earlier value, as in the curl
	// tool; an unparseable or negative value sets
	// invalid_max_time and apply refuses the transfer rather
	// than run past a deadline the operator tried to configure.
	// A later valid value clears the flag.
	max_time_ms:      c.long,
	has_max_time:     bool,
	invalid_max_time: bool,
	preproxy:        string,
	has_preproxy:    bool,
	proxytunnel:     bool,
	has_proxytunnel: bool,
	proxy_auth:      c.long, // CURLOPT_PROXYAUTH mask, when has_proxy_auth
	has_proxy_auth:  bool,
	// proxy_auth_methods: every proxy-* method currently enabled,
	// so a later no-proxy-* exclusion can drop one and the
	// selection recomputes from what remains (proxy-anyauth then
	// no-proxy-basic keeps ANY in the curl tool, while
	// proxy-digest then no-proxy-digest selects nothing).
	proxy_auth_methods: c.long,
	proxy_headers:   [dynamic]string,
	// Origin headers (`header`/`-H`), merged ahead of the
	// caller-supplied headers on both transfer paths: the curl
	// tool sent them on every download, so dropping them breaks
	// authenticated archive endpoints (401) that relied on them.
	headers:         [dynamic]string,
	// invalid_header_file: a `header`/`proxy-header` value of
	// the form `@path` named a file that could not be read
	// during config loading (see append_curlrc_header). The
	// curl tool expands such a file into one header per line;
	// proceeding without those headers could send the transfer
	// unauthenticated (or to the proxy without its auth header)
	// where the tool sent them, so apply refuses the transfer.
	// Sticky: headers accumulate and no later option removes
	// one, so a later readable header does not clear it.
	invalid_header_file: bool,
	// Netrc credentials (`netrc`/`netrc-optional`/`netrc-file`):
	// libcurl ignores netrc by default, so the mode (required vs
	// optional) and any configured credential-file path must be
	// forwarded or origins requiring those credentials fail.
	netrc:           c.long, // derived CURLOPT_NETRC mode, when has_netrc
	has_netrc:       bool,
	netrc_required:  bool,
	netrc_optional:  bool,
	netrc_file:      string,
	has_netrc_file:  bool,
	cacert:           string,
	has_cacert:       bool,
	capath:           string,
	has_capath:       bool,
	proxy_cacert:     string,
	has_proxy_cacert: bool,
	proxy_capath:     string,
	has_proxy_capath: bool,
	// CRL revocation lists (`crlfile`/`proxy-crlfile`),
	// forwarded as CURLOPT_CRLFILE/CURLOPT_PROXY_CRLFILE:
	// without them a certificate revoked in the configured
	// CRL is accepted. As in the curl tool, crlfile also
	// covers the proxy connection unless proxy-crlfile is
	// configured explicitly (an empty proxy-crlfile clears
	// just the proxy list).
	crlfile:           string,
	has_crlfile:       bool,
	proxy_crlfile:     string,
	has_proxy_crlfile: bool,
	// Client-certificate settings for mutual TLS: cert/key (and
	// their types) named only in .curlrc must reach the transfer,
	// as they did when downloads ran the curl tool. key_passwd is
	// shared by `pass` and the password half of `cert file:pass`,
	// later option winning, as in the curl tool.
	cert:            string,
	has_cert:        bool,
	cert_type:       string,
	has_cert_type:   bool,
	// cert_type_implicit: cert_type is the ENG a PKCS#11 cert
	// URI selected, not an explicit cert-type; a later file
	// cert drops it, an explicit cert-type replaces it.
	cert_type_implicit: bool,
	key:             string,
	has_key:         bool,
	key_type:        string,
	has_key_type:    bool,
	key_passwd:      string,
	has_key_passwd:  bool,
	// Public-key pin (`pinnedpubkey`), forwarded as
	// CURLOPT_PINNEDPUBLICKEY: without it an endpoint with an
	// otherwise-valid certificate the pin rejects supplies
	// responses the curl tool would have refused.
	pinned_pubkey:     string,
	has_pinned_pubkey: bool,
	// Proxy public-key pin (`proxy-pinnedpubkey`), forwarded as
	// CURLOPT_PROXY_PINNEDPUBLICKEY: the origin pin above does
	// not cover the proxy connection, so dropping this lets a
	// proxy with an otherwise-valid certificate but a different
	// key receive Proxy-Authorization credentials the curl tool
	// would have withheld.
	proxy_pinned_pubkey:     string,
	has_proxy_pinned_pubkey: bool,
	// HTTPS-proxy client-certificate settings (`proxy-cert`/
	// `proxy-key`, their types, and `proxy-pass` / the password
	// half of `proxy-cert file:pass`), forwarded as the
	// CURLOPT_PROXY_SSL* family, separate from the origin
	// cert/key above so proxy credentials apply only to the
	// proxy connection.
	proxy_cert:            string,
	has_proxy_cert:        bool,
	proxy_cert_type:       string,
	has_proxy_cert_type:   bool,
	proxy_cert_type_implicit: bool, // as cert_type_implicit
	proxy_key:             string,
	has_proxy_key:         bool,
	proxy_key_type:        string,
	has_proxy_key_type:    bool,
	proxy_key_passwd:      string,
	has_proxy_key_passwd:  bool,
	// HSTS cache file (`hsts`), forwarded as CURLOPT_HSTS with
	// CURLOPT_HSTS_CTRL=CURLHSTS_ENABLE: the curl tool upgraded
	// an HTTP URL with a matching unexpired cache entry to
	// HTTPS before sending forwarded origin credentials.
	// has_hsts is enablement, separate from the filename:
	// `hsts = ""` enables in-memory HSTS (no cache file), while
	// `no-hsts` disables it.
	hsts:     string,
	has_hsts: bool,
	// SSH host-key verification (`knownhosts`, `hostpubmd5`,
	// `hostpubsha256`), forwarded for sftp/scp sources as
	// CURLOPT_SSH_KNOWNHOSTS / CURLOPT_SSH_HOST_PUBLIC_KEY_*.
	// Without forwarding (or the ~/.ssh/known_hosts default
	// apply_curlrc_config supplies), libcurl verifies no host
	// key and an impersonated source receives the forwarded
	// credentials. An explicitly empty knownhosts clears the
	// file, as in the curl tool; apply then refuses an SSH
	// source with no pin rather than fall back to the default
	// the operator cleared.
	// borrowed_proxy_list is the refcounted proxy-header slist
	// apply_curlrc_config set on the handle (see
	// proxy_header_list); the transfer path that owns the
	// handle releases it with proxy_header_release after the
	// transfer. Not configuration: parse never sets it.
	borrowed_proxy_list: ^slist,
	known_hosts:         string,
	has_known_hosts:     bool,
	host_pub_md5:        string,
	has_host_pub_md5:    bool,
	host_pub_sha256:     string,
	has_host_pub_sha256: bool,
}

// CURLAUTH_* / CURLPROXY_* values from curl.h.
CURLAUTH_BASIC     :: c.long(1 << 0)
CURLAUTH_DIGEST    :: c.long(1 << 1)
CURLAUTH_NEGOTIATE :: c.long(1 << 2)
CURLAUTH_NTLM      :: c.long(1 << 3)
CURLAUTH_DIGEST_IE :: c.long(1 << 4)
CURLAUTH_NTLM_WB   :: c.long(1 << 5)
CURLAUTH_BEARER    :: c.long(1 << 6)
CURLAUTH_AWS_SIGV4 :: c.long(1 << 7)
// Added in libcurl 8.22.0; the bit is excluded from
// CURLAUTH_ANY below whether or not the loaded libcurl
// knows it.
CURLAUTH_HTTPSIG   :: c.long(1 << 8)
// CURLAUTH_ANY is every bit except DIGEST_IE and HTTPSIG in
// curl.h ((~(CURLAUTH_DIGEST_IE | CURLAUTH_HTTPSIG)) &
// 0xffffffff): forwarding bit 4 would enable the
// IE-flavoured Digest variant, and bit 8 the HTTP Message
// Signatures method, neither of which the curl tool's
// anyauth/proxy-anyauth ever selects.
CURLAUTH_ANY       :: c.long(~u32(CURLAUTH_DIGEST_IE | CURLAUTH_HTTPSIG))
CURLPROXY_HTTP_1_0 :: c.long(1)
// CURL_NETRC_* values from curl.h.
CURL_NETRC_IGNORED  :: c.long(0)
CURL_NETRC_OPTIONAL :: c.long(1)
CURL_NETRC_REQUIRED :: c.long(2)
// CURLUSESSL_* values from curl.h.
CURLUSESSL_NONE :: c.long(0)
CURLUSESSL_ALL  :: c.long(3)
// CURLHSTS_* values from curl.h.
CURLHSTS_ENABLE :: c.long(1 << 0)
// CURL_SSLVERSION_* values from curl.h. The tls-max ceiling is
// the same enumeration shifted << 16 (CURL_SSLVERSION_MAX_*),
// with `default` encoding as 1 << 16, not 0.
CURL_SSLVERSION_TLSv1       :: c.long(1)
CURL_SSLVERSION_TLSv1_0     :: c.long(4)
CURL_SSLVERSION_TLSv1_1     :: c.long(5)
CURL_SSLVERSION_TLSv1_2     :: c.long(6)
CURL_SSLVERSION_TLSv1_3     :: c.long(7)
CURL_SSLVERSION_MAX_DEFAULT :: c.long(1 << 16)

// curlrc_unquote decodes a config value: double-quoted values process
// backslash escapes, single-quoted are literal, unquoted values stop
// at the first whitespace (curl's tokenization: a trailing comment
// after an unquoted proxy is not part of the URL). Quoted values keep
// their spaces. Temp-allocated when decoding changes the bytes.
@(private)
curlrc_unquote :: proc(value: string) -> string {
	v := strings.trim_space(value)
	if len(v) >= 2 && v[0] == '"' {
		builder := strings.builder_make(context.temp_allocator)
		i := 1
		for i < len(v) && v[i] != '"' {
			if v[i] == '\\' && i + 1 < len(v) {
				i += 1
				switch v[i] {
				case 'n':
					strings.write_byte(&builder, '\n')
				case 't':
					strings.write_byte(&builder, '\t')
				case 'r':
					strings.write_byte(&builder, '\r')
				case 'v':
					strings.write_byte(&builder, 0x0b)
				case:
					strings.write_byte(&builder, v[i])
				}
			} else {
				strings.write_byte(&builder, v[i])
			}
			i += 1
		}
		return strings.to_string(builder)
	}
	if len(v) >= 2 && v[0] == '\'' {
		if end := strings.index_byte(v[1:], '\''); end >= 0 {
			return v[1:1 + end]
		}
		return v[1:]
	}
	for i in 0 ..< len(v) {
		if v[i] == ' ' || v[i] == '\t' {
			return v[:i]
		}
	}
	return v
}

// curlrc_option splits one config line into option name and raw
// value. Accepts long names with or without `--`, short `-x`/`-U`/`-u`/`-p`/`-m`/`-1`
// forms, and whitespace/`=`/`:` separators. ok=false for blank,
// comment, and unparseable lines.
@(private)
curlrc_option :: proc(line: string) -> (name, value: string, ok: bool) {
	trimmed := strings.trim_space(line)
	if len(trimmed) == 0 || trimmed[0] == '#' {
		return "", "", false
	}
	rest := trimmed
	if strings.has_prefix(rest, "--") {
		rest = rest[2:]
	} else if rest[0] == '-' && len(rest) > 1 {
		// Short option: single letter, value glued or separated.
		switch rest[1] {
		case 'x':
			name = "proxy"
		case 'U':
			name = "proxy-user"
		case 'u':
			name = "user"
		case 'p':
			name = "proxytunnel"
		case 'K':
			name = "config"
		case 'E':
			name = "cert"
		case 'b':
			name = "cookie"
		case 'c':
			name = "cookie-jar"
		case 'H':
			name = "header"
		case 'm':
			name = "max-time"
		case 'n':
			name = "netrc"
		case '1':
			// `-1` is --tlsv1. `-2`/`-3` (sslv2/sslv3) stay
			// unparsed: the modern curl tool ignores those
			// instructions with a warning and negotiates its
			// default TLS, so forwarding them would diverge.
			name = "tlsv1"
		case:
			return "", "", false
		}
		return name, strings.trim_space(rest[2:]), true
	}
	i := 0
	for i < len(rest) {
		b := rest[i]
		if (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') ||
		   (b >= '0' && b <= '9') || b == '-' || b == '.' {
			i += 1
		} else {
			break
		}
	}
	if i == 0 {
		return "", "", false
	}
	name = rest[:i]
	rest = strings.trim_space(rest[i:])
	if len(rest) > 0 && (rest[0] == '=' || rest[0] == ':') {
		rest = strings.trim_space(rest[1:])
	}
	return name, rest, true
}

@(private)
curlrc_bool_value :: proc(value: string, default_value: bool) -> bool {
	v := strings.to_lower(curlrc_unquote(value), context.temp_allocator)
	switch v {
	case "":
		return default_value
	case "true", "yes", "on", "1":
		return true
	case "false", "no", "off", "0":
		return false
	}
	return default_value
}

// curlrc_all_protocols is the protocol universe the curl tool
// expands `proto` against (its default allowed set), in the order
// it emits. `proto-redir` defaults to the http/https/ftp/ftps
// subset libcurl allows on redirects.
@(private)
curlrc_all_protocols := [30]string{
	"dict", "file", "ftp", "ftps", "gopher", "gophers", "http",
	"https", "imap", "imaps", "ldap", "ldaps", "mqtt", "pop3",
	"pop3s", "rtmp", "rtmpe", "rtmps", "rtmpt", "rtmpte",
	"rtmpts", "rtsp", "scp", "sftp", "smb", "smbs", "smtp",
	"smtps", "telnet", "tftp",
}

// curlrc_expand_protocols expands one `proto`/`proto-redir` value
// the way the curl tool does, returning the explicit list libcurl's
// PROTOCOLS_STR options accept. Each occurrence starts from the
// default set (all protocols, or the redirect subset): a plain or
// `+name` entry enables, `-name` disables, `=name` first clears
// the set (so `=https` allows only HTTPS), and `all` names the
// whole universe. Unknown names are ignored, as in the tool. An
// empty result means nothing is allowed; the caller must refuse
// the transfer rather than forward an empty list libcurl rejects.
// Temp-allocated.
@(private)
curlrc_expand_protocols :: proc(value: string, redir: bool) -> string {
	universe := curlrc_all_protocols[:]
	allowed := make(map[string]bool, context.temp_allocator)
	for proto in universe {
		if !redir || proto == "http" || proto == "https" || proto == "ftp" || proto == "ftps" {
			allowed[proto] = true
		}
	}
	for entry in strings.split(value, ",", context.temp_allocator) {
		name := strings.to_lower(strings.trim_space(entry), context.temp_allocator)
		if len(name) == 0 {
			continue
		}
		op := byte('+')
		if name[0] == '+' || name[0] == '-' || name[0] == '=' {
			op = name[0]
			name = name[1:]
		}
		if op == '=' {
			clear(&allowed)
		}
		if name == "all" {
			for proto in universe {
				if op == '-' {
					delete_key(&allowed, proto)
				} else {
					allowed[proto] = true
				}
			}
			continue
		}
		known := false
		for proto in universe {
			if proto == name {
				known = true
				break
			}
		}
		if !known {
			continue
		}
		if op == '-' {
			delete_key(&allowed, name)
		} else {
			allowed[name] = true
		}
	}
	parts := make([dynamic]string, context.temp_allocator)
	for proto in universe {
		if allowed[proto] {
			append(&parts, proto)
		}
	}
	return strings.join(parts[:], ",", context.temp_allocator)
}

// curlrc_protocol_mask maps an expanded protocol list to the
// legacy CURLOPT_PROTOCOLS / CURLOPT_REDIR_PROTOCOLS bitmask
// (CURLPROTO_*), for libcurl older than 7.85, which rejects the
// _STR options. Every name curlrc_expand_protocols can emit has a
// bit; ok=false for an empty list or any name without one, so the
// caller refuses rather than forward a weaker restriction than
// configured. Pure for tests.
@(private)
curlrc_protocol_mask :: proc(expanded: string) -> (mask: c.long, ok: bool) {
	if len(expanded) == 0 {
		return 0, false
	}
	for proto in strings.split(expanded, ",", context.temp_allocator) {
		bit: c.long
		switch proto {
		case "http":    bit = 1 << 0
		case "https":   bit = 1 << 1
		case "ftp":     bit = 1 << 2
		case "ftps":    bit = 1 << 3
		case "scp":     bit = 1 << 4
		case "sftp":    bit = 1 << 5
		case "telnet":  bit = 1 << 6
		case "ldap":    bit = 1 << 7
		case "ldaps":   bit = 1 << 8
		case "dict":    bit = 1 << 9
		case "file":    bit = 1 << 10
		case "tftp":    bit = 1 << 11
		case "imap":    bit = 1 << 12
		case "imaps":   bit = 1 << 13
		case "pop3":    bit = 1 << 14
		case "pop3s":   bit = 1 << 15
		case "smtp":    bit = 1 << 16
		case "smtps":   bit = 1 << 17
		case "rtsp":    bit = 1 << 18
		case "rtmp":    bit = 1 << 19
		case "rtmpt":   bit = 1 << 20
		case "rtmpe":   bit = 1 << 21
		case "rtmpte":  bit = 1 << 22
		case "rtmps":   bit = 1 << 23
		case "rtmpts":  bit = 1 << 24
		case "gopher":  bit = 1 << 25
		case "smb":     bit = 1 << 26
		case "smbs":    bit = 1 << 27
		case "mqtt":    bit = 1 << 28
		case "gophers": bit = 1 << 29
		case:
			return 0, false
		}
		mask |= bit
	}
	return mask, mask != 0
}

// set_proxy_auth folds one proxy-auth option into cfg using the
// curl tool's selection precedence (see the proxy-* cases in
// parse_curlrc_proxy_into): among the enabled methods a
// lower-precedence one never widens an already-selected stronger
// one. Disabling (no-proxy-*, or =false) removes the method from
// the enabled set and the selection recomputes from what remains,
// so proxy-anyauth + no-proxy-basic still selects ANY (as in the
// tool). When nothing remains selected -- a lone no-proxy-digest,
// or proxy-digest + no-proxy-digest -- has_proxy_auth clears and
// no PROXYAUTH is forwarded, exactly as the tool emits none
// (verified with `curl --libcurl` probes): forwarding
// PROXYAUTH=0 there would disable the default Basic proxy
// authentication the operator never excluded.
@(private)
set_proxy_auth :: proc(cfg: ^Curlrc_Proxy, method: c.long, enabled: bool) {
	// ANY is stored as a sentinel bit, not its all-bits mask:
	// no-proxy-basic after proxy-anyauth must not demote the
	// selection to NEGOTIATE just because BASIC's bit cleared.
	ANY_SENTINEL :: c.long(1 << 30)
	stored := ANY_SENTINEL if method == CURLAUTH_ANY else method
	if enabled {
		cfg.proxy_auth_methods |= stored
	} else {
		cfg.proxy_auth_methods &~= stored
	}
	// Precedence order, strongest first.
	ordered := []c.long{ANY_SENTINEL, CURLAUTH_NEGOTIATE, CURLAUTH_NTLM, CURLAUTH_DIGEST, CURLAUTH_BASIC}
	cfg.proxy_auth = 0
	cfg.has_proxy_auth = false
	for candidate in ordered {
		if cfg.proxy_auth_methods & candidate != 0 {
			cfg.proxy_auth = CURLAUTH_ANY if candidate == ANY_SENTINEL else candidate
			cfg.has_proxy_auth = true
			break
		}
	}
}

// set_http_auth enables or clears one origin-auth method (or, for
// CURLAUTH_ANY, every method) in cfg's mask, in config order.
@(private)
set_http_auth :: proc(cfg: ^Curlrc_Proxy, method: c.long, enabled: bool) {
	if enabled {
		cfg.http_auth |= method
	} else {
		cfg.http_auth &~= method
	}
	cfg.has_http_auth = true
}

// curlrc_is_pkcs11_uri reports whether a cert value is a PKCS#11
// URI (scheme case-insensitive, as in the curl tool), which must
// be preserved whole instead of split as file:password. The bare
// scheme `pkcs11:` (empty path) is such a URI too: the tool
// forwards it whole with type ENG, where splitting it would
// store `pkcs11` as the certificate file.
@(private)
curlrc_is_pkcs11_uri :: proc(value: string) -> bool {
	return len(value) >= 7 && strings.equal_fold(value[:7], "pkcs11:")
}

// append_curlrc_header appends one `header`/`proxy-header`
// value to headers, expanding the curl tool's `@path` form: the
// file's lines become individual headers in place, in order,
// interleaved with any inline headers around the option. Empty
// lines are skipped, whitespace-only lines are kept verbatim,
// and CRLF endings lose the CR (verified with `curl --libcurl`
// probes); a final line without a newline still counts. The
// file content is temp-allocated and never freed, like the
// .curlrc content itself (load_curlrc_proxy_into), so the line
// views appended here stay valid until transfer cleanup on
// both the single (configure_common) and parallel
// (fetch_parallel_outcomes snapshot) paths, whose slists copy
// the strings anyway. An unreadable file (missing, a
// directory, an empty path) sets invalid_header_file so apply
// refuses the transfer instead of sending it without the
// configured headers; `@-` (stdin in the curl tool) is refused
// the same way rather than consuming the process's stdin,
// which repeated per-transfer config loads would drain.
@(private)
append_curlrc_header :: proc(cfg: ^Curlrc_Proxy, headers: ^[dynamic]string, value: string) {
	if headers.allocator.procedure == nil {
		headers^ = make([dynamic]string, context.temp_allocator)
	}
	if len(value) == 0 || value[0] != '@' {
		append(headers, value)
		return
	}
	path := value[1:]
	if len(path) == 0 || path == "-" {
		cfg.invalid_header_file = true
		return
	}
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		cfg.invalid_header_file = true
		return
	}
	defer delete(data, context.temp_allocator)
	for line in strings.split_lines(string(data), context.temp_allocator) {
		if len(line) == 0 {
			continue
		}
		append(headers, strings.clone(line, context.temp_allocator))
	}
}

// curlrc_max_time_ms parses a `max-time` value (seconds, as the
// curl tool accepts it: fractional and exponent forms included)
// into whole milliseconds, truncating sub-millisecond residue
// exactly as the tool's TIMEOUT_MS emission does. ok=false for
// empty, negative, non-finite, or trailing-garbage values; a
// zero result is the tool's cleared deadline.
@(private)
curlrc_max_time_ms :: proc(value: string) -> (c.long, bool) {
	i := 0
	if i < len(value) && value[i] == '+' {
		i += 1
	}
	digits := 0
	dots := 0
	for i < len(value) && ((value[i] >= '0' && value[i] <= '9') || value[i] == '.') {
		if value[i] == '.' {
			dots += 1
		} else {
			digits += 1
		}
		i += 1
	}
	if digits == 0 || dots > 1 {
		return 0, false
	}
	if i < len(value) && (value[i] == 'e' || value[i] == 'E') {
		i += 1
		if i < len(value) && (value[i] == '+' || value[i] == '-') {
			i += 1
		}
		exp_digits := 0
		for i < len(value) && value[i] >= '0' && value[i] <= '9' {
			exp_digits += 1
			i += 1
		}
		if exp_digits == 0 {
			return 0, false
		}
	}
	if i != len(value) {
		return 0, false
	}
	// Convert the decimal exactly: binary floating point turns
	// 1.001s into 1000.999...ms, truncating to 1000 instead of
	// the tool's 1001. The mantissa digits (integer and fraction
	// concatenated) scale by 10^(exponent - fraction digits + 3);
	// a negative scale truncates sub-millisecond residue, as the
	// tool does, without rounding genuine fractions up.
	mantissa := make([dynamic]byte, 0, len(value), context.temp_allocator)
	frac_digits := 0
	seen_dot := false
	idx := 0
	if idx < len(value) && value[idx] == '+' {
		idx += 1
	}
	for idx < len(value) && ((value[idx] >= '0' && value[idx] <= '9') || value[idx] == '.') {
		if value[idx] == '.' {
			seen_dot = true
		} else {
			append(&mantissa, value[idx])
			if seen_dot {
				frac_digits += 1
			}
		}
		idx += 1
	}
	exponent := 0
	if idx < len(value) && (value[idx] == 'e' || value[idx] == 'E') {
		idx += 1
		exp_sign := 1
		if idx < len(value) && (value[idx] == '+' || value[idx] == '-') {
			if value[idx] == '-' {
				exp_sign = -1
			}
			idx += 1
		}
		for idx < len(value) && value[idx] >= '0' && value[idx] <= '9' {
			// Clamp: beyond this the result is certainly
			// either over the cap or truncated to zero.
			if exponent < 100000 {
				exponent = exponent * 10 + int(value[idx] - '0')
			}
			idx += 1
		}
		exponent *= exp_sign
	}
	// Strip leading zeros; an all-zero mantissa is the cleared
	// deadline whatever the exponent says.
	start := 0
	for start < len(mantissa) && mantissa[start] == '0' {
		start += 1
	}
	if start == len(mantissa) {
		return 0, true
	}
	digit_bytes := mantissa[start:]
	scale := exponent - frac_digits + 3
	if scale < 0 {
		if -scale >= len(digit_bytes) {
			return 0, true // sub-millisecond: truncates to zero
		}
		digit_bytes = digit_bytes[:len(digit_bytes) + scale]
		scale = 0
	}
	// Cap at 9e18ms (9e15s, the previous float bound): more
	// digits than that cannot fit the c.long deadline.
	if len(digit_bytes) + scale > 19 {
		return 0, false
	}
	result: i128 = 0
	for d in digit_bytes {
		result = result * 10 + i128(d - '0')
	}
	for _ in 0 ..< scale {
		result *= 10
	}
	if result > 9_000_000_000_000_000_000 {
		return 0, false
	}
	return c.long(result), true
}

// curlrc_split_cert splits a `cert file:password` value at the
// first unescaped colon: an escaped colon (\:) stays in the
// filename, forwarded without its escape, so a certificate
// file whose name contains a colon is not truncated into a
// wrong filename plus a bogus password. A colon preceded by an
// even number of backslashes is the separator, as in the curl
// tool. The password forwards verbatim.
@(private)
curlrc_split_cert :: proc(value: string) -> (file, passwd: string, has_passwd: bool) {
	sep := -1
	for i in 0 ..< len(value) {
		if value[i] != ':' {
			continue
		}
		backslashes := 0
		for j := i - 1; j >= 0 && value[j] == '\\'; j -= 1 {
			backslashes += 1
		}
		if backslashes % 2 == 0 {
			sep = i
			break
		}
	}
	raw_file := value if sep < 0 else value[:sep]
	if strings.index_byte(raw_file, '\\') >= 0 {
		b := strings.builder_make(context.temp_allocator)
		for i := 0; i < len(raw_file); i += 1 {
			if raw_file[i] == '\\' && i + 1 < len(raw_file) && (raw_file[i + 1] == '\\' || raw_file[i + 1] == ':') {
				strings.write_byte(&b, raw_file[i + 1])
				i += 1
			} else {
				strings.write_byte(&b, raw_file[i])
			}
		}
		file = strings.to_string(b)
	} else {
		file = raw_file
	}
	if sep >= 0 && sep + 1 < len(value) {
		return file, value[sep + 1:], true
	}
	// A trailing colon with an empty suffix carries no
	// password: the curl tool keeps any password configured
	// earlier (pass/proxy-pass) instead of clearing it.
	return file, "", false
}

// parse_curlrc_max_filesize parses curl's --max-filesize syntax: a
// non-negative decimal integer with an optional case-insensitive binary
// size suffix (b, k, m, g, t, p), including fractional limits (e.g. 2.5M).
@(private)
parse_curlrc_max_filesize :: proc(raw: string) -> (i64, bool) {
	if len(raw) == 0 {
		return 0, false
	}
	i := 0
	val: i64 = 0
	int_digits := 0
	for i < len(raw) && raw[i] >= '0' && raw[i] <= '9' {
		digit := i64(raw[i] - '0')
		if val > (max(i64) - digit) / 10 {
			return 0, false
		}
		val = val * 10 + digit
		i += 1
		int_digits += 1
	}
	frac_num: u128 = 0
	frac_den: u128 = 1
	frac_digits := 0
	if i < len(raw) && raw[i] == '.' {
		i += 1
		for i < len(raw) && raw[i] >= '0' && raw[i] <= '9' {
			if frac_digits < 18 {
				frac_num = frac_num * 10 + u128(raw[i] - '0')
				frac_den *= 10
				frac_digits += 1
			}
			i += 1
		}
		if frac_digits == 0 {
			return 0, false
		}
	}
	if int_digits == 0 && frac_digits == 0 {
		return 0, false
	}
	mult: i64 = 1
	if i < len(raw) {
		if i + 1 != len(raw) {
			return 0, false
		}
		switch raw[i] {
		case 'b', 'B':
			mult = 1
		case 'k', 'K':
			mult = 1024
		case 'm', 'M':
			mult = 1024 * 1024
		case 'g', 'G':
			mult = 1024 * 1024 * 1024
		case 't', 'T':
			mult = 1024 * 1024 * 1024 * 1024
		case 'p', 'P':
			mult = 1024 * 1024 * 1024 * 1024 * 1024
		case:
			return 0, false
		}
	}
	if mult > 1 && val > max(i64) / mult {
		return 0, false
	}
	int_bytes := u128(val) * u128(mult)
	frac_bytes := (frac_num * u128(mult)) / frac_den if frac_digits > 0 else u128(0)
	if frac_bytes > u128(max(i64)) - int_bytes {
		return 0, false
	}
	return i64(int_bytes + frac_bytes), true
}

// parse_curlrc_proxy_into folds one config file's proxy and CA
// options into cfg, in order (later options win, as in the curl
// tool). Other options are ignored.
// String fields slice into content or the temp allocator.
parse_curlrc_proxy_into :: proc(content: string, cfg: ^Curlrc_Proxy) {
	for line in strings.split_lines(content, context.temp_allocator) {
		name, raw_value, ok := curlrc_option(line)
		if !ok {
			continue
		}
		value := curlrc_unquote(raw_value)
		// The curl tool matches long option names
		// case-insensitively (e.g. `TLSV1.2`); values keep
		// their case. Short forms above stay case-sensitive
		// (-U vs -u) and already map to lowercase names.
		name = strings.to_lower(name, context.temp_allocator)
		switch name {
		case "proxy":
			cfg.proxy = value
			cfg.has_proxy = true
			cfg.has_proxy_type = false
		case "proxy1.0":
			cfg.proxy = value
			cfg.has_proxy = true
			cfg.proxy_type = CURLPROXY_HTTP_1_0
			cfg.has_proxy_type = true
		case "socks4", "socks4a", "socks5", "socks5-hostname":
			// SOCKS proxy spellings: translate to the equivalent
			// proxy URL unless the value already carries a scheme.
			// libcurl has no socks5-hostname:// scheme; that option
			// (resolve hostnames at the proxy) is socks5h://.
			if strings.contains(value, "://") {
				cfg.proxy = value
			} else {
				scheme := "socks5h" if name == "socks5-hostname" else name
				cfg.proxy = fmt.tprintf("%s://%s", scheme, value)
			}
			cfg.has_proxy = true
			cfg.has_proxy_type = false
		case "noproxy":
			cfg.noproxy = value
			cfg.has_noproxy = true
		case "proxy-user":
			cfg.proxy_user = value
			cfg.has_proxy_user = true
		case "user":
			cfg.user = value
			cfg.has_user = true
		case "cookie":
			if strings.contains(value, "=") {
				if cfg.has_cookie {
					cfg.cookie = fmt.tprintf("%s;%s", cfg.cookie, value)
				} else {
					cfg.cookie = value
					cfg.has_cookie = true
				}
			} else {
				if cfg.cookie_files == nil {
					cfg.cookie_files = make([dynamic]string, context.temp_allocator)
				}
				append(&cfg.cookie_files, value)
			}
		case "cookie-jar":
			cfg.cookie_jar = value
			cfg.has_cookie_jar = true
		case "max-filesize":
			if limit, parse_ok := parse_curlrc_max_filesize(value); parse_ok {
				cfg.max_filesize = limit
				cfg.has_max_filesize = true
				cfg.invalid_max_filesize = false
			} else {
				cfg.has_max_filesize = false
				cfg.invalid_max_filesize = true
			}
		// Auth methods accumulate into the mask, as in the
		// curl tool: `digest` then `basic` enables both,
		// rather than the later option replacing the earlier.
		// Negative options (no-basic, ...) and =false forms
		// clear their bits in order: `anyauth` then
		// `no-basic` is CURLAUTH_ANY without BASIC (the
		// tool's ANYSAFE), and dropping the exclusion would
		// forward credentials under a method the operator
		// explicitly excluded. has_http_auth stays set even
		// when the mask empties, so apply forwards 0 (no
		// method) instead of libcurl's Basic default.
		case "basic", "no-basic":
			if len(raw_value) > 0 {
				cfg.invalid_auth_toggle = true
			} else {
				set_http_auth(cfg, CURLAUTH_BASIC, name == "basic")
			}
		case "digest", "no-digest":
			if len(raw_value) > 0 {
				cfg.invalid_auth_toggle = true
			} else {
				set_http_auth(cfg, CURLAUTH_DIGEST, name == "digest")
			}
		case "negotiate", "no-negotiate":
			if len(raw_value) > 0 {
				cfg.invalid_auth_toggle = true
			} else {
				set_http_auth(cfg, CURLAUTH_NEGOTIATE, name == "negotiate")
			}
		case "ntlm", "no-ntlm":
			if len(raw_value) > 0 {
				cfg.invalid_auth_toggle = true
			} else {
				set_http_auth(cfg, CURLAUTH_NTLM, name == "ntlm")
			}
		case "ntlm-wb", "no-ntlm-wb":
			if len(raw_value) > 0 {
				cfg.invalid_auth_toggle = true
			} else {
				set_http_auth(cfg, CURLAUTH_NTLM_WB, name == "ntlm-wb")
			}
		case "anyauth", "no-anyauth":
			if len(raw_value) > 0 {
				cfg.invalid_auth_toggle = true
			} else {
				set_http_auth(cfg, CURLAUTH_ANY, name == "anyauth")
			}
		case "aws-sigv4":
			// Not a boolean toggle (no no-aws-sigv4 form in
			// the tool): the value is the provider string,
			// and the SigV4 bit accumulates into the auth
			// mask like the method toggles above, in either
			// order (`basic` beside it keeps both, as the
			// tool emits).
			cfg.aws_sigv4 = value
			cfg.has_aws_sigv4 = true
			cfg.invalid_aws_sigv4 = len(value) == 0 || value[0] == ':'
			set_http_auth(cfg, CURLAUTH_AWS_SIGV4, true)
		case "oauth2-bearer":
			// As aws-sigv4 above: the value is the token, and
			// the Bearer bit accumulates into the auth mask.
			cfg.oauth2_bearer = value
			cfg.has_oauth2_bearer = true
			set_http_auth(cfg, CURLAUTH_BEARER, true)
		case "proto":
			cfg.proto = curlrc_expand_protocols(value, false)
			cfg.has_proto = true
		case "proto-redir":
			cfg.proto_redir = curlrc_expand_protocols(value, true)
			cfg.has_proto_redir = true
		case "proto-default":
			// A bare or `=`-blank line sets nothing in the
			// curl tool (verified with `curl --libcurl`
			// probes), and a later one does not clear an
			// earlier value; only a present value -- even a
			// quoted empty one, which the tool forwards
			// verbatim -- replaces the configured default.
			if len(raw_value) > 0 {
				cfg.proto_default = value
				cfg.has_proto_default = true
			}
		case "ssl-reqd", "no-ssl-reqd", "ftp-ssl-reqd", "no-ftp-ssl-reqd":
			// `ftp-ssl-reqd` is the former name of
			// `ssl-reqd`; existing .curlrc files can
			// still use it, and dropping it would send
			// forwarded FTP credentials in cleartext.
			// Presence-only: any value is invalid (see
			// invalid_ssl_reqd), never a boolean.
			if len(raw_value) > 0 {
				cfg.invalid_ssl_reqd = true
			} else {
				cfg.ssl_reqd = name == "ssl-reqd" || name == "ftp-ssl-reqd"
				cfg.has_ssl_reqd = true
				cfg.invalid_ssl_reqd = false
			}
		case "cert-status", "no-cert-status":
			if len(raw_value) > 0 {
				cfg.invalid_cert_status = true
			} else {
				cfg.cert_status = name == "cert-status"
				cfg.has_cert_status = true
				cfg.invalid_cert_status = false
			}
		// TLS floor spellings are presence-only in the curl
		// tool (no no-tlsv1.2 form; a trailing `= false` is
		// warned about as garbage and the floor still
		// applies), so the value is ignored. Each floor
		// replaces only the low bits, preserving any tls-max
		// ceiling already configured, and vice versa below.
		// There is no `sslversion` curlrc option (the tool
		// warns it is unknown), and sslv2/sslv3 are ignored
		// by the modern tool, so neither is parsed here.
		case "tlsv1", "tlsv1.0", "tlsv1.1", "tlsv1.2", "tlsv1.3":
			floor: c.long
			switch name {
			case "tlsv1":
				floor = CURL_SSLVERSION_TLSv1
			case "tlsv1.0":
				floor = CURL_SSLVERSION_TLSv1_0
			case "tlsv1.1":
				floor = CURL_SSLVERSION_TLSv1_1
			case "tlsv1.2":
				floor = CURL_SSLVERSION_TLSv1_2
			case "tlsv1.3":
				floor = CURL_SSLVERSION_TLSv1_3
			}
			cfg.ssl_version = (cfg.ssl_version &~ c.long(0xffff)) | floor
			cfg.has_ssl_version = true
		case "tls-max":
			ceiling: c.long
			switch value {
			case "default":
				ceiling = CURL_SSLVERSION_MAX_DEFAULT
			case "1.0":
				ceiling = CURL_SSLVERSION_TLSv1_0 << 16
			case "1.1":
				ceiling = CURL_SSLVERSION_TLSv1_1 << 16
			case "1.2":
				ceiling = CURL_SSLVERSION_TLSv1_2 << 16
			case "1.3":
				ceiling = CURL_SSLVERSION_TLSv1_3 << 16
			case:
				// Untranslatable (the tool warns "badly
				// used" and proceeds unbounded): flag it
				// so apply refuses instead of negotiating
				// past a ceiling the operator tried to set.
				cfg.invalid_ssl_version = true
				continue
			}
			cfg.ssl_version = (cfg.ssl_version & c.long(0xffff)) | ceiling
			cfg.has_ssl_version = true
			cfg.invalid_ssl_version = false
		case "proxy-tlsv1":
			cfg.proxy_ssl_version = CURL_SSLVERSION_TLSv1
			cfg.has_proxy_ssl_version = true
		case "ciphers":
			cfg.ciphers = value
			cfg.has_ciphers = true
		case "tls13-ciphers":
			cfg.tls13_ciphers = value
			cfg.has_tls13_ciphers = true
		case "proxy-ciphers":
			cfg.proxy_ciphers = value
			cfg.has_proxy_ciphers = true
		case "proxy-tls13-ciphers":
			cfg.proxy_tls13_ciphers = value
			cfg.has_proxy_tls13_ciphers = true
		case "max-redirs":
			if parsed, parse_ok := strconv.parse_i64(value); parse_ok && parsed >= -1 {
				cfg.max_redirs = c.long(parsed)
				cfg.has_max_redirs = true
				cfg.invalid_max_redirs = false
			} else {
				cfg.invalid_max_redirs = true
			}
		case "max-time":
			if ms, parse_ok := curlrc_max_time_ms(value); parse_ok {
				cfg.max_time_ms = ms
				cfg.has_max_time = ms > 0
				cfg.invalid_max_time = false
			} else {
				cfg.invalid_max_time = true
			}
		case "preproxy":
			cfg.preproxy = value
			cfg.has_preproxy = true
		case "proxytunnel":
			cfg.proxytunnel = curlrc_bool_value(raw_value, true)
			cfg.has_proxytunnel = true
		case "no-proxytunnel":
			cfg.proxytunnel = false
			cfg.has_proxytunnel = true
		// Proxy auth does NOT accumulate, unlike origin auth
		// above: the curl tool resolves the configured methods
		// locally to a single selection (anyauth over negotiate
		// over ntlm over digest over basic, regardless of
		// order; verified with `curl --libcurl` probes).
		// Passing a combined mask would let a Basic-only proxy
		// receive reusable credentials under a configuration
		// where the tool required Digest.
		case "proxy-anyauth", "no-proxy-anyauth":
			if len(raw_value) > 0 {
				cfg.invalid_auth_toggle = true
			} else {
				set_proxy_auth(cfg, CURLAUTH_ANY, name == "proxy-anyauth")
			}
		case "proxy-basic", "no-proxy-basic":
			if len(raw_value) > 0 {
				cfg.invalid_auth_toggle = true
			} else {
				set_proxy_auth(cfg, CURLAUTH_BASIC, name == "proxy-basic")
			}
		case "proxy-digest", "no-proxy-digest":
			if len(raw_value) > 0 {
				cfg.invalid_auth_toggle = true
			} else {
				set_proxy_auth(cfg, CURLAUTH_DIGEST, name == "proxy-digest")
			}
		case "proxy-negotiate", "no-proxy-negotiate":
			if len(raw_value) > 0 {
				cfg.invalid_auth_toggle = true
			} else {
				set_proxy_auth(cfg, CURLAUTH_NEGOTIATE, name == "proxy-negotiate")
			}
		case "proxy-ntlm", "no-proxy-ntlm":
			if len(raw_value) > 0 {
				cfg.invalid_auth_toggle = true
			} else {
				set_proxy_auth(cfg, CURLAUTH_NTLM, name == "proxy-ntlm")
			}
		case "cacert":
			cfg.cacert = value
			cfg.has_cacert = true
		case "capath":
			cfg.capath = value
			cfg.has_capath = true
		case "pinnedpubkey":
			cfg.pinned_pubkey = value
			cfg.has_pinned_pubkey = true
		case "proxy-pinnedpubkey":
			cfg.proxy_pinned_pubkey = value
			cfg.has_proxy_pinned_pubkey = true
		case "proxy-cacert":
			cfg.proxy_cacert = value
			cfg.has_proxy_cacert = true
		case "proxy-capath":
			cfg.proxy_capath = value
			cfg.has_proxy_capath = true
		case "crlfile":
			cfg.crlfile = value
			cfg.has_crlfile = true
		case "proxy-crlfile":
			cfg.proxy_crlfile = value
			cfg.has_proxy_crlfile = true
		case "cert":
			// A PKCS#11 URI (`cert pkcs11:object=...;type=cert`)
			// is the certificate value whole: splitting it at
			// the first colon would store `pkcs11` as the
			// certificate and the rest of the URI as its
			// password. The curl tool also selects certificate
			// type ENG for such a URI unless an explicit
			// cert-type is configured (before or after); a
			// later file certificate drops that implicit ENG.
			// ENG is what the tool itself emits for a PKCS#11
			// URI (verified with `curl --libcurl` on an
			// OpenSSL 3 build); a provider-based setup that
			// needs PROV (libcurl 8.12+) configures it
			// explicitly, and that explicit type wins here.
			// Guessing PROV instead would break engine-based
			// builds, and leaving the type implicit would
			// default to PEM and misread the URI as a file.
			if curlrc_is_pkcs11_uri(value) {
				cfg.cert = value
				if !cfg.has_cert_type || cfg.cert_type_implicit {
					cfg.cert_type = "ENG"
					cfg.has_cert_type = true
					cfg.cert_type_implicit = true
				}
			} else {
				// `cert file:password`: the curl tool splits
				// at the first colon and uses the password
				// as KEYPASSWD; a later cert without a
				// password keeps an earlier one.
				cert_file, cert_passwd, cert_has_passwd := curlrc_split_cert(value)
				cfg.cert = cert_file
				if cert_has_passwd {
					cfg.key_passwd = cert_passwd
					cfg.has_key_passwd = true
				}
				if cfg.cert_type_implicit {
					cfg.cert_type = ""
					cfg.has_cert_type = false
					cfg.cert_type_implicit = false
				}
			}
			cfg.has_cert = true
		case "cert-type":
			cfg.cert_type = value
			cfg.has_cert_type = true
			cfg.cert_type_implicit = false
		case "key":
			cfg.key = value
			cfg.has_key = true
		case "key-type":
			cfg.key_type = value
			cfg.has_key_type = true
		case "pass":
			cfg.key_passwd = value
			cfg.has_key_passwd = true
		case "proxy-cert":
			// As `cert`: a PKCS#11 URI stays whole with an
			// implicit ENG proxy certificate type; otherwise
			// `proxy-cert file:password` splits at the first
			// colon into the proxy key password, and a later
			// bare proxy-cert keeps an earlier password.
			if curlrc_is_pkcs11_uri(value) {
				cfg.proxy_cert = value
				if !cfg.has_proxy_cert_type || cfg.proxy_cert_type_implicit {
					cfg.proxy_cert_type = "ENG"
					cfg.has_proxy_cert_type = true
					cfg.proxy_cert_type_implicit = true
				}
			} else {
				proxy_cert_file, proxy_cert_passwd, proxy_cert_has_passwd := curlrc_split_cert(value)
				cfg.proxy_cert = proxy_cert_file
				if proxy_cert_has_passwd {
					cfg.proxy_key_passwd = proxy_cert_passwd
					cfg.has_proxy_key_passwd = true
				}
				if cfg.proxy_cert_type_implicit {
					cfg.proxy_cert_type = ""
					cfg.has_proxy_cert_type = false
					cfg.proxy_cert_type_implicit = false
				}
			}
			cfg.has_proxy_cert = true
		case "proxy-cert-type":
			cfg.proxy_cert_type = value
			cfg.has_proxy_cert_type = true
			cfg.proxy_cert_type_implicit = false
		case "proxy-key":
			cfg.proxy_key = value
			cfg.has_proxy_key = true
		case "proxy-key-type":
			cfg.proxy_key_type = value
			cfg.has_proxy_key_type = true
		case "proxy-pass":
			cfg.proxy_key_passwd = value
			cfg.has_proxy_key_passwd = true
		case "hsts":
			cfg.hsts = value
			cfg.has_hsts = true
		case "no-hsts":
			cfg.hsts = ""
			cfg.has_hsts = false
		case "knownhosts":
			cfg.known_hosts = value
			cfg.has_known_hosts = true
		case "hostpubmd5":
			cfg.host_pub_md5 = value
			cfg.has_host_pub_md5 = true
		case "hostpubsha256":
			cfg.host_pub_sha256 = value
			cfg.has_host_pub_sha256 = true
		case "proxy-header":
			append_curlrc_header(cfg, &cfg.proxy_headers, value)
		case "header":
			append_curlrc_header(cfg, &cfg.headers, value)
		case "netrc":
			cfg.netrc_required = curlrc_bool_value(raw_value, true)
			cfg.has_netrc = true
			cfg.netrc = CURL_NETRC_OPTIONAL if cfg.netrc_optional else (CURL_NETRC_REQUIRED if cfg.netrc_required else CURL_NETRC_IGNORED)
		case "no-netrc":
			cfg.netrc_required = false
			cfg.has_netrc = true
			cfg.netrc = CURL_NETRC_OPTIONAL if cfg.netrc_optional else CURL_NETRC_IGNORED
		case "netrc-optional":
			cfg.netrc_optional = curlrc_bool_value(raw_value, true)
			cfg.has_netrc = true
			cfg.netrc = CURL_NETRC_OPTIONAL if cfg.netrc_optional else (CURL_NETRC_REQUIRED if cfg.netrc_required else CURL_NETRC_IGNORED)
		case "no-netrc-optional":
			cfg.netrc_optional = false
			cfg.has_netrc = true
			cfg.netrc = CURL_NETRC_REQUIRED if cfg.netrc_required else CURL_NETRC_IGNORED
		case "netrc-file":
			cfg.netrc_file = value
			cfg.has_netrc_file = true
		}
	}
}

// curlrc_include_path returns the file a `config`/`-K` line includes.
@(private)
curlrc_include_path :: proc(line: string) -> (string, bool) {
	name, raw_value, ok := curlrc_option(line)
	if !ok || strings.to_lower(name, context.temp_allocator) != "config" {
		return "", false
	}
	path := curlrc_unquote(raw_value)
	return path, len(path) > 0
}

// load_curlrc_proxy_into reads path and folds its proxy options into
// cfg, processing `config` includes inline (options after an include
// override the included file's, as in the curl tool). Depth-bounded
// so include cycles terminate.
@(private)
load_curlrc_proxy_into :: proc(path: string, cfg: ^Curlrc_Proxy, depth: int) {
	if depth > 8 {
		return
	}
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		return
	}
	defer delete(data, context.temp_allocator)
	chunk_start := 0
	content := string(data)
	lines := strings.split_lines(content, context.temp_allocator)
	for line, idx in lines {
		if include, is_include := curlrc_include_path(line); is_include {
			parse_curlrc_proxy_into(strings.join(lines[chunk_start:idx], "\n", context.temp_allocator), cfg)
			load_curlrc_proxy_into(include, cfg, depth + 1)
			chunk_start = idx + 1
		}
	}
	parse_curlrc_proxy_into(strings.join(lines[chunk_start:], "\n", context.temp_allocator), cfg)
}

// curlrc_candidates lists the config files the curl tool would try,
// in its search order: $CURL_HOME/.curlrc, then
// $XDG_CONFIG_HOME/curlrc, then $HOME/.curlrc (with the default XDG
// location $HOME/.config/curlrc last when XDG_CONFIG_HOME is unset).
// XDG precedes $HOME/.curlrc: when both exist curl reads the XDG
// file, so checking HOME first would apply the wrong proxy config.
// When HOME is unset (cron, systemd units, `env -i`) the account's
// passwd home (passwd_home, resolved by curlrc_path) still
// supplies a final .curlrc candidate, as the curl tool's getpwuid
// fallback does; without it a proxy/credentials config in the
// account home is silently skipped in exactly the unattended
// contexts that rely on it. The passwd home gets no .config/curlrc
// candidate: the default-XDG location is derived from $HOME (or
// $CURL_HOME), and with HOME unset the curl tool does not check
// <passwd-home>/.config/curlrc (verified by strace against curl
// 8.5), so reading one here would apply a config the tool ignores.
@(private)
curlrc_candidates :: proc(curl_home, xdg, home: string, passwd_home := "") -> [dynamic]string {
	candidates := make([dynamic]string, context.temp_allocator)
	if len(curl_home) > 0 {
		append(&candidates, fmt.tprintf("%s/.curlrc", curl_home))
	}
	if len(xdg) > 0 {
		append(&candidates, fmt.tprintf("%s/curlrc", xdg))
	}
	if len(home) > 0 {
		append(&candidates, fmt.tprintf("%s/.curlrc", home))
	} else if len(passwd_home) > 0 {
		append(&candidates, fmt.tprintf("%s/.curlrc", passwd_home))
	}
	if len(xdg) == 0 {
		// Default-XDG fallback derives from CURL_HOME when
		// set, otherwise HOME (never the passwd home): with
		// CURL_HOME set and no .curlrc anywhere, curl checks
		// $CURL_HOME/.config/curlrc, after $HOME/.curlrc.
		fallback_home := curl_home if len(curl_home) > 0 else home
		if len(fallback_home) > 0 {
			append(&candidates, fmt.tprintf("%s/.config/curlrc", fallback_home))
		}
	}
	return candidates
}

@(private)
curlrc_path :: proc() -> string {
	home := os.get_env("HOME", context.temp_allocator)
	// Env-then-passwd home resolution, as ssh_home_dir does for
	// the default known-hosts file; the passwd entry is only
	// consulted when HOME is unset, preserving the precedence
	// above (CURL_HOME and XDG still win over the account home).
	passwd_home := ""
	if len(home) == 0 {
		passwd_home = passwd_home_dir()
	}
	candidates := curlrc_candidates(
		os.get_env("CURL_HOME", context.temp_allocator),
		os.get_env("XDG_CONFIG_HOME", context.temp_allocator),
		home,
		passwd_home,
	)
	for candidate in candidates {
		if os.is_file(candidate) {
			return candidate
		}
	}
	return ""
}

// Proxy headers from .curlrc, as a libcurl slist cached by the
// joined header text: handles borrow it for the transfer, so
// each entry is refcounted. Replacing the cache (a changed
// .curlrc) retires the previous entry and frees its slist and
// key as soon as the last borrowing handle releases it, instead
// of leaking one list and key per config change for the process
// lifetime.
@(private)
Proxy_Header_Entry :: struct {
	list:    ^slist,
	key:     string, // joined headers the list was built from; freed on retire
	refs:    int, // handles currently borrowing list
	retired: bool, // replaced in the cache; free at refs == 0
}

// Proxy_Header_Cache is one proxy-header slist cache. Production
// transfers share g_proxy_header_cache; the cache is a struct (not
// loose globals) so tests can drive a fake Curl_API against an
// isolated instance: a real transfer through the developer's
// .curlrc proxy-header must never enter the fake's cache, where
// its replacement or cleanup would free a real slist through the
// fake API and pollute the fake free-count assertions.
@(private)
Proxy_Header_Cache :: struct {
	mu:      sync.Mutex,
	current: ^Proxy_Header_Entry,
	retired: [dynamic]^Proxy_Header_Entry,
}

@(private)
g_proxy_header_cache: Proxy_Header_Cache

// proxy_header_free_entry frees a retired, unborrowed entry.
// Caller holds the owning cache's mu.
@(private)
proxy_header_free_entry :: proc(api: ^Curl_API, entry: ^Proxy_Header_Entry) {
	if entry.list != nil && api.slist_free_all != nil {
		api.slist_free_all(entry.list)
	}
	delete(entry.key, context.allocator)
	free(entry, context.allocator)
}

// proxy_header_list returns the cached slist for headers,
// building and caching it on a miss, with one reference held
// for the caller: release it with proxy_header_release once
// the borrowing handle is done with the transfer.
@(private)
proxy_header_list :: proc(api: ^Curl_API, headers: []string) -> ^slist {
	return proxy_header_list_in(&g_proxy_header_cache, api, headers)
}

@(private)
proxy_header_list_in :: proc(cache: ^Proxy_Header_Cache, api: ^Curl_API, headers: []string) -> ^slist {
	key := strings.join(headers, "\n", context.temp_allocator)
	sync.guard(&cache.mu)
	if cache.current != nil && cache.current.key == key {
		cache.current.refs += 1
		return cache.current.list
	}
	list, ok := build_headers_slist(api, headers)
	if !ok {
		return nil
	}
	entry := new(Proxy_Header_Entry, context.allocator)
	entry.list = list
	entry.key = strings.clone(key, context.allocator)
	entry.refs = 1
	if old := cache.current; old != nil {
		old.retired = true
		delete(old.key, context.allocator)
		old.key = ""
		if old.refs == 0 {
			proxy_header_free_entry(api, old)
		} else {
			if cache.retired.allocator.procedure == nil {
				cache.retired = make([dynamic]^Proxy_Header_Entry, context.allocator)
			}
			append(&cache.retired, old)
		}
	}
	cache.current = entry
	return list
}

// proxy_header_release drops one borrow of list (nil is a
// no-op), freeing a retired entry when its last borrower
// releases it.
@(private)
proxy_header_release :: proc(api: ^Curl_API, list: ^slist) {
	proxy_header_release_in(&g_proxy_header_cache, api, list)
}

@(private)
proxy_header_release_in :: proc(cache: ^Proxy_Header_Cache, api: ^Curl_API, list: ^slist) {
	if list == nil {
		return
	}
	sync.guard(&cache.mu)
	if cache.current != nil && cache.current.list == list {
		cache.current.refs -= 1
		return
	}
	for entry, i in cache.retired {
		if entry.list == list {
			entry.refs -= 1
			if entry.refs == 0 {
				ordered_remove(&cache.retired, i)
				proxy_header_free_entry(api, entry)
			}
			return
		}
	}
}

// curlrc_ensure_loopback_bypass makes apply_curlrc_config isolate
// loopback fixture requests from the developer's .curlrc: for an
// http://127.0.0.1 URL it merges a loopback entry into any noproxy
// list it forwards and adds http to any proto/proto-redir
// restriction. Only the package tests set it (at process startup,
// before test workers spawn): an explicit CURLOPT_NOPROXY from a
// developer's .curlrc overrides the no_proxy environment bypass
// the loopback fixtures rely on, routing fixture requests to a
// real proxy, and proto = "=https" would disable the fixtures'
// http scheme outright. The adjustment is scoped to loopback URLs
// only, so the full configured restriction still governs the live
// HTTPS tests in the same process. Production never sets it.
@(private)
curlrc_ensure_loopback_bypass: bool

// noproxy_with_loopback returns existing with 127.0.0.1 added unless
// an explicit loopback entry is already listed, or the complete
// value is "*" — libcurl recognises bypass-all only for the whole
// value, so "example.com,*" does not bypass anything by itself and
// still needs the loopback entry.
@(private)
noproxy_with_loopback :: proc(existing: string, allocator := context.temp_allocator) -> string {
	if strings.trim_space(existing) == "*" {
		return strings.clone(existing, allocator)
	}
	rest := existing
	for len(rest) > 0 {
		entry: string
		if idx := strings.index(rest, ","); idx >= 0 {
			entry = strings.trim_space(rest[:idx])
			rest = rest[idx + 1:]
		} else {
			entry = strings.trim_space(rest)
			rest = ""
		}
		if entry == "127.0.0.1" {
			return strings.clone(existing, allocator)
		}
	}
	if len(strings.trim_space(existing)) == 0 {
		return strings.clone("127.0.0.1", allocator)
	}
	return fmt.aprintf("%s,127.0.0.1", existing, allocator = allocator)
}

// is_loopback_http_url reports whether url is an http URL for the
// loopback fixture host (127.0.0.1 or localhost), the only URLs
// curlrc_ensure_loopback_bypass adjusts configuration for.
@(private)
is_loopback_http_url :: proc(url: string) -> bool {
	if !strings.has_prefix(url, "http://") {
		return false
	}
	rest := url[len("http://"):]
	hosts := []string{"127.0.0.1", "localhost"}
	for host in hosts {
		if strings.has_prefix(rest, host) {
			tail := rest[len(host):]
			return len(tail) == 0 || tail[0] == ':' || tail[0] == '/' ||
				tail[0] == '?' || tail[0] == '#'
		}
	}
	return false
}

// protocols_with_http returns an expanded protocol list with http
// added when missing (an empty list, which refuses every transfer,
// becomes http-only for the loopback fixture). Temp-allocated.
@(private)
protocols_with_http :: proc(expanded: string) -> string {
	if len(expanded) == 0 {
		return "http"
	}
	for proto in strings.split(expanded, ",", context.temp_allocator) {
		if proto == "http" {
			return expanded
		}
	}
	return fmt.tprintf("%s,http", expanded)
}

// load_curlrc reads the .curlrc the curl tool would read, if any.
// String fields slice into the temp allocator.
@(private)
load_curlrc :: proc() -> Curlrc_Proxy {
	cfg: Curlrc_Proxy
	if path := curlrc_path(); len(path) > 0 {
		load_curlrc_proxy_into(path, &cfg, 0)
	}
	return cfg
}

// merge_curlrc_headers folds the configured origin headers ahead
// of the caller-supplied ones, matching the curl tool (config
// options are applied before command-line ones). The merged list
// is what both transfer paths hand to libcurl as HTTPHEADER, in a
// slist that lives until transfer cleanup. Temp-allocated.
@(private)
merge_curlrc_headers :: proc(curlrc_headers, caller_headers: []string) -> [dynamic]string {
	merged := make([dynamic]string, 0, len(curlrc_headers) + len(caller_headers), context.temp_allocator)
	append(&merged, ..curlrc_headers)
	append(&merged, ..caller_headers)
	return merged
}

// curlrc_url_is_ssh reports whether a transfer URL names an SSH
// source (sftp/scp), whose host key must be verified before
// authentication. A scheme-less URL takes the configured
// proto-default; without one libcurl guesses HTTP, not SSH.
// Pure for tests.
@(private)
curlrc_url_scheme :: proc(url, proto_default: string) -> string {
	scheme := ""
	// libcurl treats a prefix as a scheme only when ':' is
	// followed by '/': "source.example:22/pkg" is scheme-less
	// host:port and takes proto-default, not a scheme named
	// "source.example".
	if colon := strings.index_byte(url, ':');
	   colon > 0 && colon + 1 < len(url) && url[colon + 1] == '/' {
		candidate := url[:colon]
		valid := true
		for c, i in candidate {
			is_alpha := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
			is_scheme := is_alpha || (c >= '0' && c <= '9') || c == '+' || c == '-' || c == '.'
			if !is_scheme || (i == 0 && !is_alpha) {
				valid = false
				break
			}
		}
		if valid {
			scheme = strings.to_lower(candidate, context.temp_allocator)
		}
	}
	if len(scheme) == 0 {
		scheme = strings.to_lower(strings.trim_space(proto_default), context.temp_allocator)
	}
	return scheme
}

@(private)
curlrc_url_is_ssh :: proc(url, proto_default: string) -> bool {
	scheme := curlrc_url_scheme(url, proto_default)
	return scheme == "sftp" || scheme == "scp"
}

// curlrc_redirect_can_reach_ssh reports whether this transfer can
// actually be redirected onto SSH: the initial scheme must be one
// libcurl follows redirects from (http/https/ftp/ftps), must be
// allowed by any configured proto restriction (a file-only proto
// list cannot start an https transfer, let alone redirect it),
// and redirects must not be capped at zero. Without this gate a
// proto="=file" + proto-redir=all config demanded SSH host-key
// configuration for a transfer that cannot reach SSH. Pure.
@(private)
curlrc_redirect_can_reach_ssh :: proc(cfg: ^Curlrc_Proxy, url, effective_proto: string) -> bool {
	if cfg.has_max_redirs && cfg.max_redirs == 0 {
		return false
	}
	scheme := curlrc_url_scheme(url, cfg.proto_default if cfg.has_proto_default else "http")
	switch scheme {
	case "http", "https", "ftp", "ftps":
	case:
		return false
	}
	if cfg.has_proto {
		for proto in strings.split(effective_proto, ",", context.temp_allocator) {
			if proto == scheme {
				return true
			}
		}
		return false
	}
	return true
}

// ssh_default_known_hosts is the known-hosts file SSH sources
// verify against when .curlrc names none: ~/.ssh/known_hosts,
// the file OpenSSH maintains, or "" when home is unknown.
// Pure for tests; the caller checks the file exists.
@(private)
ssh_default_known_hosts :: proc(home: string) -> string {
	if len(home) == 0 {
		return ""
	}
	return fmt.tprintf("%s/.ssh/known_hosts", home)
}

// ssh_home_dir_from picks the home directory the default
// known-hosts file is resolved under: $HOME when set, else the
// account's passwd entry. Pure for tests.
@(private)
ssh_home_dir_from :: proc(env_home, passwd_home: string) -> string {
	if len(env_home) > 0 {
		return env_home
	}
	return passwd_home
}

// passwd_home_dir returns the account's home directory from
// the passwd entry for the real uid, or "" when there is none.
// Shared by ssh_home_dir and curlrc_path, which both fall back
// to it when $HOME is unset. Temp-allocated.
@(private)
passwd_home_dir :: proc() -> string {
	passwd_home := ""
	sizes := []int{1024, 4096, 16384}
	for size in sizes {
		buffer := make([]byte, size, context.temp_allocator)
		pwd: posix.passwd
		result: ^posix.passwd
		rc := posix.getpwuid_r(posix.getuid(), &pwd, raw_data(buffer), c.size_t(size), &result)
		if rc == .ERANGE {
			continue
		}
		if rc == .NONE && result != nil && pwd.pw_dir != nil {
			passwd_home = strings.clone(string(pwd.pw_dir), context.temp_allocator)
		}
		break
	}
	return passwd_home
}

// ssh_home_dir resolves the user's home directory for the
// default known-hosts file. $HOME wins; when it is unset (cron,
// systemd units, `env -i`) the passwd entry for the real uid
// supplies it, as OpenSSH does, so an existing
// ~/.ssh/known_hosts still verifies SSH sources instead of the
// transfer failing closed for a missing environment variable.
// Temp-allocated.
@(private)
ssh_home_dir :: proc() -> string {
	env_home := os.get_env("HOME", context.temp_allocator)
	if len(env_home) > 0 {
		return env_home
	}
	return ssh_home_dir_from(env_home, passwd_home_dir())
}

// ssh_known_hosts_is_file reports whether path is an existing
// regular file, following symlinks: a dotfiles-managed
// ~/.ssh/known_hosts is commonly a symlink, and libcurl opens
// the path (following the link) anyway, so rejecting the link
// itself only breaks valid SSH transfers.
@(private)
ssh_known_hosts_is_file :: proc(path: string) -> bool {
	fi, ferr := os.stat(path, context.temp_allocator)
	if ferr != nil {
		return false
	}
	is_file := fi.type == .Regular
	os.file_info_delete(fi, context.temp_allocator)
	return is_file
}

// apply_curlrc_proxy forwards `.curlrc` proxy and CA settings to a
// handle. Called for every download path (configure_common and the
// parallel spawn_slot) after apply_ca_bundle, so an explicit curlrc
// cacert/capath overrides the env-derived CAINFO/CAPATH (see
// Curlrc_Proxy). An empty cacert/capath is not forwarded: libcurl
// treats an empty CAINFO as an error rather than a reset, so an
// invalid empty config value must not break every download.
// Returns false when a configured protocol restriction cannot be
// applied (empty allowed set, or libcurl rejects the list), a
// configured proto-default is rejected,
// configured ssl-reqd/cert-status requirement, TLS version
// floor/ceiling, CRL list, or max-redirs limit is rejected (or
// max-redirs/tls-max was unparseable), a configured
// header/proxy-header `@file` could not be read during config
// loading, or a configured HTTP/proxy
// auth method is rejected by libcurl (e.g.
// NTLM in a build without it): the caller must refuse the transfer
// rather than proceed without the restriction the user configured,
// or send the forwarded credentials under libcurl's default Basic
// mask instead of the method the user chose.
// apply_curlrc_proxy also returns the configured origin headers:
// HTTPHEADER is owned by the caller (configure_common's returned
// slist, the parallel path's shared slist), so the headers are
// merged there rather than set here, where the caller's own
// HTTPHEADER would overwrite them.
@(private)
apply_curlrc_proxy :: proc(api: ^Curl_API, h: ^CURL, url: string) -> (bool, [dynamic]string, ^slist, c.long, bool) {
	cfg := load_curlrc()
	applied := apply_curlrc_config(api, h, &cfg, url)
	return applied, cfg.headers, cfg.borrowed_proxy_list, cfg.max_time_ms, cfg.has_max_time
}

// apply_transfer_timeout sets the overall deadline on a handle:
// an explicit caller timeout (seconds) wins, else the configured
// .curlrc max-time (milliseconds) applies, else the low-speed
// stall fallback (1 byte/s for 60s) bounds a hung transfer
// without capping a slow-but-progressing one. Shared by the
// single and parallel paths so neither drops the configured
// deadline the curl tool honored.
@(private)
apply_transfer_timeout :: proc(api: ^Curl_API, h: ^CURL, timeout: c.long, max_time_ms: c.long, has_max_time: bool) {
	if timeout > 0 {
		api.easy_setopt(h, .TIMEOUT, timeout)
	} else if has_max_time {
		api.easy_setopt(h, .TIMEOUT_MS, max_time_ms)
	} else {
		api.easy_setopt(h, .LOW_SPEED_LIMIT, c.long(1))
		api.easy_setopt(h, .LOW_SPEED_TIME, c.long(60))
	}
}

// Serializes single and parallel cookie-jar transfers so concurrent
// operations cannot overwrite each other's cookie jar snapshot.
@(private)
cookie_jar_mu: sync.Mutex

@(private)
is_cookie_jar_file :: proc(cfg: Curlrc_Proxy) -> bool {
	return cfg.has_cookie_jar && len(cfg.cookie_jar) > 0 && cfg.cookie_jar != "-" && cfg.cookie_jar != "/dev/null"
}

@(private)
cookie_files_have_data :: proc(files: []string) -> bool {
	for path in files {
		if len(path) == 0 do continue
		if st, err := os.stat(path, context.temp_allocator); err == nil && st.size > 0 {
			return true
		}
	}
	return false
}

@(private)
read_handle_cookies :: proc(api: ^Curl_API, h: ^CURL, allocator := context.allocator) -> (lines: [dynamic]string, ok: bool) {
	sl: ^slist = nil
	if api.easy_getinfo(h, .COOKIELIST, &sl) != .E_OK {
		return nil, false
	}
	defer if sl != nil {
		api.slist_free_all(sl)
	}
	lines = make([dynamic]string, 0, 8, allocator)
	for cur := sl; cur != nil; cur = cur.next {
		if cur.data != nil {
			append(&lines, strings.clone(string(cur.data), allocator))
		}
	}
	return lines, true
}

@(private)
write_cookie_jar_atomic :: proc(target_path: string, lines: []string) -> bool {
	builder := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&builder)
	strings.write_string(&builder, "# Netscape HTTP Cookie File\n# https://curl.se/docs/http-cookies.html\n# This file was generated by libcurl! Edit at your own risk.\n\n")
	for line in lines {
		strings.write_string(&builder, line)
		strings.write_byte(&builder, '\n')
	}
	payload := transmute([]u8)strings.to_string(builder)

	dir := "."
	if slash := strings.last_index_byte(target_path, '/'); slash >= 0 {
		dir = target_path[:slash] if slash > 0 else "/"
	}
	jf, jerr := os.create_temp_file(dir, ".ubrew_cookiejar_*.tmp")
	if jerr != nil {
		return false
	}
	tmp_path := strings.clone(os.name(jf), context.allocator)
	defer delete(tmp_path, context.allocator)
	closed := false
	defer if !closed {
		_ = os.close(jf)
	}
	renamed := false
	defer if !renamed {
		_ = os.remove(tmp_path)
	}

	written := 0
	for written < len(payload) {
		n, werr := os.write(jf, payload[written:])
		if werr != nil || n <= 0 {
			return false
		}
		written += n
	}
	if os.close(jf) != nil {
		closed = true
		return false
	}
	closed = true
	if os.rename(tmp_path, target_path) != nil {
		return false
	}
	renamed = true
	return true
}

@(private)
persist_cookie_jar_from_handle :: proc(api: ^Curl_API, h: ^CURL, target_path: string, force_write: bool) -> bool {
	lines, ok := read_handle_cookies(api, h, context.allocator)
	if !ok {
		return false
	}
	defer {
		for line in lines {
			delete(line, context.allocator)
		}
		delete(lines)
	}
	if len(lines) == 0 && !force_write {
		if fi, serr := os.lstat(target_path, context.temp_allocator); serr == .Not_Exist {
			return true
		} else if serr == nil {
			os.file_info_delete(fi, context.temp_allocator)
		}
	}
	return write_cookie_jar_atomic(target_path, lines[:])
}

@(private)
isolate_cookie_jar_for_loopback :: proc(cfg: ^Curlrc_Proxy, url: string) {
	if curlrc_ensure_loopback_bypass && is_loopback_http_url(url) {
		cfg.has_cookie_jar = false
		cfg.cookie_jar = ""
	}
}

@(private)
begin_curlrc_transfer :: proc(url := "") -> (cfg: Curlrc_Proxy, cookie_jar_target: string, saw_nonempty_cookie_file: bool, locked: bool) {
	cfg = load_curlrc()
	isolate_cookie_jar_for_loopback(&cfg, url)
	if is_cookie_jar_file(cfg) {
		sync.mutex_lock(&cookie_jar_mu)
		cookie_jar_target = cfg.cookie_jar
		saw_nonempty_cookie_file = cookie_files_have_data(cfg.cookie_files[:])
		locked = true
	}
	return
}

// apply_curlrc_config forwards one parsed .curlrc configuration to a
// handle; split from apply_curlrc_proxy so tests can drive it with a
// fake libcurl instead of the developer's real .curlrc. The false
// cases are those documented on apply_curlrc_proxy.
@(private)
apply_curlrc_config :: proc(api: ^Curl_API, h: ^CURL, cfg: ^Curlrc_Proxy, url := "", defer_cookie_jar := false) -> bool {
	// Test-only loopback isolation (see
	// curlrc_ensure_loopback_bypass): scoped to this transfer's
	// URL, never written back into cfg, so a shared parallel
	// config keeps the full restriction for non-loopback slots.
	loopback_fixture := curlrc_ensure_loopback_bypass && is_loopback_http_url(url)
	if cfg.invalid_max_redirs || cfg.invalid_ssl_version || cfg.invalid_ssl_reqd || cfg.invalid_cert_status ||
	   cfg.invalid_auth_toggle || cfg.invalid_header_file || cfg.invalid_aws_sigv4 || cfg.invalid_max_time ||
	   cfg.invalid_max_filesize {
		// Fail closed before touching the handle: running with
		// the default cap (or no TLS ceiling) would silently
		// loosen (or tighten) a limit the operator tried to
		// configure, and running without an unreadable header
		// file's headers would send the transfer without the
		// credentials the operator configured.
		return false
	}
	set_string_option :: proc(api: ^Curl_API, h: ^CURL, opt: option, value: string) {
		value_c, err := strings.clone_to_cstring(value, context.allocator)
		if err == nil {
			api.easy_setopt(h, opt, value_c)
			delete(value_c, context.allocator)
		}
	}
	if cfg.has_proxy {
		set_string_option(api, h, .PROXY, cfg.proxy)
	}
	if cfg.has_proxy_type {
		api.easy_setopt(h, .PROXYTYPE, cfg.proxy_type)
	}
	if cfg.has_noproxy {
		noproxy := cfg.noproxy
		if loopback_fixture {
			noproxy = noproxy_with_loopback(noproxy)
		}
		set_string_option(api, h, .NOPROXY, noproxy)
	}
	if cfg.has_proxy_user {
		set_string_option(api, h, .PROXYUSERPWD, cfg.proxy_user)
	}
	// Origin credentials: an empty value is not forwarded
	// (libcurl treats it as an error, not a reset), matching
	// the CA/client-cert settings below.
	if cfg.has_user && len(cfg.user) > 0 {
		set_string_option(api, h, .USERPWD, cfg.user)
	}
	if cfg.has_http_auth {
		// Fail closed: a rejected method (CURLE_NOT_BUILT_IN for
		// e.g. NTLM in a build without it) leaves the default
		// Basic mask, so proceeding would send USERPWD as Basic
		// credentials the user never configured.
		if api.easy_setopt(h, .HTTPAUTH, cfg.http_auth) != .E_OK {
			return false
		}
	}
	if cfg.has_aws_sigv4 {
		// Fail closed like HTTPAUTH: a libcurl that rejects
		// AWS_SIGV4 (pre-7.75, or built without SigV4) would
		// otherwise send USERPWD under whatever mask remains
		// — Basic by default — leaking the signing secret.
		aws_c, aws_err := strings.clone_to_cstring(cfg.aws_sigv4, context.allocator)
		if aws_err != nil {
			return false
		}
		aws_rc := api.easy_setopt(h, .AWS_SIGV4, aws_c)
		delete(aws_c, context.allocator)
		if aws_rc != .E_OK {
			return false
		}
	}
	if cfg.has_oauth2_bearer {
		// Fail closed like AWS_SIGV4: a libcurl that rejects
		// XOAUTH2_BEARER would otherwise send the transfer
		// without the configured token.
		bearer_c, bearer_err := strings.clone_to_cstring(cfg.oauth2_bearer, context.allocator)
		if bearer_err != nil {
			return false
		}
		bearer_rc := api.easy_setopt(h, .XOAUTH2_BEARER, bearer_c)
		delete(bearer_c, context.allocator)
		if bearer_rc != .E_OK {
			return false
		}
	}
	// Cookie authentication fails closed like the bearer token:
	// a libcurl that rejects COOKIE/COOKIEFILE must not send
	// the transfer unauthenticated. An empty cookie file is
	// forwarded verbatim (it enables the cookie engine).
	apply_cookie_option :: proc(api: ^Curl_API, h: ^CURL, opt: option, value: string) -> bool {
		value_c, value_err := strings.clone_to_cstring(value, context.allocator)
		if value_err != nil {
			return false
		}
		value_rc := api.easy_setopt(h, opt, value_c)
		delete(value_c, context.allocator)
		return value_rc == .E_OK
	}
	if cfg.has_cookie && !apply_cookie_option(api, h, .COOKIE, cfg.cookie) {
		return false
	}
	for cookie_file in cfg.cookie_files {
		if !apply_cookie_option(api, h, .COOKIEFILE, cookie_file) {
			return false
		}
	}
	if cfg.has_cookie_jar {
		// Enable the cookie engine when only cookie-jar is set so
		// Set-Cookie headers received during redirects are captured.
		if len(cfg.cookie_jar) > 0 && len(cfg.cookie_files) == 0 {
			if !apply_cookie_option(api, h, .COOKIEFILE, "") {
				return false
			}
		}
		if !defer_cookie_jar && !apply_cookie_option(api, h, .COOKIEJAR, cfg.cookie_jar) {
			return false
		}
	}
	// Netrc credentials: forward the configured mode and file.
	// A netrc-file alone implies required netrc (as in the curl
	// tool); an explicit netrc/netrc-optional mode wins over that
	// implication in either order, preserving the required vs
	// optional distinction. An empty file path is not forwarded
	// (libcurl treats it as an error, not a reset). The existing
	// `user` handling above is unchanged.
	if cfg.has_netrc_file && len(cfg.netrc_file) > 0 {
		set_string_option(api, h, .NETRC_FILE, cfg.netrc_file)
	}
	if cfg.netrc_optional {
		api.easy_setopt(h, .NETRC, CURL_NETRC_OPTIONAL)
	} else if cfg.netrc_required {
		api.easy_setopt(h, .NETRC, CURL_NETRC_REQUIRED)
	} else if cfg.has_netrc {
		api.easy_setopt(h, .NETRC, cfg.netrc)
	} else if cfg.has_netrc_file && len(cfg.netrc_file) > 0 {
		api.easy_setopt(h, .NETRC, CURL_NETRC_REQUIRED)
	}
	// Protocol restrictions fail closed: an empty allowed set
	// (e.g. `proto = "-all"`) or a list libcurl rejects must not
	// degrade to an unrestricted transfer. The _STR options need
	// libcurl 7.85; the loader accepts older libcurl.so.4 (e.g.
	// Ubuntu 22.04's 7.81), which rejects them as unknown, so on
	// rejection fall back to the legacy protocol-mask option
	// carrying the same restriction. A libcurl built without
	// some named protocol also rejects the whole _STR list; the
	// mask still restricts to the same set (transfers in an
	// unbuilt protocol fail at perform), so it covers that too.
	// Only when the set has no mask representation (or the mask
	// itself is rejected) retry with only the schemes ubrew can
	// actually fetch — a stricter subset, never a weaker one —
	// before giving up.
	set_protocols :: proc(api: ^Curl_API, h: ^CURL, str_opt, mask_opt: option, expanded: string) -> bool {
		if len(expanded) == 0 {
			return false
		}
		expanded_c, err := strings.clone_to_cstring(expanded, context.allocator)
		if err != nil {
			return false
		}
		rc := api.easy_setopt(h, str_opt, expanded_c)
		delete(expanded_c, context.allocator)
		if rc == .E_OK {
			return true
		}
		if mask, mask_ok := curlrc_protocol_mask(expanded); mask_ok {
			if api.easy_setopt(h, mask_opt, mask) == .E_OK {
				return true
			}
		}
		subset := make([dynamic]string, context.temp_allocator)
		for proto in strings.split(expanded, ",", context.temp_allocator) {
			switch proto {
			case "http", "https", "ftp", "ftps", "file":
				append(&subset, proto)
			}
		}
		if len(subset) == 0 {
			return false
		}
		subset_c, serr := strings.clone_to_cstring(strings.join(subset[:], ",", context.temp_allocator), context.allocator)
		if serr != nil {
			return false
		}
		rc = api.easy_setopt(h, str_opt, subset_c)
		delete(subset_c, context.allocator)
		return rc == .E_OK
	}
	proto := cfg.proto
	proto_redir := cfg.proto_redir
	if loopback_fixture {
		proto = protocols_with_http(proto)
		proto_redir = protocols_with_http(proto_redir)
	}
	if cfg.has_proto && !set_protocols(api, h, .PROTOCOLS_STR, .PROTOCOLS, proto) {
		return false
	}
	if cfg.has_proto_redir && !set_protocols(api, h, .REDIR_PROTOCOLS_STR, .REDIR_PROTOCOLS, proto_redir) {
		return false
	}
	if cfg.has_proto_default {
		// Fail closed like the protocol restrictions: a libcurl
		// that rejects DEFAULT_PROTOCOL would guess HTTP for a
		// scheme-less source and send forwarded USERPWD in
		// cleartext. The value forwards verbatim, empty
		// included, as in the curl tool: libcurl then refuses a
		// scheme-less URL at perform instead of guessing HTTP,
		// where forwarding nothing on a fresh handle would
		// restore that guess. Order against CURLOPT_URL does
		// not matter: libcurl resolves the scheme at perform.
		proto_default_c, proto_default_err := strings.clone_to_cstring(cfg.proto_default, context.allocator)
		if proto_default_err != nil {
			return false
		}
		proto_default_rc := api.easy_setopt(h, .DEFAULT_PROTOCOL, proto_default_c)
		delete(proto_default_c, context.allocator)
		if proto_default_rc != .E_OK {
			return false
		}
	}
	if cfg.has_ssl_reqd {
		// Fail closed like the protocol restrictions: a libcurl
		// that rejects USE_SSL would otherwise proceed without
		// the TLS requirement and could send forwarded FTP
		// credentials in plaintext.
		use_ssl := CURLUSESSL_ALL if cfg.ssl_reqd else CURLUSESSL_NONE
		if api.easy_setopt(h, .USE_SSL, use_ssl) != .E_OK {
			return false
		}
	}
	if cfg.has_cert_status {
		// Fail closed like ssl-reqd: a libcurl that rejects
		// SSL_VERIFYSTATUS (no OCSP support) would otherwise
		// accept a certificate the configured status check
		// would have refused.
		if api.easy_setopt(h, .SSL_VERIFYSTATUS, c.long(1) if cfg.cert_status else c.long(0)) != .E_OK {
			return false
		}
	}
	if cfg.has_ssl_version {
		// Fail closed like ssl-reqd: a libcurl that rejects
		// SSLVERSION (e.g. no TLS 1.3 support for a tlsv1.3
		// floor) would otherwise negotiate below the
		// configured floor or past the tls-max ceiling.
		if api.easy_setopt(h, .SSLVERSION, cfg.ssl_version) != .E_OK {
			return false
		}
	}
	if cfg.has_proxy_ssl_version {
		// As SSLVERSION above, for the HTTPS-proxy connection.
		if api.easy_setopt(h, .PROXY_SSLVERSION, cfg.proxy_ssl_version) != .E_OK {
			return false
		}
	}
	// Redirect limit: a configured max-redirs wins verbatim
	// over ubrew's default cap of 50 (the curl tool's default),
	// on both transfer paths, since this shared apply is the
	// only place MAXREDIRS is set. 0 refuses redirects and -1
	// is libcurl's unlimited, both forwarded as configured.
	max_redirs := cfg.max_redirs if cfg.has_max_redirs else c.long(50)
	if api.easy_setopt(h, .MAXREDIRS, max_redirs) != .E_OK {
		return false
	}
	if cfg.has_max_filesize {
		if api.easy_setopt(h, .MAXFILESIZE_LARGE, c.longlong(cfg.max_filesize)) != .E_OK {
			return false
		}
	}
	if cfg.has_preproxy {
		set_string_option(api, h, .PRE_PROXY, cfg.preproxy)
	}
	if cfg.has_proxytunnel {
		api.easy_setopt(h, .HTTPPROXYTUNNEL, c.long(1) if cfg.proxytunnel else c.long(0))
	}
	if cfg.has_proxy_auth {
		// As HTTPAUTH above: a rejected proxy method must not
		// degrade to Basic proxy credentials.
		if api.easy_setopt(h, .PROXYAUTH, cfg.proxy_auth) != .E_OK {
			return false
		}
	}
	// Public-key pins fail closed: a pin libcurl cannot apply
	// (built without pinning support) must refuse the transfer
	// rather than proceed unpinned. An empty value clears the
	// pin, as in the curl tool, and forwards nothing (on a
	// fresh handle that is the cleared state). The proxy
	// pin is separate: the origin pin does not cover the proxy
	// connection that receives Proxy-Authorization credentials.
	// CRL lists below share the same checked setter.
	apply_checked_string :: proc(api: ^Curl_API, h: ^CURL, opt: option, value: string) -> bool {
		if len(value) == 0 {
			return true
		}
		value_c, value_err := strings.clone_to_cstring(value, context.allocator)
		if value_err != nil {
			return false
		}
		value_rc := api.easy_setopt(h, opt, value_c)
		delete(value_c, context.allocator)
		return value_rc == .E_OK
	}
	if cfg.has_pinned_pubkey && !apply_checked_string(api, h, .PINNEDPUBLICKEY, cfg.pinned_pubkey) {
		return false
	}
	if cfg.has_proxy_pinned_pubkey &&
	   !apply_checked_string(api, h, .PROXY_PINNEDPUBLICKEY, cfg.proxy_pinned_pubkey) {
		return false
	}
	// SSH host-key verification, fail closed: an sftp/scp
	// source (or a redirect policy that can land on one, which
	// only a configured proto-redir can do — libcurl's redirect
	// defaults exclude SSH) must verify the host key before
	// authentication, or an impersonated source receives the
	// forwarded credentials ahead of checksum verification.
	// The configured knownhosts/hostpub* settings forward
	// checked; with none configured, ~/.ssh/known_hosts is the
	// default. No verification source at all — no pin, and no
	// known-hosts file (or one explicitly cleared in .curlrc)
	// — refuses the transfer rather than authenticate
	// unchecked. Non-SSH transfers set none of these options:
	// a libcurl built without SSH rejects them, and that must
	// not break ordinary HTTPS downloads.
	ssh_source := curlrc_url_is_ssh(url, cfg.proto_default if cfg.has_proto_default else "")
	if !ssh_source && cfg.has_proto_redir && curlrc_redirect_can_reach_ssh(cfg, url, proto) {
		for proto in strings.split(cfg.proto_redir, ",", context.temp_allocator) {
			if proto == "sftp" || proto == "scp" {
				ssh_source = true
				break
			}
		}
	}
	if ssh_source {
		known_hosts := cfg.known_hosts
		if !cfg.has_known_hosts {
			known_hosts = ssh_default_known_hosts(ssh_home_dir())
			if len(known_hosts) > 0 && !ssh_known_hosts_is_file(known_hosts) {
				known_hosts = ""
			}
		}
		has_pin := (cfg.has_host_pub_md5 && len(cfg.host_pub_md5) > 0) ||
			(cfg.has_host_pub_sha256 && len(cfg.host_pub_sha256) > 0)
		if len(known_hosts) == 0 && !has_pin {
			return false
		}
		if len(known_hosts) > 0 &&
		   !apply_checked_string(api, h, .SSH_KNOWNHOSTS, known_hosts) {
			return false
		}
		if cfg.has_host_pub_md5 &&
		   !apply_checked_string(api, h, .SSH_HOST_PUBLIC_KEY_MD5, cfg.host_pub_md5) {
			return false
		}
		if cfg.has_host_pub_sha256 &&
		   !apply_checked_string(api, h, .SSH_HOST_PUBLIC_KEY_SHA256, cfg.host_pub_sha256) {
			return false
		}
		// The configured `key` is the SSH private key for
		// sftp/scp sources: CURLOPT_SSLKEY below is TLS-only,
		// so without SSH_PRIVATE_KEYFILE libcurl tries only
		// its default key files and a source needing the
		// configured key fails authentication. Checked like
		// the host-key settings: a libcurl built without SSH
		// must refuse rather than authenticate with a
		// different (default) key. SSLKEY still forwards for
		// HTTPS client certificates below.
		if cfg.has_key && len(cfg.key) > 0 &&
		   !apply_checked_string(api, h, .SSH_PRIVATE_KEYFILE, cfg.key) {
			return false
		}
	}
	apply_checked_string_allow_empty :: proc(api: ^Curl_API, h: ^CURL, opt: option, value: string) -> bool {
		value_c, value_err := strings.clone_to_cstring(value, context.allocator)
		if value_err != nil {
			return false
		}
		value_rc := api.easy_setopt(h, opt, value_c)
		delete(value_c, context.allocator)
		return value_rc == .E_OK
	}
	// Cipher restrictions fail closed like the pins: a list
	// libcurl rejects (unknown suite, TLS backend without
	// cipher control) must refuse rather than negotiate a
	// suite the operator excluded. Empty values are forwarded
	// explicitly so a configured empty list is not dropped in
	// favor of defaults.
	if cfg.has_ciphers && !apply_checked_string_allow_empty(api, h, .SSL_CIPHER_LIST, cfg.ciphers) {
		return false
	}
	if cfg.has_tls13_ciphers && !apply_checked_string_allow_empty(api, h, .TLS13_CIPHERS, cfg.tls13_ciphers) {
		return false
	}
	if cfg.has_proxy_ciphers && !apply_checked_string_allow_empty(api, h, .PROXY_SSL_CIPHER_LIST, cfg.proxy_ciphers) {
		return false
	}
	if cfg.has_proxy_tls13_ciphers &&
	   !apply_checked_string_allow_empty(api, h, .PROXY_TLS13_CIPHERS, cfg.proxy_tls13_ciphers) {
		return false
	}
	if cfg.has_cacert && len(cfg.cacert) > 0 {
		set_string_option(api, h, .CAINFO, cfg.cacert)
	}
	if cfg.has_capath && len(cfg.capath) > 0 {
		set_string_option(api, h, .CAPATH, cfg.capath)
	}
	// Proxy CA settings verify an HTTPS proxy itself, separately
	// from the origin CA above; like cacert/capath, an empty value
	// is not forwarded (libcurl treats it as an error, not a reset).
	if cfg.has_proxy_cacert && len(cfg.proxy_cacert) > 0 {
		set_string_option(api, h, .PROXY_CAINFO, cfg.proxy_cacert)
	}
	// Proxy CA settings verify an HTTPS proxy itself; when
	// proxy-capath is unset, capath covers the proxy connection
	// too (matching curl's fallback), while an explicit empty
	// proxy-capath overrides it without forwarding.
	proxy_capath := cfg.capath
	if cfg.has_proxy_capath {
		proxy_capath = cfg.proxy_capath
	}
	if len(proxy_capath) > 0 {
		set_string_option(api, h, .PROXY_CAPATH, proxy_capath)
	}
	// CRL revocation lists fail closed like the pins: a list
	// libcurl cannot apply must refuse rather than accept a
	// revoked certificate. Empty values clear (forward
	// nothing on a fresh handle, like cacert). crlfile also
	// covers the proxy connection, as in the curl tool,
	// unless proxy-crlfile is set explicitly.
	if cfg.has_crlfile && !apply_checked_string(api, h, .CRLFILE, cfg.crlfile) {
		return false
	}
	proxy_crlfile := cfg.crlfile
	if cfg.has_proxy_crlfile {
		proxy_crlfile = cfg.proxy_crlfile
	}
	if (cfg.has_proxy_crlfile || cfg.has_crlfile) &&
	   !apply_checked_string(api, h, .PROXY_CRLFILE, proxy_crlfile) {
		return false
	}
	// Client certificate/key for mutual TLS. Empty values are not
	// forwarded (libcurl treats them as an error, not a reset),
	// matching the CA settings above.
	if cfg.has_cert && len(cfg.cert) > 0 {
		set_string_option(api, h, .SSLCERT, cfg.cert)
	}
	if cfg.has_cert_type && len(cfg.cert_type) > 0 {
		set_string_option(api, h, .SSLCERTTYPE, cfg.cert_type)
	}
	if cfg.has_key && len(cfg.key) > 0 {
		set_string_option(api, h, .SSLKEY, cfg.key)
	}
	if cfg.has_key_type && len(cfg.key_type) > 0 {
		set_string_option(api, h, .SSLKEYTYPE, cfg.key_type)
	}
	if cfg.has_key_passwd && len(cfg.key_passwd) > 0 {
		set_string_option(api, h, .KEYPASSWD, cfg.key_passwd)
	}
	// HTTPS-proxy client certificate/key, separate from the
	// origin settings above. Checked like the pins: a libcurl
	// that rejects these (built without HTTPS-proxy support)
	// must refuse rather than connect to the proxy without the
	// configured mutual-TLS identity. Empty values clear
	// (forward nothing on a fresh handle, like cacert).
	if cfg.has_proxy_cert && !apply_checked_string(api, h, .PROXY_SSLCERT, cfg.proxy_cert) {
		return false
	}
	if cfg.has_proxy_cert_type && !apply_checked_string(api, h, .PROXY_SSLCERTTYPE, cfg.proxy_cert_type) {
		return false
	}
	if cfg.has_proxy_key && !apply_checked_string(api, h, .PROXY_SSLKEY, cfg.proxy_key) {
		return false
	}
	if cfg.has_proxy_key_type && !apply_checked_string(api, h, .PROXY_SSLKEYTYPE, cfg.proxy_key_type) {
		return false
	}
	if cfg.has_proxy_key_passwd && !apply_checked_string(api, h, .PROXY_KEYPASSWD, cfg.proxy_key_passwd) {
		return false
	}
	// HSTS cache: enable and forward the configured file so a
	// matching unexpired entry upgrades HTTP to HTTPS before
	// forwarded origin credentials are sent, as the curl tool
	// did. Fail closed when libcurl rejects either option
	// (pre-7.74 has no HSTS): proceeding would send those
	// credentials over plaintext HTTP. An empty filename
	// (`hsts = ""`) is in-memory HSTS in libcurl, not a clear:
	// forward it directly, since apply_checked_string skips
	// empty values. Only no-hsts (has_hsts=false) forwards
	// nothing. Loopback fixtures skip it like the protocol
	// restriction (see curlrc_ensure_loopback_bypass): a
	// developer cache entry for localhost must not upgrade the
	// plain-HTTP fixture server to TLS.
	if cfg.has_hsts && !loopback_fixture {
		if api.easy_setopt(h, .HSTS_CTRL, CURLHSTS_ENABLE) != .E_OK {
			return false
		}
		hsts_c, hsts_err := strings.clone_to_cstring(cfg.hsts, context.allocator)
		if hsts_err != nil {
			return false
		}
		hsts_rc := api.easy_setopt(h, .HSTS, hsts_c)
		delete(hsts_c, context.allocator)
		if hsts_rc != .E_OK {
			return false
		}
	}
	// Loopback fixtures bypass the proxy (see
	// curlrc_ensure_loopback_bypass), so proxy headers are
	// meaningless for them; forwarding them also populated the
	// process-global proxy-header cache from a fixture test,
	// leaving its entry allocated past the test's end.
	if len(cfg.proxy_headers) > 0 && !loopback_fixture {
		if list := proxy_header_list(api, cfg.proxy_headers[:]); list != nil {
			api.easy_setopt(h, .PROXYHEADER, list)
			cfg.borrowed_proxy_list = list
		}
	}
	return true
}

configure_common :: proc(
	api: ^Curl_API,
	h: ^CURL,
	url: string,
	headers: []string,
	connect_timeout: c.long = 30,
	timeout: c.long = 0,
	accept_encoding: bool = true,
) -> (list: ^slist, proxy_list: ^slist, ok: bool) {
	cfg := load_curlrc()
	return configure_common_cfg(api, h, url, headers, &cfg, connect_timeout, timeout, accept_encoding, false)
}

@(private)
configure_common_cfg :: proc(
	api: ^Curl_API,
	h: ^CURL,
	url: string,
	headers: []string,
	cfg: ^Curlrc_Proxy,
	connect_timeout: c.long = 30,
	timeout: c.long = 0,
	accept_encoding: bool = true,
	defer_cookie_jar: bool = false,
) -> (list: ^slist, proxy_list: ^slist, ok: bool) {
	url_c, err := strings.clone_to_cstring(url, context.allocator)
	if err != nil {
		return nil, nil, false
	}
	api.easy_setopt(h, .URL, url_c)
	delete(url_c, context.allocator)

	apply_ca_bundle(api, h)
	cfg.borrowed_proxy_list = nil
	if !apply_curlrc_config(api, h, cfg, url, defer_cookie_jar) {
		proxy_header_release(api, cfg.borrowed_proxy_list)
		return nil, nil, false
	}
	proxy_list = cfg.borrowed_proxy_list
	// MAXREDIRS is set by apply_curlrc_config above (configured
	// max-redirs, else the default cap of 50); do not reset it here.
	api.easy_setopt(h, .FOLLOWLOCATION, c.long(1))
	api.easy_setopt(h, .USERAGENT, cstring("ubrew"))
	if accept_encoding {
		api.easy_setopt(h, .ACCEPT_ENCODING, cstring(""))
	}
	api.easy_setopt(h, .HTTP_VERSION, c.long(HTTP_VERSION_2TLS))
	api.easy_setopt(h, .NOSIGNAL, c.long(1))
	api.easy_setopt(h, .CONNECTTIMEOUT, connect_timeout)
	apply_transfer_timeout(api, h, timeout, cfg.max_time_ms, cfg.has_max_time)

	hdr_ok: bool
	// The returned slist carries the merged .curlrc + caller
	// headers and is freed by the caller after the transfer, so
	// the configured headers outlive the perform.
	list, hdr_ok = build_headers_slist(api, merge_curlrc_headers(cfg.headers[:], headers)[:])
	if !hdr_ok {
		proxy_header_release(api, proxy_list)
		return nil, nil, false
	}
	if list != nil {
		api.easy_setopt(h, .HTTPHEADER, list)
	}
	return list, proxy_list, true
}

is_http_error :: proc(api: ^Curl_API, h: ^CURL) -> bool {
	status: c.long
	if api.easy_getinfo(h, .RESPONSE_CODE, &status) != .E_OK {
		return true
	}
	if status == 0 {
		// Non-HTTP schemes (e.g. file://) complete easy_perform with .E_OK and no HTTP status.
		return false
	}
	return status < 200 || status >= 400
}

is_not_modified :: proc(api: ^Curl_API, h: ^CURL) -> bool {
	status: c.long
	return api.easy_getinfo(h, .RESPONSE_CODE, &status) == .E_OK && status == 304
}

// ── Public API ───────────────────────────────────────────────────────────

// progress_state tracks single-download stderr hash-bar output without
// requiring Odin's implicit context inside libcurl's C callback.
progress_state :: struct {
	last_pct: int,
	printed:  bool,
}

@(private)
progress_cb :: proc "c" (clientp: rawptr, dltotal, dlnow, ultotal, ulnow: off_t) -> c.int {
	if clientp == nil || dltotal <= 0 {
		return 0
	}
	ps := (^progress_state)(clientp)
	pct := int((dlnow * 100) / dltotal)
	if pct < 0 {
		pct = 0
	} else if pct > 100 {
		pct = 100
	}
	if ps.printed && pct != 100 && pct < ps.last_pct + 2 {
		return 0
	}
	ps.last_pct = pct
	ps.printed = true

	BAR_WIDTH :: 40
	filled := (pct * BAR_WIDTH) / 100
	buf: [64]u8
	pos := 0
	buf[pos] = '\r'; pos += 1
	buf[pos] = '[';  pos += 1
	for i in 0 ..< BAR_WIDTH {
		buf[pos] = '#' if i < filled else ' '
		pos += 1
	}
	buf[pos] = ']'; pos += 1
	buf[pos] = ' '; pos += 1
	if pct >= 100 {
		buf[pos] = '1'; pos += 1
		buf[pos] = '0'; pos += 1
		buf[pos] = '0'; pos += 1
	} else {
		buf[pos] = ' '; pos += 1
		buf[pos] = u8('0' + (pct / 10)) if pct >= 10 else ' '
		pos += 1
		buf[pos] = u8('0' + (pct % 10)); pos += 1
	}
	buf[pos] = '%'; pos += 1
	_ = posix.write(posix.STDERR_FILENO, raw_data(buf[:pos]), c.size_t(pos))
	return 0
}

fetch_to_file :: proc(
	url, out_path: string,
	headers: []string = nil,
	connect_timeout: c.long = 30,
	timeout: c.long = 0,
	show_progress: bool = false,
	accept_encoding: bool = true,
) -> bool {
	api, aok := ensure_curl()
	if !aok {
		return false
	}

	// Stage to a unique, exclusively created sibling temp file (O_CREAT|O_EXCL
	// via os.create_temp_file) and rename only after a successful 2xx/3xx
	// transfer. Prevents both concurrent `.part` collisions and symlink
	// truncation attacks in shared temp directories.
	stage_dir := "."
	if slash := strings.last_index_byte(out_path, '/'); slash >= 0 {
		stage_dir = out_path[:slash] if slash > 0 else "/"
	}
	f, ferr := os.create_temp_file(stage_dir, ".ubrew_dl_*.part")
	if ferr != nil {
		return false
	}
	part_path := strings.clone(os.name(f), context.allocator)
	defer delete(part_path, context.allocator)
	file_closed := false
	defer if !file_closed {
		_ = os.close(f)
	}
	promoted := false
	defer if !promoted {
		_ = os.remove(part_path)
	}

	ss := file_sink_state{fd = posix.FD(os.fd(f))}
	h := api.easy_init()
	if h == nil {
		return false
	}
	curlrc_cfg, cj_target, cj_force, cj_locked := begin_curlrc_transfer(url)
	defer if cj_locked {
		sync.mutex_unlock(&cookie_jar_mu)
	}
	defer api.easy_cleanup(h)

	list, proxy_list, ok := configure_common_cfg(api, h, url, headers, &curlrc_cfg, connect_timeout, timeout, accept_encoding, cj_locked)
	if !ok {
		return false
	}
	defer if list != nil {
		api.slist_free_all(list)
	}
	defer proxy_header_release(api, proxy_list)

	api.easy_setopt(h, .WRITEDATA, &ss)
	api.easy_setopt(h, .WRITEFUNCTION, write_to_file_cb)
	// Abort 4xx/5xx at the status line instead of transferring the
	// error body into the staging file only to discard it after the
	// status check below. fetch_to_file only: fetch_parallel must
	// keep completed 404s classifiable as .Not_Found, which a
	// FAILONERROR transfer error would mask as a transport failure.
	// 304 is below 400, so conditional fetches are unaffected.
	api.easy_setopt(h, .FAILONERROR, c.long(1))

	ps := progress_state{last_pct = -100}
	if show_progress {
		api.easy_setopt(h, .NOPROGRESS, c.long(0))
		api.easy_setopt(h, .XFERINFODATA, &ps)
		api.easy_setopt(h, .XFERINFOFUNCTION, progress_cb)
	}

	perf_code := api.easy_perform(h)
	if ps.printed {
		nl := [1]u8{'\n'}
		_ = posix.write(posix.STDERR_FILENO, raw_data(nl[:]), 1)
	}
	if cj_locked && !persist_cookie_jar_from_handle(api, h, cj_target, cj_force) {
		return false
	}
	if perf_code != .E_OK {
		return false
	}
	if is_http_error(api, h) {
		return false
	}
	if is_not_modified(api, h) {
		// Caller-supplied conditional headers can yield a 304 with an empty
		// body; the existing destination stays untouched, as in
		// fetch_parallel. Remove the staging file explicitly so a cleanup
		// failure (e.g. the destination directory turned read-only during
		// the request) is reported instead of discarded by the deferred
		// cleanup, matching fetch_parallel's aggregate result.
		if os.close(f) != nil {
			file_closed = true
			return false
		}
		file_closed = true
		if os.remove(part_path) != nil {
			return false
		}
		promoted = true // staging file gone; nothing for the defer to drop
		return true
	}
	if os.close(f) != nil {
		file_closed = true
		return false
	}
	file_closed = true
	if os.rename(part_path, out_path) != nil {
		return false
	}
	promoted = true
	return true
}

fetch_buffer :: proc(
	url: string,
	buf: []u8,
	headers: []string = nil,
	connect_timeout: c.long = 30,
	timeout: c.long = 0,
) -> (n: int, ok: bool) {
	api, aok := ensure_curl()
	if !aok {
		return 0, false
	}

	ss := buffer_sink_state{buf = buf}
	h := api.easy_init()
	if h == nil {
		return 0, false
	}
	curlrc_cfg, cj_target, cj_force, cj_locked := begin_curlrc_transfer(url)
	defer if cj_locked {
		sync.mutex_unlock(&cookie_jar_mu)
	}
	defer api.easy_cleanup(h)

	list, proxy_list, cok := configure_common_cfg(api, h, url, headers, &curlrc_cfg, connect_timeout, timeout, true, cj_locked)
	if !cok {
		return 0, false
	}
	defer if list != nil {
		api.slist_free_all(list)
	}
	defer proxy_header_release(api, proxy_list)

	api.easy_setopt(h, .WRITEDATA, &ss)
	api.easy_setopt(h, .WRITEFUNCTION, write_to_buffer_cb)

	perf_code := api.easy_perform(h)
	if cj_locked && !persist_cookie_jar_from_handle(api, h, cj_target, cj_force) {
		return 0, false
	}
	if perf_code != .E_OK {
		return 0, false
	}
	if is_http_error(api, h) {
		return 0, false
	}
	return ss.n, true
}

head_status :: proc(
	url: string,
	headers: []string = nil,
	connect_timeout: c.long = 30,
	timeout: c.long = 0,
) -> c.long {
	api, aok := ensure_curl()
	if !aok {
		return 0
	}

	h := api.easy_init()
	if h == nil {
		return 0
	}
	curlrc_cfg, cj_target, cj_force, cj_locked := begin_curlrc_transfer(url)
	defer if cj_locked {
		sync.mutex_unlock(&cookie_jar_mu)
	}
	defer api.easy_cleanup(h)

	list, proxy_list, cok := configure_common_cfg(api, h, url, headers, &curlrc_cfg, connect_timeout, timeout, true, cj_locked)
	if !cok {
		return 0
	}
	defer if list != nil {
		api.slist_free_all(list)
	}
	defer proxy_header_release(api, proxy_list)

	api.easy_setopt(h, .WRITEFUNCTION, write_discard_cb)
	api.easy_setopt(h, .NOBODY, c.long(1))

	perf_code := api.easy_perform(h)
	if cj_locked && !persist_cookie_jar_from_handle(api, h, cj_target, cj_force) {
		return 0
	}
	if perf_code != .E_OK {
		return 0
	}
	status: c.long
	if api.easy_getinfo(h, .RESPONSE_CODE, &status) == .E_OK {
		return status
	}
	return 0
}

// Fetch_Parallel_Outcome classifies one fetch_parallel transfer.
// Not_Found is a completed HTTP 404: the candidate simply does not
// exist, which speculative-probe callers must tell apart from a
// transport failure (Failed: DNS/connect/TLS/timeout, another HTTP
// error status, or a local staging failure). Error bodies are never
// promoted to the destination in either case.
Fetch_Parallel_Outcome :: enum {
	Failed,
	Ok,
	Not_Found,
}

// fetch_parallel_outcome folds one completed transfer into its
// per-transfer classification. A local staging failure (promotion,
// close, or staging-file cleanup) is Failed even when the transfer
// itself succeeded (304) or completed as a 404: the destination or
// its staging file was left in an unproven state, so neither Ok nor
// the speculative-probe Not_Found may be reported for it.
@(private)
fetch_parallel_outcome :: proc(transfer_ok, is_not_found, staging_failed: bool) -> Fetch_Parallel_Outcome {
	if staging_failed {
		return .Failed
	}
	if transfer_ok {
		return .Ok
	}
	if is_not_found {
		return .Not_Found
	}
	return .Failed
}

// discard_part_path removes a parallel staging file, freeing
// its path string on success. When removal fails (transient or
// permission error) the path moves to retained instead of being
// cleared, so the batch's outer defer retries the removal at
// the end rather than orphaning a `.ubrew_dl_*.part` file whose
// name nothing remembers -- including when the slot is reused
// for the next transfer. Returns whether removal succeeded.
@(private)
discard_part_path :: proc(retained: ^[dynamic]string, part_path: string) -> bool {
	if os.remove(part_path) == nil {
		delete(part_path, context.allocator)
		return true
	}
	append(retained, part_path)
	return false
}

fetch_parallel :: proc(
	urls, out_files: []string,
	headers: []string = nil,
	z_files: []string = nil,
	connect_timeout: c.long = 30,
	timeout: c.long = 0,
	accept_encoding: bool = true,
) -> bool {
	return fetch_parallel_outcomes(urls, out_files, headers, z_files, connect_timeout, timeout, accept_encoding, nil)
}

// fetch_parallel_outcomes is fetch_parallel plus per-transfer
// classification: when outcomes is non-nil it must have one entry per
// URL and is filled for every transfer (Failed unless proven Ok or a
// completed 404). The bool result keeps fetch_parallel's contract:
// true only when every transfer succeeded.
fetch_parallel_outcomes :: proc(
	urls, out_files: []string,
	headers: []string = nil,
	z_files: []string = nil,
	connect_timeout: c.long = 30,
	timeout: c.long = 0,
	accept_encoding: bool = true,
	outcomes: []Fetch_Parallel_Outcome = nil,
) -> bool {
	if len(urls) != len(out_files) || len(urls) == 0 {
		return false
	}
	if outcomes != nil && len(outcomes) != len(urls) {
		return false
	}
	for &outcome in outcomes {
		outcome = .Failed
	}
	api, aok := ensure_curl()
	if !aok {
		return false
	}

	multi := api.multi_init()
	if multi == nil {
		return false
	}
	defer api.multi_cleanup(multi)

	// One .curlrc snapshot for the whole batch: headers merge
	// ahead of the caller-supplied ones here, and every slot
	// applies this same snapshot's proxy/CA/protocol policy.
	// Rereading the config per slot could pair the batch's
	// snapshotted credentials with a rotated trust policy.
	curlrc_cfg := load_curlrc()
	if curlrc_ensure_loopback_bypass && len(urls) > 0 {
		all_loopback := true
		for u in urls {
			if !is_loopback_http_url(u) {
				all_loopback = false
				break
			}
		}
		if all_loopback {
			curlrc_cfg.has_cookie_jar = false
			curlrc_cfg.cookie_jar = ""
		}
	}
	if curlrc_cfg.invalid_header_file {
		// An unreadable header/proxy-header `@file`: refuse the
		// batch up front (every slot's apply_curlrc_config would
		// refuse anyway) rather than staging files for transfers
		// that must not run without the configured headers.
		return false
	}
	shared_headers, hdr_ok := build_headers_slist(api, merge_curlrc_headers(curlrc_cfg.headers[:], headers)[:])
	if !hdr_ok {
		return false
	}
	defer if shared_headers != nil {
		api.slist_free_all(shared_headers)
	}

	// Keep at most MAX_PARALLEL_WINDOW active handles + output fds open at
	// once (matching curl --parallel's default of 50) so large batches never
	// exhaust the process file-descriptor limit.
	Parallel_Slot :: struct {
		handle:    ^CURL,
		file:      ^os.File,
		part_path: string,
		proxy_list: ^slist, // borrowed proxy-header list, released with the handle
		out_path:  string,
		sink:      file_sink_state,
		active:    bool,
		idx:       int, // index into urls/outcomes
	}
	// Coordinate cookie-jar persistence across parallel handles:
	// serialize transfers (window=1) on one reused easy handle so
	// libcurl preserves the full in-memory cookie store (including
	// domainless Set-Cookie entries and deletions) across slots with
	// no temporary jar on disk, then publish the final jar atomically
	// via checked temp-sibling I/O before releasing cookie_jar_mu.
	target_cookie_jar := ""
	shared_handle: ^CURL = nil
	cookies_initialized := false
	cookie_store_nonempty := false
	serialize_cookie_jar := is_cookie_jar_file(curlrc_cfg)
	if serialize_cookie_jar {
		if api.easy_reset == nil {
			return false
		}
		sync.mutex_lock(&cookie_jar_mu)
		target_cookie_jar = curlrc_cfg.cookie_jar
		cookie_store_nonempty = cookie_files_have_data(curlrc_cfg.cookie_files[:])
		shared_handle = api.easy_init()
		if shared_handle == nil {
			sync.mutex_unlock(&cookie_jar_mu)
			return false
		}
	}
	defer if serialize_cookie_jar {
		sync.mutex_unlock(&cookie_jar_mu)
	}
	defer if shared_handle != nil {
		api.easy_cleanup(shared_handle)
	}

	window := 1 if serialize_cookie_jar else min(len(urls), MAX_PARALLEL_WINDOW)
	slots := make([]Parallel_Slot, window, context.allocator)
	// Staging paths whose removal failed during the batch;
	// retried once here at the end (see discard_part_path).
	retained_parts := make([dynamic]string, context.allocator)
	defer {
		for part_path in retained_parts {
			_ = os.remove(part_path)
			delete(part_path, context.allocator)
		}
		delete(retained_parts)
	}
	defer {
		for &slot in slots {
			if slot.handle != nil {
				api.multi_remove_handle(multi, slot.handle)
				if shared_handle == nil {
					api.easy_cleanup(slot.handle)
				}
				slot.handle = nil
			}
			proxy_header_release(api, slot.proxy_list)
			slot.proxy_list = nil
			if slot.file != nil {
				_ = os.close(slot.file)
				slot.file = nil
			}
			if len(slot.part_path) > 0 {
				_ = os.remove(slot.part_path)
				delete(slot.part_path, context.allocator)
				slot.part_path = ""
			}
		}
		delete(slots, context.allocator)
	}

	next_idx := 0
	active_count := 0
	completed := 0
	all_ok := true

	spawn_slot :: proc(
		api: ^Curl_API,
		multi: ^CURLM,
		slot: ^Parallel_Slot,
		url, out_path: string,
		shared_headers: ^slist,
		curlrc_cfg: ^Curlrc_Proxy,
		z_file: string,
		connect_timeout, timeout: c.long,
		accept_encoding: bool,
		retained_parts: ^[dynamic]string,
		shared_handle: ^CURL,
		cookies_initialized: bool,
	) -> bool {
		stage_dir := "."
		if slash := strings.last_index_byte(out_path, '/'); slash >= 0 {
			stage_dir = out_path[:slash] if slash > 0 else "/"
		}
		f, ferr := os.create_temp_file(stage_dir, ".ubrew_dl_*.part")
		if ferr != nil {
			return false
		}
		part_path := strings.clone(os.name(f), context.allocator)
		h: ^CURL
		if shared_handle != nil {
			h = shared_handle
			if cookies_initialized {
				api.easy_reset(h)
			}
		} else {
			h = api.easy_init()
		}
		if h == nil {
			_ = os.close(f)
			_ = discard_part_path(retained_parts, part_path)
			return false
		}
		url_c, err := strings.clone_to_cstring(url, context.allocator)
		if err != nil {
			if shared_handle == nil {
				api.easy_cleanup(h)
			}
			_ = os.close(f)
			_ = discard_part_path(retained_parts, part_path)
			return false
		}
		api.easy_setopt(h, .URL, url_c)
		delete(url_c, context.allocator)

		slot.file = f
		slot.part_path = part_path
		slot.out_path = out_path
		slot.sink = file_sink_state{fd = posix.FD(os.fd(f))}
		slot.handle = h
		slot.active = true

		api.easy_setopt(h, .WRITEDATA, &slot.sink)
		api.easy_setopt(h, .WRITEFUNCTION, write_to_file_cb)
		apply_ca_bundle(api, h)
		slot_cfg := curlrc_cfg^
		if shared_handle != nil && cookies_initialized {
			// Keep the cookie engine's in-memory state intact: do not
			// reload the initial cookie files or resurrect deletions.
			slot_cfg.cookie_files = nil
			slot_cfg.has_cookie_jar = false
		}
		slot_cfg.borrowed_proxy_list = nil
		if !apply_curlrc_config(api, h, &slot_cfg, url, shared_handle != nil) {
			// A configured protocol restriction or auth method
			// could not be applied; refuse this transfer instead
			// of running it unrestricted or with Basic credentials.
			if shared_handle == nil {
				api.easy_cleanup(h)
			}
			proxy_header_release(api, slot_cfg.borrowed_proxy_list)
			_ = os.close(f)
			_ = discard_part_path(retained_parts, part_path)
			slot.handle = nil
			slot.file = nil
			slot.part_path = ""
			slot.out_path = ""
			slot.active = false
			return false
		}
		slot.proxy_list = slot_cfg.borrowed_proxy_list
		// MAXREDIRS is set by apply_curlrc_config above (configured
		// max-redirs, else the default cap of 50); do not reset it here.
		api.easy_setopt(h, .FOLLOWLOCATION, c.long(1))
		api.easy_setopt(h, .USERAGENT, cstring("ubrew"))
		if accept_encoding {
			api.easy_setopt(h, .ACCEPT_ENCODING, cstring(""))
		}
		api.easy_setopt(h, .HTTP_VERSION, c.long(HTTP_VERSION_2TLS))
		api.easy_setopt(h, .NOSIGNAL, c.long(1))
		api.easy_setopt(h, .CONNECTTIMEOUT, connect_timeout)
		apply_transfer_timeout(api, h, timeout, curlrc_cfg.max_time_ms, curlrc_cfg.has_max_time)
		if shared_headers != nil {
			api.easy_setopt(h, .HTTPHEADER, shared_headers)
		}
		if len(z_file) > 0 {
			if st, serr := os.stat(z_file, context.temp_allocator); serr == nil {
				secs := time.to_unix_seconds(st.modification_time)
				if secs > 0 {
					api.easy_setopt(h, .TIMECONDITION, c.long(TIMECOND_IFMODSINCE))
					api.easy_setopt(h, .TIMEVALUE_LARGE, off_t(secs))
				}
			}
		}
		if api.multi_add_handle(multi, h) != .OK {
			if shared_handle == nil {
				api.easy_cleanup(h)
			}
			proxy_header_release(api, slot.proxy_list)
			slot.proxy_list = nil
			_ = os.close(f)
			_ = discard_part_path(retained_parts, part_path)
			slot.handle = nil
			slot.file = nil
			slot.part_path = ""
			slot.out_path = ""
			slot.active = false
			return false
		}
		return true
	}

	fill_window := proc(
		api: ^Curl_API,
		multi: ^CURLM,
		slots: []Parallel_Slot,
		urls, out_files, z_files: []string,
		shared_headers: ^slist,
		curlrc_cfg: ^Curlrc_Proxy,
		connect_timeout, timeout: c.long,
		next_idx: ^int,
		active_count: ^int,
		completed: ^int,
		all_ok: ^bool,
		accept_encoding: bool,
		retained_parts: ^[dynamic]string,
		shared_handle: ^CURL,
		cookies_initialized: bool,
	) {
		for &slot in slots {
			if slot.active do continue
			if next_idx^ >= len(urls) do return
			idx := next_idx^
			next_idx^ += 1
			z_file := z_files[idx] if len(z_files) > idx else ""
			// A spawn failure keeps the pre-filled Failed outcome.
			slot.idx = idx
			if spawn_slot(api, multi, &slot, urls[idx], out_files[idx], shared_headers, curlrc_cfg, z_file, connect_timeout, timeout, accept_encoding, retained_parts, shared_handle, cookies_initialized) {
				active_count^ += 1
			} else {
				all_ok^ = false
				completed^ += 1
			}
		}
	}

	fill_window(api, multi, slots, urls, out_files, z_files, shared_headers, &curlrc_cfg, connect_timeout, timeout, &next_idx, &active_count, &completed, &all_ok, accept_encoding, &retained_parts, shared_handle, cookies_initialized)

	running: c.int = 0
	for completed < len(urls) {
		mc := api.multi_perform(multi, &running)
		if mc != .OK && mc != .CALL_MULTI_PERFORM {
			all_ok = false
			break
		}
		for {
			queue: c.int = 0
			msg := api.multi_info_read(multi, &queue)
			if msg == nil {
				break
			}
			if msg.msg == .DONE {
				completed += 1
				curl_ok := msg.data.result == .E_OK
				transfer_ok := curl_ok
				status: c.long = 0
				status_known := false
				cond_unmet: c.long = 0
				if transfer_ok && msg.easy_handle != nil {
					if api.easy_getinfo(msg.easy_handle, .RESPONSE_CODE, &status) != .E_OK {
						transfer_ok = false
					} else {
						status_known = true
						if status != 0 && (status < 200 || status >= 400) {
							transfer_ok = false
						} else {
							_ = api.easy_getinfo(msg.easy_handle, .CONDITION_UNMET, &cond_unmet)
						}
					}
				} else {
					transfer_ok = false
				}
				is_not_found := curl_ok && status_known && status == 404
				if !transfer_ok {
					all_ok = false
				}
				for &slot in slots {
					if slot.active && slot.handle == msg.easy_handle {
						api.multi_remove_handle(multi, slot.handle)
						if shared_handle != nil {
							cookies_initialized = true
							if !cookie_store_nonempty {
								if clines, cok := read_handle_cookies(api, shared_handle, context.temp_allocator); !cok {
									all_ok = false
								} else if len(clines) > 0 {
									cookie_store_nonempty = true
								}
							}
						} else {
							api.easy_cleanup(slot.handle)
						}
						slot.handle = nil
						proxy_header_release(api, slot.proxy_list)
						slot.proxy_list = nil
						close_err: os.Error = nil
						staging_failed := false
						if slot.file != nil {
							close_err = os.close(slot.file)
							slot.file = nil
						}
						if len(slot.part_path) > 0 {
							if transfer_ok && close_err == nil {
								// Promote fresh bytes; on 304 or unmet time condition (e.g. file://)
								// leave any existing destination untouched.
								if status == 304 || cond_unmet != 0 {
									if !discard_part_path(&retained_parts, slot.part_path) {
										staging_failed = true
										all_ok = false
									}
								} else if os.rename(slot.part_path, slot.out_path) != nil {
									// Failed promotion: discard the staging
									// file, retaining its path for the outer
									// retry when even removal fails.
									_ = discard_part_path(&retained_parts, slot.part_path)
									staging_failed = true
									all_ok = false
								} else {
									delete(slot.part_path, context.allocator)
								}
							} else {
								// A close failure means the promoted bytes cannot
								// be trusted; report .Failed for this transfer. A
								// pure transfer failure (e.g. 404) keeps its own
								// outcome below, unless the staging file could
								// not be cleaned up either.
								if !discard_part_path(&retained_parts, slot.part_path) || close_err != nil {
									staging_failed = true
								}
								all_ok = false
							}
							slot.part_path = ""
							slot.out_path = ""
						}
						if outcomes != nil {
							outcomes[slot.idx] = fetch_parallel_outcome(transfer_ok, is_not_found, staging_failed)
						}
						slot.active = false
						active_count -= 1
						break
					}
				}
			}
		}
		fill_window(api, multi, slots, urls, out_files, z_files, shared_headers, &curlrc_cfg, connect_timeout, timeout, &next_idx, &active_count, &completed, &all_ok, accept_encoding, &retained_parts, shared_handle, cookies_initialized)
		if completed >= len(urls) {
			break
		}
		if running == 0 && active_count == 0 && next_idx >= len(urls) {
			break
		}
		if active_count == 0 && next_idx < len(urls) {
			// No transfers in flight (stage creation failed for the
			// whole window): polling an empty multi handle waits the
			// full timeout per refill. Loop to schedule the rest.
			continue
		}
		if api.multi_poll != nil {
			numfds: c.int = 0
			pmc := api.multi_poll(multi, nil, 0, 1000, &numfds)
			if pmc != .OK {
				all_ok = false
				break
			}
		} else {
			time.sleep(5 * time.Millisecond)
		}
	}

	if completed != len(urls) {
		all_ok = false
	}
	if serialize_cookie_jar {
		for &slot in slots {
			if slot.handle != nil {
				api.multi_remove_handle(multi, slot.handle)
				slot.handle = nil
			}
		}
		if cookies_initialized && !persist_cookie_jar_from_handle(api, shared_handle, target_cookie_jar, cookie_store_nonempty) {
			all_ok = false
		}
	}
	return all_ok
}

header_sink_state :: struct {
	content_length: i64,
	has_length:     bool,
}

header_cb :: proc "c" (buffer: [^]byte, size: c.size_t, nitems: c.size_t, outstream: rawptr) -> c.size_t {
	ss := cast(^header_sink_state)outstream
	line := buffer[:size * nitems]
	// Reset stored Content-Length at the start of each HTTP response header
	// block so a redirect target without Content-Length cannot inherit the
	// previous hop's value.
	if len(line) >= 5 && line[0] == 'H' && line[1] == 'T' && line[2] == 'T' && line[3] == 'P' && line[4] == '/' {
		ss.content_length = 0
		ss.has_length = false
		return size * nitems
	}
	name_len := 15 // len("content-length:")
	lit := "content-length:"
	if len(line) > name_len {
		ok := true
		for i in 0..<name_len {
			ch := line[i]
			if ch >= 'A' && ch <= 'Z' {
				ch += 32
			}
			if ch != lit[i] {
				ok = false
				break
			}
		}
		if ok {
			val := line[name_len:]
			start := 0
			for start < len(val) && (val[start] == ' ' || val[start] == '\t' || val[start] == '\r' || val[start] == '\n') {
				start += 1
			}
			end := len(val)
			for end > start && (val[end - 1] == ' ' || val[end - 1] == '\t' || val[end - 1] == '\r' || val[end - 1] == '\n') {
				end -= 1
			}
			val = val[start:end]
			v: i64 = 0
			iv := len(val) > 0
			i := 0
			neg := false
			if iv && val[0] == '-' {
				neg = true
				i = 1
			}
			for i < len(val) {
				ch := val[i]
				if ch < '0' || ch > '9' {
					iv = false
					break
				}
				v = v * 10 + i64(ch - '0')
				i += 1
			}
			if iv {
				if neg {
					v = -v
				}
				ss.content_length = v
				ss.has_length = true
			}
		}
	}
	return size * nitems
}

head_content_length :: proc(
	url: string,
	headers: []string = nil,
	connect_timeout: c.long = 30,
	timeout: c.long = 0,
) -> i64 {
	api, aok := ensure_curl()
	if !aok {
		return 0
	}

	ss := header_sink_state{}

	h := api.easy_init()
	if h == nil {
		return 0
	}
	curlrc_cfg, cj_target, cj_force, cj_locked := begin_curlrc_transfer(url)
	defer if cj_locked {
		sync.mutex_unlock(&cookie_jar_mu)
	}
	defer api.easy_cleanup(h)

	list, proxy_list, cok := configure_common_cfg(api, h, url, headers, &curlrc_cfg, connect_timeout, timeout, true, cj_locked)
	if !cok {
		return 0
	}
	defer if list != nil {
		api.slist_free_all(list)
	}
	defer proxy_header_release(api, proxy_list)

	api.easy_setopt(h, .HEADERDATA, &ss)
	api.easy_setopt(h, .HEADERFUNCTION, header_cb)
	api.easy_setopt(h, .WRITEFUNCTION, write_discard_cb)
	api.easy_setopt(h, .NOBODY, c.long(1))

	perf_code := api.easy_perform(h)
	if cj_locked && !persist_cookie_jar_from_handle(api, h, cj_target, cj_force) {
		return 0
	}
	if perf_code != .E_OK {
		return 0
	}
	// An error response's Content-Length is the error page's size, not the
	// artifact's; report unknown (0) like every other failure path here.
	if is_http_error(api, h) {
		return 0
	}
	if ss.has_length && ss.content_length > 0 {
		return ss.content_length
	}
	return 0
}
