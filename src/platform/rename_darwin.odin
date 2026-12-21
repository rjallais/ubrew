#+build darwin
package platform

import "core:c"
import "core:strings"
import "core:sys/posix"

foreign import libsystem_rename "system:System"

foreign libsystem_rename {
	@(link_name = "renameatx_np")
	renameatx_np :: proc "c" (fromfd: c.int, from: cstring, tofd: c.int, to: cstring, flags: c.uint) -> c.int ---
}

@(private)
AT_FDCWD_DARWIN :: c.int(-2)
@(private)
RENAME_EXCL :: c.uint(0x00000004)

rename_no_replace :: proc(src, dst: string) -> Rename_No_Replace_Result {
	src_cstr := strings.clone_to_cstring(src, context.temp_allocator)
	dst_cstr := strings.clone_to_cstring(dst, context.temp_allocator)
	if renameatx_np(AT_FDCWD_DARWIN, src_cstr, AT_FDCWD_DARWIN, dst_cstr, RENAME_EXCL) == 0 {
		return .Ok
	}
	#partial switch posix.errno() {
	case .EEXIST, .ENOTEMPTY:
		return .Exists
	case .ENOSYS, .EINVAL, .ENOTSUP:
		return .Unsupported
	case:
		return .Failed
	}
}
