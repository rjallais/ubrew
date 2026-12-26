package platform

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
test_rename_no_replace_preserves_existing_destination :: proc(t: ^testing.T) {
	tmp, tmp_err := os.create_temp_file("", "ubrew-rename-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	base := strings.clone(os.name(tmp), context.allocator)
	defer delete(base, context.allocator)
	defer os.remove_all(base)
	_ = os.close(tmp)
	_ = os.remove(base)
	_ = os.make_directory_all(base, os.perm(0o755))

	src := fmt.tprintf("%s/src", base)
	dst := fmt.tprintf("%s/dst", base)
	_ = os.make_directory_all(src, os.perm(0o755))
	_ = os.write_entire_file(fmt.tprintf("%s/keep", src), transmute([]u8)string("x"))

	// Absent destination: renames (or the primitive is unavailable on this
	// kernel/filesystem, in which case callers use their fallback).
	first := rename_no_replace(src, dst)
	if first == .Unsupported {
		return
	}
	testing.expect_value(t, first, Rename_No_Replace_Result.Ok)
	testing.expect(t, os.exists(fmt.tprintf("%s/keep", dst)), "tree moved")

	// Existing empty destination: plain rename would replace it; the
	// no-replace primitive must refuse and leave both intact. This is the
	// exact parked-keg interleaving, deterministically.
	src2 := fmt.tprintf("%s/src2", base)
	_ = os.make_directory_all(src2, os.perm(0o755))
	empty := fmt.tprintf("%s/empty", base)
	_ = os.make_directory_all(empty, os.perm(0o755))
	testing.expect_value(t, rename_no_replace(src2, empty), Rename_No_Replace_Result.Exists)
	testing.expect(t, os.is_dir(src2), "source retained")
	testing.expect(t, os.is_dir(empty), "destination retained")
}
