package cask

App_Artifact :: struct {
    name: string,
}

Font_Artifact :: struct {
    name: string,
}

Binary_Artifact :: struct {
    source: string,
    target: string,
}

Wallpaper_Artifact :: struct {
	glob: string,
}

AppImage_Artifact :: struct {
	source: string,
	target: string,
}

Generic_Artifact :: struct {
	source: string,
	target: string,
}

Preflight_File :: struct {
	path:         string,
	content:      string,
	raw:          bool,
	raw_path:     bool,
	no_overwrite: bool,
}

Artifact :: union {
	App_Artifact,
	Font_Artifact,
	Binary_Artifact,
	Wallpaper_Artifact,
	AppImage_Artifact,
	Generic_Artifact,
}

Cask :: struct {
    token:           string,
    name:            string,
    desc:            string,
    version:         string,
    url:             string,
    sha256:          string,
    // sha256_declared: the source declared a checksum (see
    // tap.Ruby_Cask); declared but unresolved fails closed.
    sha256_declared: bool,
    homepage:        string,
    // tap names the source the cask was fetched from ("homebrew/cask",
    // a third-party tap "user/repo", or a registry owner). Tap casks
    // install under their bare token, so this provenance is recorded
    // in the install receipt to distinguish same-named casks from
    // different taps. Empty when unknown.
    tap:             string,
    artifacts:       []Artifact,
    preflight_files: []Preflight_File,
    auto_updates:    bool,
}
