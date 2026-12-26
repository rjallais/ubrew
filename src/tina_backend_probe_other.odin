#+build !linux
package main

// tina_backend_platform_probe (non-Linux) — see tina_backend_available in
// tina_install.odin. The non-Linux TINA backends (kqueue on BSD/Darwin,
// IOCP-style paths on Windows) have no known hard boot requirement, so the
// backend is always considered available and no fallback probe is needed.

tina_backend_platform_probe :: proc() -> bool { return true }
