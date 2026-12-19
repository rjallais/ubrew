#+build linux
package main

// tina_backend_platform_probe (Linux) — see tina_backend_available in
// tina_install.odin for why callers check this before booting TINA.
//
// On Linux the vendored TINA I/O backend needs io_uring, which some
// environments reject at the io_uring_setup(2) syscall level (recent Docker
// default seccomp profiles, `kernel.io_uring_disabled`, gVisor, hardened
// kernels). tina_start force-exits(1) when shard hydration fails there,
// killing the whole ubrew process; callers instead fall back to the legacy
// paths when this probe fails.
//
// The probe mirrors a real boot (same setup flags and queue size as the
// vendored io_backend_linux.odin), and the result is cached for the process
// lifetime. Only the main thread reads/writes these before any TINA boot,
// so no synchronization is needed.

import "core:sys/linux/uring"

@(private)
g_tina_backend_probed:    bool
@(private)
g_tina_backend_available: bool

tina_backend_platform_probe :: proc() -> bool {
	if !g_tina_backend_probed {
		params := uring.DEFAULT_PARAMS
		params.flags += {.SUBMIT_ALL, .COOP_TASKRUN, .SINGLE_ISSUER}
		ring: uring.Ring
		// 256 mirrors the vendored io_backend.odin DEFAULT_BACKEND_QUEUE_SIZE.
		setup_error := uring.init(&ring, &params, 256)
		if setup_error == nil {
			uring.destroy(&ring)
		}
		g_tina_backend_available = setup_error == nil
		g_tina_backend_probed = true
	}
	return g_tina_backend_available
}
