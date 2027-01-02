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
//   other:  Unsupported — no atomic primitive.
//
// Unsupported is also returned for ENOSYS/EINVAL/ENOTSUP (old kernel, or a
// filesystem without no-replace support). What Unsupported permits is
// operation-specific, not a blanket fail-closed contract:
//   - Parked-keg restoration fails closed: the backup and marker are
//     retained and the restore returns .Failed, because a
//     check-then-rename fallback would reopen the race this exists
//     to close over a whole keg.
//   - Claim cleanup (installer.restore_claim and the claim
//     fallbacks) intentionally uses weaker, ownership-rechecked
//     fallbacks — check-then-rename into a destination confirmed
//     absent, or plain unlink after re-verifying ownership —
//     because refusing there would strand the claimed link beside
//     its destination forever on such a filesystem. Those callers
//     warn once that atomic claiming is unavailable.
Rename_No_Replace_Result :: enum {
	Ok,
	Exists,      // dst already exists; nothing was moved
	Unsupported, // primitive unavailable; see per-operation handling above
	Failed,      // other error; nothing was moved
}
