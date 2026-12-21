package platform

import "core:c"
import "core:strings"
import "core:sys/posix"

// rename_no_replace atomically renames src to dst only when dst does not
// exist, closing the check-then-rename race where a competitor creates dst
// (even as an empty directory, which plain rename(2) would replace) between
// an existence check and the rename.
//
//   Linux:  renameat2(RENAME_NOREPLACE)
//   Darwin: renameatx_np(RENAME_EXCL)
//   other:  Unsupported — callers fall back to check-then-rename.
//
// Unsupported is also returned for ENOSYS/EINVAL (old kernel, or a
// filesystem without no-replace support) so the fallback still applies.
Rename_No_Replace_Result :: enum {
	Ok,
	Exists,      // dst already exists; nothing was moved
	Unsupported, // primitive unavailable; caller may fall back
	Failed,      // other error; nothing was moved
}

when ODIN_OS == .Linux {
	foreign import libc_rename "system:c"

	foreign libc_rename {
		@(link_name = "renameat2")
		renameat2 :: proc "c" (olddirfd: c.int, oldpath: cstring, newdirfd: c.int, newpath: cstring, flags: c.uint) -> c.int ---
	}

	AT_FDCWD_LINUX :: c.int(-100)
	RENAME_NOREPLACE :: c.uint(1)
}

when ODIN_OS == .Darwin {
	foreign import libsystem_rename "system:System"

	foreign libsystem_rename {
		@(link_name = "renameatx_np")
		renameatx_np :: proc "c" (fromfd: c.int, from: cstring, tofd: c.int, to: cstring, flags: c.uint) -> c.int ---
	}

	AT_FDCWD_DARWIN :: c.int(-2)
	RENAME_EXCL :: c.uint(0x00000004)
}

rename_no_replace :: proc(src, dst: string) -> Rename_No_Replace_Result {
	when ODIN_OS == .Linux || ODIN_OS == .Darwin {
		src_cstr := strings.clone_to_cstring(src, context.temp_allocator)
		dst_cstr := strings.clone_to_cstring(dst, context.temp_allocator)
		rc: c.int
		when ODIN_OS == .Linux {
			rc = renameat2(AT_FDCWD_LINUX, src_cstr, AT_FDCWD_LINUX, dst_cstr, RENAME_NOREPLACE)
		} else {
			rc = renameatx_np(AT_FDCWD_DARWIN, src_cstr, AT_FDCWD_DARWIN, dst_cstr, RENAME_EXCL)
		}
		if rc == 0 {
			return .Ok
		}
		#partial switch posix.errno() {
		case .EEXIST, .ENOTEMPTY:
			return .Exists
		case .ENOSYS, .EINVAL:
			return .Unsupported
		case:
			return .Failed
		}
	} else {
		return .Unsupported
	}
}
