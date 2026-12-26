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
//   other:  Unsupported — no atomic primitive. Callers must fail
//           closed (the parked-keg restore retains the backup and
//           marker and returns .Failed); a check-then-rename
//           fallback would reopen the race this exists to close.
//
// Unsupported is also returned for ENOSYS/EINVAL/ENOTSUP (old kernel, or a
// filesystem without no-replace support), with the same fail-closed
// handling.
Rename_No_Replace_Result :: enum {
	Ok,
	Exists,      // dst already exists; nothing was moved
	Unsupported, // primitive unavailable; caller must fail closed
	Failed,      // other error; nothing was moved
}
