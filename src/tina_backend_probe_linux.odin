#+build linux
package main

// tina_backend_platform_probe (Linux) — see tina_backend_available in
// tina_install.odin for why callers check this before acquiring a core:nbio
// event loop.
//
// On Linux core:nbio uses io_uring, which some environments reject at the
// io_uring_setup(2) syscall level (recent Docker default seccomp profiles,
// `kernel.io_uring_disabled`, gVisor, hardened kernels). Probing with the
// exact production call (`nbio.acquire_thread_event_loop`) ensures the
// availability check matches real ring size, eventfd, and queue setup; the
// result is cached for the process lifetime. Only the main thread reads/writes
// these before any supervised batch runs, so no synchronization is needed.

import "core:nbio"

@(private)
g_tina_backend_probed:    bool
@(private)
g_tina_backend_available: bool

tina_backend_platform_probe :: proc() -> bool {
	if !g_tina_backend_probed {
		err := nbio.acquire_thread_event_loop()
		if err == nil {
			nbio.release_thread_event_loop()
		}
		g_tina_backend_available = err == nil
		g_tina_backend_probed = true
	}
	return g_tina_backend_available
}
