#+build !linux
#+build !darwin
package platform

rename_no_replace :: proc(src, dst: string) -> Rename_No_Replace_Result {
	return .Unsupported
}
