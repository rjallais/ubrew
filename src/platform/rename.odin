package platform

// rename_no_replace atomically renames src to dst only when dst does not
// exist, closing the check-then-rename race where a competitor creates dst
// (even as an empty directory, which plain rename(2) would replace) between
// an existence check and the rename.
//
//   Linux:  renameat2(RENAME_NOREPLACE) syscall, invoked directly so
//           released binaries do not gain a hard dependency on glibc's
//           renameat2 wrapper symbol (glibc 2.28+).
//   Darwin: renameatx_np(RENAME_EXCL)
//   other:  Unsupported — callers fall back to check-then-rename.
//
// Unsupported is also returned for ENOSYS/EINVAL/ENOTSUP (old kernel, or a
// filesystem without no-replace support) so the fallback still applies.
Rename_No_Replace_Result :: enum {
	Ok,
	Exists,      // dst already exists; nothing was moved
	Unsupported, // primitive unavailable; caller may fall back
	Failed,      // other error; nothing was moved
}
