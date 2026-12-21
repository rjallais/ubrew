#+build linux
package platform

import "core:strings"
import linux "core:sys/linux"

rename_no_replace :: proc(src, dst: string) -> Rename_No_Replace_Result {
	src_cstr := strings.clone_to_cstring(src, context.temp_allocator)
	dst_cstr := strings.clone_to_cstring(dst, context.temp_allocator)
	errno := linux.renameat2(linux.AT_FDCWD, src_cstr, linux.AT_FDCWD, dst_cstr, {.NOREPLACE})
	#partial switch errno {
	case .NONE:
		return .Ok
	case .EEXIST, .ENOTEMPTY:
		return .Exists
	case .ENOSYS, .EINVAL, .EOPNOTSUPP:
		return .Unsupported
	case:
		return .Failed
	}
}
