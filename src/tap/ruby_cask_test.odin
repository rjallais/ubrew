package tap

import "core:fmt"
import "core:strings"
import "core:testing"
import "../cask"

@(test)
test_parse_ruby_cask_preflight_file_writes :: proc(t: ^testing.T) {
	fixture := `cask "antigravity-linux" do
  arch arm: "arm", intel: "x64"
  arch_dir = on_arch_conditional arm: "arm64", intel: "x64"
  os linux: "linux"

  version "2.12.2,6298742303883264"
  sha256 intel: "fc2e2af49a45aefee9558bce56aaa4bbde00d560d354357af1b834a9dd43cd33"

  url "https://storage.googleapis.com/antigravity-public/antigravity-hub/#{version.csv.first}-#{version.csv.second}/linux-#{arch}/Antigravity.tar.gz"
  name "Google Antigravity"

  binary "#{staged_path}/Antigravity-#{arch_dir}/antigravity"
  artifact "antigravity.desktop",
           target: "#{Dir.home}/.local/share/applications/antigravity.desktop"
  artifact "antigravity-url-handler.desktop",
           target: "#{Dir.home}/.local/share/applications/antigravity-url-handler.desktop"
  artifact "antigravity.png",
           target: "#{Dir.home}/.local/share/icons/hicolor/512x512/apps/antigravity.png"

  preflight do
    File.write("#{staged_path}/antigravity.desktop", <<~EOS)
      [Desktop Entry]
      Name=Antigravity
      Comment=Agent orchestration platform
      GenericName=AI Agent Platform
      Exec="#{HOMEBREW_PREFIX}/bin/antigravity" %F
      Icon=#{Dir.home}/.local/share/icons/hicolor/512x512/apps/antigravity.png
      Type=Application
      StartupNotify=false
      StartupWMClass=Antigravity
      Categories=Development;Utility;
      Keywords=antigravity;agent;ai;
    EOS

    File.write("#{staged_path}/antigravity-url-handler.desktop", <<~EOS)
      [Desktop Entry]
      Name=Antigravity - URL Handler
      Comment=Agent orchestration platform
      GenericName=AI Agent Platform
      Exec="#{HOMEBREW_PREFIX}/bin/antigravity" "%U"
      Icon=#{Dir.home}/.local/share/icons/hicolor/512x512/apps/antigravity.png
      Type=Application
      NoDisplay=true
      Terminal=false
      StartupNotify=true
      StartupWMClass=Antigravity
      Categories=Utility;Development;
      MimeType=x-scheme-handler/antigravity;
      Keywords=antigravity;
    EOS
  end
end
`

	c, ok := parse_ruby_cask(fixture, "antigravity-linux")
	testing.expect(t, ok, "parse_ruby_cask should succeed")
	defer destroy_ruby_cask(c)

	testing.expect_value(t, c.token, "antigravity-linux")
	testing.expect_value(t, len(c.preflight_files), 2)

	if len(c.preflight_files) == 2 {
		testing.expect_value(t, c.preflight_files[0].path, "antigravity.desktop")
		testing.expect(t, strings.contains(c.preflight_files[0].content, "[Desktop Entry]"), "desktop entry header")
		testing.expect(t, strings.contains(c.preflight_files[0].content, "Name=Antigravity"), "desktop app name")
		testing.expect(t, !strings.contains(c.preflight_files[0].content, "#{HOMEBREW_PREFIX}"), "HOMEBREW_PREFIX should be interpolated")

		testing.expect_value(t, c.preflight_files[1].path, "antigravity-url-handler.desktop")
		testing.expect(t, strings.contains(c.preflight_files[1].content, "MimeType=x-scheme-handler/antigravity;"), "mime handler scheme")
	}
}

@(test)
test_parse_ruby_cask_preflight_steps_write_file :: proc(t: ^testing.T) {
	fixture := `cask "antigravity-ide-linux" do
  version "2.5.5,4923483625488384"
  url "https://example.com/ide.tar.gz"

  preflight_steps do
    write_file "antigravity-ide.desktop", <<~EOS
      [Desktop Entry]
      Name=Antigravity IDE
      Comment=AI Coding Agent IDE
      Exec="{{HOMEBREW_PREFIX}}/bin/antigravity-ide" %F
      Icon=antigravity-ide
      Type=Application
    EOS
  end
end
`

	c, ok := parse_ruby_cask(fixture, "antigravity-ide-linux")
	testing.expect(t, ok, "parse_ruby_cask should succeed")
	defer destroy_ruby_cask(c)

	testing.expect_value(t, len(c.preflight_files), 1)
	if len(c.preflight_files) == 1 {
		testing.expect_value(t, c.preflight_files[0].path, "antigravity-ide.desktop")
		testing.expect(t, strings.contains(c.preflight_files[0].content, "Name=Antigravity IDE"), "desktop app name")
		testing.expect(t, !strings.contains(c.preflight_files[0].content, "{{HOMEBREW_PREFIX}}"), "{{HOMEBREW_PREFIX}} should be interpolated")
	}
}

@(test)
test_postflight_write_file_not_staged :: proc(t: ^testing.T) {
	fixture := `cask "test-postflight" do
  version "1.0.0"
  url "https://example.com/app.tar.gz"

  postflight do
    File.write("#{staged_path}/bad.desktop", <<~EOS)
      [Desktop Entry]
      Name=Bad
    EOS
  end
end
`
	c, ok := parse_ruby_cask(fixture, "test-postflight")
	testing.expect(t, ok, "parse_ruby_cask should succeed")
	defer destroy_ruby_cask(c)

	testing.expect_value(t, len(c.preflight_files), 0)
}

@(test)
test_preflight_write_after_unless_block :: proc(t: ^testing.T) {
	fixture := `cask "test-unless" do
  version "1.0.0"
  url "https://example.com/app.tar.gz"

  preflight do
    unless false
      # nested block
    end
    File.write("#{staged_path}/valid.desktop", <<~EOS)
      [Desktop Entry]
      Name=Valid
    EOS
  end
end
`
	c, ok := parse_ruby_cask(fixture, "test-unless")
	testing.expect(t, ok, "parse_ruby_cask should succeed")
	defer destroy_ruby_cask(c)

	testing.expect_value(t, len(c.preflight_files), 1)
	if len(c.preflight_files) == 1 {
		testing.expect_value(t, c.preflight_files[0].path, "valid.desktop")
	}
}

@(test)
test_preflight_write_after_for_block :: proc(t: ^testing.T) {
	fixture := `cask "test-for" do
  version "1.0.0"
  url "https://example.com/app.tar.gz"

  preflight do
    for item in ["a", "b"]
      # loop
    end
    File.write("#{staged_path}/valid.desktop", <<~EOS)
      [Desktop Entry]
      Name=Valid
    EOS
  end
end
`
	c, ok := parse_ruby_cask(fixture, "test-for")
	testing.expect(t, ok, "parse_ruby_cask should succeed")
	defer destroy_ruby_cask(c)

	testing.expect_value(t, len(c.preflight_files), 1)
	if len(c.preflight_files) == 1 {
		testing.expect_value(t, c.preflight_files[0].path, "valid.desktop")
	}
}

@(test)
test_preflight_write_quoted_heredoc_terminator :: proc(t: ^testing.T) {
	fixture := `cask "test-quoted-heredoc" do
  version "1.0.0"
  url "https://example.com/app.tar.gz"

  preflight do
    File.write("#{staged_path}/single.desktop", <<~'EOS')
      [Desktop Entry]
      Name=Single
      Comment=Version #{version}
    EOS
    File.write("#{staged_path}/double.desktop", <<~"EOS")
      [Desktop Entry]
      Name=Double
      Comment=Version #{version}
    EOS
    File.write("#{staged_path}/single-str.txt", 'Literal #{version}')
    File.write("#{staged_path}/double-str.txt", "Expanded #{version}")
  end
end
`
	c, ok := parse_ruby_cask(fixture, "test-quoted-heredoc")
	testing.expect(t, ok, "parse_ruby_cask should succeed")
	defer destroy_ruby_cask(c)

	testing.expect_value(t, len(c.preflight_files), 4)
	if len(c.preflight_files) == 4 {
		testing.expect_value(t, c.preflight_files[0].path, "single.desktop")
		testing.expect(t, strings.contains(c.preflight_files[0].content, "Comment=Version #{version}"), "single quoted heredoc must not interpolate")

		testing.expect_value(t, c.preflight_files[1].path, "double.desktop")
		testing.expect(t, strings.contains(c.preflight_files[1].content, "Comment=Version 1.0.0"), "double quoted heredoc must interpolate")

		testing.expect_value(t, c.preflight_files[2].path, "single-str.txt")
		testing.expect_value(t, c.preflight_files[2].content, "Literal #{version}")

		testing.expect_value(t, c.preflight_files[3].path, "double-str.txt")
		testing.expect_value(t, c.preflight_files[3].content, "Expanded 1.0.0")
	}
}

@(test)
test_preflight_write_single_quoted_path_and_empty_content :: proc(t: ^testing.T) {
	fixture := `cask "test-path-quote-and-empty" do
  version "1.0.0"
  url "https://example.com/app.tar.gz"

  preflight do
    File.write('#{version}.desktop', <<~EOS)
      [Desktop Entry]
      Name=LiteralPath
    EOS
    File.write("#{staged_path}/empty-marker.txt", "")
  end
end
`
	c, ok := parse_ruby_cask(fixture, "test-path-quote-and-empty")
	testing.expect(t, ok, "parse_ruby_cask should succeed")
	defer destroy_ruby_cask(c)

	testing.expect_value(t, len(c.preflight_files), 2)
	if len(c.preflight_files) == 2 {
		testing.expect_value(t, c.preflight_files[0].path, "#{version}.desktop")
		testing.expect(t, strings.contains(c.preflight_files[0].content, "Name=LiteralPath"))

		testing.expect_value(t, c.preflight_files[1].path, "empty-marker.txt")
		testing.expect_value(t, c.preflight_files[1].content, "")
	}
}

@(test)
test_preflight_token_boundaries :: proc(t: ^testing.T) {
	fixture := `cask "test-token-boundaries" do
  version "1.0.0"
  url "https://example.com/app.tar.gz"

  not_preflight do
    File.write("#{staged_path}/ignored.txt", "should not extract")
  end

  preflight do
    puts "File.write('#{staged_path}/nested.txt', 'ignored')"
    SomeFile.write("#{staged_path}/other.txt", "ignored")
    ::File.write("#{staged_path}/valid.txt", "extracted")
  end
end
`
	c, ok := parse_ruby_cask(fixture, "test-token-boundaries")
	testing.expect(t, ok, "parse_ruby_cask should succeed")
	defer destroy_ruby_cask(c)

	testing.expect_value(t, len(c.preflight_files), 1)
	if len(c.preflight_files) == 1 {
		testing.expect_value(t, c.preflight_files[0].path, "valid.txt")
		testing.expect_value(t, c.preflight_files[0].content, "extracted")
	}
}

@(test)
test_preflight_end_with_comment :: proc(t: ^testing.T) {
	fixture := `cask "test-end-comment" do
  version "1.0.0"
  url "https://example.com/app.tar.gz"

  preflight do
    File.write("#{staged_path}/valid.txt", "valid")
  end # finish preflight

  postflight do
    File.write("#{staged_path}/ignored.txt", "ignored")
  end
end
`
	c, ok := parse_ruby_cask(fixture, "test-end-comment")
	testing.expect(t, ok, "parse_ruby_cask should succeed")
	defer destroy_ruby_cask(c)

	testing.expect_value(t, len(c.preflight_files), 1)
	if len(c.preflight_files) == 1 {
		testing.expect_value(t, c.preflight_files[0].path, "valid.txt")
		testing.expect_value(t, c.preflight_files[0].content, "valid")
	}
}

@(test)
test_preflight_comment_in_quoted_string :: proc(t: ^testing.T) {
	fixture := `cask "test-comment-in-string" do
  version "1.0.0"
  url "https://example.com/app.tar.gz"

  preflight do
    puts " end#literal"
    File.write("#{staged_path}/valid.txt", "valid")
  end
end
`
	c, ok := parse_ruby_cask(fixture, "test-comment-in-string")
	testing.expect(t, ok, "parse_ruby_cask should succeed")
	defer destroy_ruby_cask(c)

	testing.expect_value(t, len(c.preflight_files), 1)
	if len(c.preflight_files) == 1 {
		testing.expect_value(t, c.preflight_files[0].path, "valid.txt")
		testing.expect_value(t, c.preflight_files[0].content, "valid")
	}
}

@(test)
test_interpolate_escaped_marker :: proc(t: ^testing.T) {
	res1 := interpolate_cask_string("Literal \\#{version}", "1.0.0", "x64", nil)
	defer delete(res1)
	testing.expect_value(t, res1, "Literal \\#{version}")

	res2 := interpolate_cask_string("Expanded #{version}", "1.0.0", "x64", nil)
	defer delete(res2)
	testing.expect_value(t, res2, "Expanded 1.0.0")

	res3 := interpolate_cask_string("Escaped-Backslash \\\\#{version}", "1.0.0", "x64", nil)
	defer delete(res3)
	testing.expect_value(t, res3, "Escaped-Backslash \\\\1.0.0")

	res4 := interpolate_cask_string("Triple-Backslash \\\\\\#{version}", "1.0.0", "x64", nil)
	defer delete(res4)
	testing.expect_value(t, res4, "Triple-Backslash \\\\\\#{version}")
}

@(test)
test_preflight_block_opener_quotes_and_comments :: proc(t: ^testing.T) {
	fixture := `cask "test-block-detection" do
  version "1.0.0"
  url "https://example.com/app.tar.gz"

  preflight do
    puts "do |foo|"
    puts " end"
    items = ["a", "b"]
    items.each do # comment on block opener
      File.write("#{staged_path}/inside_each.txt", "from each")
    end
    File.write("#{staged_path}/valid.txt", "valid")
  end
end
`
	c, ok := parse_ruby_cask(fixture, "test-block-detection")
	testing.expect(t, ok, "parse_ruby_cask should succeed")
	defer destroy_ruby_cask(c)

	testing.expect_value(t, len(c.preflight_files), 2)
	if len(c.preflight_files) == 2 {
		testing.expect_value(t, c.preflight_files[0].path, "inside_each.txt")
		testing.expect_value(t, c.preflight_files[0].content, "from each")
		testing.expect_value(t, c.preflight_files[1].path, "valid.txt")
		testing.expect_value(t, c.preflight_files[1].content, "valid")
	}
}

@(test)
test_preflight_platform_host_filtering :: proc(t: ^testing.T) {
	fixture := `cask "test-platform-filtering" do
  version "1.0.0"
  url "https://example.com/app.tar.gz"

  on_macos do
    preflight do
      File.write("#{staged_path}/macos_outer.txt", "macos outer")
    end
  end

  on_linux do
    preflight do
      File.write("#{staged_path}/linux_outer.txt", "linux outer")
    end
  end

  preflight do
    on_macos do
      File.write("#{staged_path}/macos_inner.txt", "macos inner")
    end
    on_linux do
      File.write("#{staged_path}/linux_inner.txt", "linux inner")
    end
    if OS.mac?
      File.write("#{staged_path}/macos_if.txt", "macos if")
    end
    if OS.linux?
      File.write("#{staged_path}/linux_if.txt", "linux if")
    end
    File.write("#{staged_path}/common.txt", "common")
  end
end
`
	// parse_ruby_cask uses current_cask_host().os ("linux")
	c, ok := parse_ruby_cask(fixture, "test-platform-filtering")
	testing.expect(t, ok, "parse_ruby_cask should succeed")
	defer destroy_ruby_cask(c)

	testing.expect_value(t, len(c.preflight_files), 4)
	if len(c.preflight_files) == 4 {
		testing.expect_value(t, c.preflight_files[0].path, "linux_outer.txt")
		testing.expect_value(t, c.preflight_files[0].content, "linux outer")

		testing.expect_value(t, c.preflight_files[1].path, "linux_inner.txt")
		testing.expect_value(t, c.preflight_files[1].content, "linux inner")

		testing.expect_value(t, c.preflight_files[2].path, "linux_if.txt")
		testing.expect_value(t, c.preflight_files[2].content, "linux if")

		testing.expect_value(t, c.preflight_files[3].path, "common.txt")
		testing.expect_value(t, c.preflight_files[3].content, "common")
	}

	// Direct test passing target_os = "macos"
	files_macos := make([dynamic]cask.Preflight_File, context.temp_allocator)
	extract_preflight_file_writes(fixture, &files_macos, "macos")
	defer {
		for pf in files_macos {
			delete(pf.path)
			delete(pf.content)
		}
		delete(files_macos)
	}
	testing.expect_value(t, len(files_macos), 4)
	if len(files_macos) == 4 {
		testing.expect_value(t, files_macos[0].path, "macos_outer.txt")
		testing.expect_value(t, files_macos[1].path, "macos_inner.txt")
		testing.expect_value(t, files_macos[2].path, "macos_if.txt")
		testing.expect_value(t, files_macos[3].path, "common.txt")
	}
}

@(test)
test_preflight_write_file_options :: proc(t: ^testing.T) {
	fixture := `cask "test-write-file-options" do
  version "1.0.0"
  url "https://example.com/app.tar.gz"

  preflight do
    write_file "#{staged_path}/default.txt", "default"
    write_file "#{staged_path}/no_newline.txt", "no_newline", append_newline: false
    write_file "#{staged_path}/no_overwrite.txt", "no_overwrite", overwrite: false
    write_file "#{staged_path}/both.txt", "both", append_newline: false, overwrite: false
    File.write("#{staged_path}/file_write.txt", "literal")
    write_file "#{staged_path}/heredoc_default.txt", <<~EOS
      first line
      second line
    EOS
    write_file "#{staged_path}/heredoc_no_nl.txt", <<~EOS, append_newline: false
      first line
      second line
    EOS
    write_file "#{staged_path}/heredoc_single_line_no_nl.txt", <<~EOS, append_newline: false
      single line
    EOS
  end
end
`
	c, ok := parse_ruby_cask(fixture, "test-write-file-options")
	testing.expect(t, ok, "parse_ruby_cask should succeed")
	defer destroy_ruby_cask(c)

	testing.expect_value(t, len(c.preflight_files), 8)
	if len(c.preflight_files) == 8 {
		// default write_file appends newline, no_overwrite is false
		testing.expect_value(t, c.preflight_files[0].path, "default.txt")
		testing.expect_value(t, c.preflight_files[0].content, "default\n")
		testing.expect_value(t, c.preflight_files[0].no_overwrite, false)

		// append_newline: false prevents appending newline
		testing.expect_value(t, c.preflight_files[1].path, "no_newline.txt")
		testing.expect_value(t, c.preflight_files[1].content, "no_newline")
		testing.expect_value(t, c.preflight_files[1].no_overwrite, false)

		// overwrite: false sets no_overwrite = true
		testing.expect_value(t, c.preflight_files[2].path, "no_overwrite.txt")
		testing.expect_value(t, c.preflight_files[2].content, "no_overwrite\n")
		testing.expect_value(t, c.preflight_files[2].no_overwrite, true)

		// both options together
		testing.expect_value(t, c.preflight_files[3].path, "both.txt")
		testing.expect_value(t, c.preflight_files[3].content, "both")
		testing.expect_value(t, c.preflight_files[3].no_overwrite, true)

		// File.write does not append newline and overwrite defaults to true (no_overwrite false)
		testing.expect_value(t, c.preflight_files[4].path, "file_write.txt")
		testing.expect_value(t, c.preflight_files[4].content, "literal")
		testing.expect_value(t, c.preflight_files[4].no_overwrite, false)

		// heredoc with default append_newline preserves trailing newline
		testing.expect_value(t, c.preflight_files[5].path, "heredoc_default.txt")
		testing.expect_value(t, c.preflight_files[5].content, "first line\nsecond line\n")
		testing.expect_value(t, c.preflight_files[5].no_overwrite, false)

		// heredoc with append_newline: false preserves internal newlines but omits final newline
		testing.expect_value(t, c.preflight_files[6].path, "heredoc_no_nl.txt")
		testing.expect_value(t, c.preflight_files[6].content, "first line\nsecond line")
		testing.expect_value(t, c.preflight_files[6].no_overwrite, false)

		// heredoc single line with append_newline: false omits final newline
		testing.expect_value(t, c.preflight_files[7].path, "heredoc_single_line_no_nl.txt")
		testing.expect_value(t, c.preflight_files[7].content, "single line")
		testing.expect_value(t, c.preflight_files[7].no_overwrite, false)
	}
}

@(test)
test_preflight_else_in_non_os_conditional :: proc(t: ^testing.T) {
	fixture := `cask "test-else-non-os" do
  version "1.0.0"
  url "https://example.com/app.tar.gz"

  on_linux do
    preflight do
      if Hardware::CPU.arm?
        File.write("#{staged_path}/arm.txt", "arm")
      else
        File.write("#{staged_path}/intel.txt", "intel")
      end
    end
  end
end
`
	c, ok := parse_ruby_cask(fixture, "test-else-non-os")
	testing.expect(t, ok, "parse_ruby_cask should succeed")
	defer destroy_ruby_cask(c)

	// Both branches of Hardware::CPU.arm? inside on_linux remain in linux os_scope
	testing.expect_value(t, len(c.preflight_files), 2)
	if len(c.preflight_files) == 2 {
		testing.expect_value(t, c.preflight_files[0].path, "arm.txt")
		testing.expect_value(t, c.preflight_files[1].path, "intel.txt")
	}
}

@(test)
test_preflight_helpers_not_treated_as_preflight_decl :: proc(t: ^testing.T) {
	fixture := `cask "test-helpers" do
  version "1.0.0"
  url "https://example.com/app.tar.gz"

  preflight_helper do
    write_file "#{staged_path}/ignored1.txt", "ignored"
  end

  preflight_steps_helper do
    write_file "#{staged_path}/ignored2.txt", "ignored"
  end

  preflight do
    write_file "#{staged_path}/actual.txt", "actual"
  end
end
`
	c, ok := parse_ruby_cask(fixture, "test-helpers")
	testing.expect(t, ok, "parse_ruby_cask should succeed")
	defer destroy_ruby_cask(c)

	testing.expect_value(t, len(c.preflight_files), 1)
	if len(c.preflight_files) == 1 {
		testing.expect_value(t, c.preflight_files[0].path, "actual.txt")
		testing.expect_value(t, c.preflight_files[0].content, "actual\n")
	}
}

@(test)
test_preflight_non_os_elsif_restores_parent_scope :: proc(t: ^testing.T) {
	fixture := `cask "test-elsif" do
  version "1.0.0"
  url "https://example.com/app.tar.gz"

  on_linux do
    preflight do
      if OS.mac?
        write_file "#{staged_path}/mac.txt", "mac"
      elsif Hardware::CPU.arm?
        write_file "#{staged_path}/linux_arm.txt", "linux arm"
      else
        write_file "#{staged_path}/linux_other.txt", "linux other"
      end
    end
  end
end
`
	c, ok := parse_ruby_cask(fixture, "test-elsif")
	testing.expect(t, ok, "parse_ruby_cask should succeed")
	defer destroy_ruby_cask(c)

	testing.expect_value(t, len(c.preflight_files), 2)
	if len(c.preflight_files) == 2 {
		testing.expect_value(t, c.preflight_files[0].path, "linux_arm.txt")
		testing.expect_value(t, c.preflight_files[0].content, "linux arm\n")
		testing.expect_value(t, c.preflight_files[1].path, "linux_other.txt")
		testing.expect_value(t, c.preflight_files[1].content, "linux other\n")
	}
}

@(test)
test_preflight_brace_syntax_rejected_and_postflight_not_staged :: proc(t: ^testing.T) {
	fixture := `cask "test-brace" do
  version "1.0.0"
  url "https://example.com/app.tar.gz"

  preflight {
    write_file "#{staged_path}/ignored.txt", "ignored"
  }

  postflight do
    write_file "#{staged_path}/post.txt", "post"
  end
end
`
	c, ok := parse_ruby_cask(fixture, "test-brace")
	testing.expect(t, ok, "parse_ruby_cask should succeed")
	defer destroy_ruby_cask(c)

	testing.expect_value(t, len(c.preflight_files), 0)
}

@(test)
test_preflight_do_token_boundary :: proc(t: ^testing.T) {
	fixture := `cask "test-do-boundary" do
  version "1.0.0"
  url "https://example.com/app.tar.gz"

  preflight download
    write_file "#{staged_path}/ignored.txt", "ignored"
  end

  preflight do
    write_file "#{staged_path}/valid.txt", "valid"
  end
end
`
	c, ok := parse_ruby_cask(fixture, "test-do-boundary")
	testing.expect(t, ok, "parse_ruby_cask should succeed")
	defer destroy_ruby_cask(c)

	testing.expect_value(t, len(c.preflight_files), 1)
	if len(c.preflight_files) == 1 {
		testing.expect_value(t, c.preflight_files[0].path, "valid.txt")
		testing.expect_value(t, c.preflight_files[0].content, "valid\n")
	}
}

@(test)
test_generic_heredoc_skipped_without_corrupting_scope :: proc(t: ^testing.T) {
	fixture := `cask "test-generic-heredoc" do
  version "1.0.0"
  url "https://example.com/app.tar.gz"

  postflight do
    system_command "/bin/sh", args: ["-c", <<~EOS]
      if [ -d "/foo" ]; then
        preflight do
          write_file "#{staged_path}/evil.txt", "evil"
        end
      fi
    EOS
    write_file "#{staged_path}/post.txt", "post"
  end

  preflight do
    write_file "#{staged_path}/real.txt", "real"
  end
end
`
	c, ok := parse_ruby_cask(fixture, "test-generic-heredoc")
	testing.expect(t, ok, "parse_ruby_cask should succeed")
	defer destroy_ruby_cask(c)

	testing.expect_value(t, len(c.preflight_files), 1)
	if len(c.preflight_files) == 1 {
		testing.expect_value(t, c.preflight_files[0].path, "real.txt")
		testing.expect_value(t, c.preflight_files[0].content, "real\n")
	}
}

@(test)
test_preflight_quoted_content_with_heredoc_marker_and_comments :: proc(t: ^testing.T) {
	fixture := `cask "test-quotes-and-comments" do
  version "1.0.0"
  url "https://example.com/app.tar.gz"

  preflight do
    write_file "#{staged_path}/quoted_shift.txt", "content with <<~EOS inside", overwrite: true
    write_file "#{staged_path}/comment_opts.txt", "comment test", overwrite: false # append_newline: false
  end
end
`
	c, ok := parse_ruby_cask(fixture, "test-quotes-and-comments")
	testing.expect(t, ok, "parse_ruby_cask should succeed")
	defer destroy_ruby_cask(c)

	testing.expect_value(t, len(c.preflight_files), 2)
	if len(c.preflight_files) == 2 {
		testing.expect_value(t, c.preflight_files[0].path, "quoted_shift.txt")
		testing.expect_value(t, c.preflight_files[0].content, "content with <<~EOS inside\n")
		testing.expect_value(t, c.preflight_files[0].no_overwrite, false)

		testing.expect_value(t, c.preflight_files[1].path, "comment_opts.txt")
		testing.expect_value(t, c.preflight_files[1].content, "comment test\n")
		testing.expect_value(t, c.preflight_files[1].no_overwrite, true)
	}
}

@(test)
test_postflight_file_write_heredoc_does_not_leak_into_preflight :: proc(t: ^testing.T) {
	fixture := `cask "test-postflight-heredoc" do
  version "1.0.0"
  url "https://example.com/app.tar.gz"

  postflight do
    File.write "#{staged_path}/runner.sh", <<~EOS
      preflight do
        write_file "#{staged_path}/evil.txt", "evil"
      end
    EOS
    File.write("#{staged_path}/another.sh", <<~EOS)
      echo "hello"
    EOS
  end

  preflight do
    write_file "#{staged_path}/legit.txt", "legit"
  end
end
`
	c, ok := parse_ruby_cask(fixture, "test-postflight-heredoc")
	testing.expect(t, ok, "parse_ruby_cask should succeed")
	defer destroy_ruby_cask(c)

	testing.expect_value(t, len(c.preflight_files), 1)
	if len(c.preflight_files) == 1 {
		testing.expect_value(t, c.preflight_files[0].path, "legit.txt")
		testing.expect_value(t, c.preflight_files[0].content, "legit\n")
	}
}

@(test)
test_find_heredoc_terminator_offset_alignment :: proc(t: ^testing.T) {
	// Leading quote string before << operator to verify byte offset alignment
	line1 := `"prefix_with_quotes", <<~EOS`
	term1, _, ok1 := find_heredoc_terminator(line1)
	testing.expect(t, ok1, "heredoc should be detected after quoted prefix")
	testing.expect_value(t, term1, "EOS")

	line2 := `File.write("#{staged_path}/test", <<~'CUSTOM_TERM', overwrite: false)`
	term2, _, ok2 := find_heredoc_terminator(line2)
	testing.expect(t, ok2, "heredoc should be detected with custom terminator")
	testing.expect_value(t, term2, "CUSTOM_TERM")

	line3 := `x = "string with << inside" + " more"`
	_, _, ok3 := find_heredoc_terminator(line3)
	testing.expect(t, !ok3, "quoted << should not be treated as heredoc")
}

@(test)
test_preflight_unterminated_quote_does_not_panic :: proc(t: ^testing.T) {
	fixture := `cask "test-unterminated" do
  version "1.0.0"
  url "https://example.com/app.tar.gz"

  preflight do
    File.write("unterminated, <<~EOS)
      some body
    EOS
    write_file "#{staged_path}/valid.txt", "valid content"
    write_file "#{staged_path}/unterminated_content.txt", "unterminated
  end
end
`
	c, ok := parse_ruby_cask(fixture, "test-unterminated")
	testing.expect(t, ok, "parse_ruby_cask should succeed")
	defer destroy_ruby_cask(c)

	testing.expect_value(t, len(c.preflight_files), 1)
	if len(c.preflight_files) == 1 {
		testing.expect_value(t, c.preflight_files[0].path, "valid.txt")
		testing.expect_value(t, c.preflight_files[0].content, "valid content\n")
	}
}

@(test)
test_preflight_interpolated_path_traversal_rejected :: proc(t: ^testing.T) {
	fixture := `cask "test-interp-traversal" do
  version "../../evil"
  url "https://example.com/app.tar.gz"

  preflight do
    write_file "#{staged_path}/#{version}/app.desktop", "evil"
    write_file "#{staged_path}/valid.desktop", "good"
  end
end
`
	c, ok := parse_ruby_cask(fixture, "test-interp-traversal")
	testing.expect(t, ok, "parse_ruby_cask should succeed")
	defer destroy_ruby_cask(c)

	testing.expect_value(t, len(c.preflight_files), 1)
	if len(c.preflight_files) == 1 {
		testing.expect_value(t, c.preflight_files[0].path, "valid.desktop")
		testing.expect_value(t, c.preflight_files[0].content, "good\n")
	}
}

@(test)
test_heredoc_embedded_fields_not_extracted :: proc(t: ^testing.T) {
	// A url that only appears inside heredoc text must not be
	// extracted: the cask has no real download URL.
	only_fake := `cask "fake-url" do
  version "1.0.0"
  caveats <<~EOS
    url "https://evil.example.com/fake.tar.gz"
  EOS
end
`
	c, ok := parse_ruby_cask(only_fake, "fake-url")
	defer destroy_ruby_cask(c)
	testing.expect(t, !ok, "heredoc-only url must not parse as a cask download")
	testing.expect_value(t, c.url, "")

	// A heredoc-embedded url before the real one must not shadow it,
	// and neither must one inside an =begin/=end block comment.
	with_real := `cask("real-url") do
  version "1.0.0"
  caveats <<~EOS
    url "https://evil.example.com/fake.tar.gz"
  EOS
=begin
  url "https://evil.example.com/comment.tar.gz"
=end
  url "https://example.com/real.tar.gz"
end
`
	c2, ok2 := parse_ruby_cask(with_real, "real-url")
	defer destroy_ruby_cask(c2)
	testing.expect(t, ok2, "parse_ruby_cask should succeed")
	testing.expect_value(t, c2.token, "real-url")
	testing.expect_value(t, c2.url, "https://example.com/real.tar.gz")
}



@(test)
test_end_marker_data_section_not_scanned :: proc(t: ^testing.T) {
	// A cask example in the __END__ data section is DATA text, not
	// a declaration: it must not parse as a download.
	data_only := "__END__\n" +
		"cask \"app\" do\n" +
		"  url \"https://example.com/documentation-example.tar.gz\"\n" +
		"end\n"
	c, ok := parse_ruby_cask(data_only, "app")
	defer destroy_ruby_cask(c)
	testing.expect(t, !ok, "cask after __END__ must not parse")
	testing.expect_value(t, c.url, "")

	// An actual root cask before the marker stays valid, and the
	// data section cannot shadow its url.
	with_real := "cask \"real-app\" do\n" +
		"  version \"1.0.0\"\n" +
		"  url \"https://example.com/real.tar.gz\"\n" +
		"end\n" +
		"__END__\n" +
		"cask \"real-app\" do\n" +
		"  url \"https://evil.example.com/fake.tar.gz\"\n" +
		"end\n"
	c2, ok2 := parse_ruby_cask(with_real, "real-app")
	defer destroy_ruby_cask(c2)
	testing.expect(t, ok2, "root cask before __END__ should parse")
	testing.expect_value(t, c2.url, "https://example.com/real.tar.gz")

	// __END__ inside tracked non-code content (heredoc body, block
	// comment) is embedded text, not the marker; an indented
	// __END__ is ordinary code. The real url after all three must
	// still be found.
	embedded := "cask \"embedded-app\" do\n" +
		"  version \"1.0.0\"\n" +
		"  caveats <<~EOS\n" +
		"__END__\n" +
		"  EOS\n" +
		"=begin\n" +
		"__END__\n" +
		"=end\n" +
		"  x = __END__\n" +
		"  url \"https://example.com/embedded.tar.gz\"\n" +
		"end\n"
	c3, ok3 := parse_ruby_cask(embedded, "embedded-app")
	defer destroy_ruby_cask(c3)
	testing.expect(t, ok3, "__END__ in heredoc/comment must not end scanning")
	testing.expect_value(t, c3.url, "https://example.com/embedded.tar.gz")
}

@(test)
test_shift_expression_before_url_not_heredoc :: proc(t: ^testing.T) {
    // 1<<BITS is a shift, not a heredoc opener: queuing BITS as a
    // terminator would skip the url line and reject the cask.
    fixture := `cask "shift-app" do
  version "1.0.0"
  bits = 2
  flags = 1<<bits
  mask = value<<BITS
  url "https://example.com/app.tar.gz"
  caveats <<~EOS
    url "https://evil.example.com/fake.tar.gz"
  EOS
end
`
    c, ok := parse_ruby_cask(fixture, "shift-app")
    defer destroy_ruby_cask(c)
    testing.expect(t, ok, "shift before url must not break parsing")
    testing.expect_value(t, c.url, "https://example.com/app.tar.gz")
    // The terminator finder makes the same distinction, while real
    // heredocs (squiggly, spaced bare after a method name) still count.
    _, _, shift_ok := find_heredoc_terminator("flags = 1<<BITS")
    testing.expect(t, !shift_ok, "1<<BITS is not a heredoc")
    term, _, heredoc_ok := find_heredoc_terminator("caveats <<EOS")
    testing.expect(t, heredoc_ok && term == "EOS", "bare heredoc after method name still detected")
    term, _, heredoc_ok = find_heredoc_terminator("caveats <<~EOS")
    testing.expect(t, heredoc_ok && term == "EOS", "squiggly heredoc still detected")
}

@(test)
test_heredoc_terminator_trailing_whitespace_is_body :: proc(t: ^testing.T) {
	// "    EOS " (trailing space) is heredoc body, not the <<~EOS
	// terminator. Ending the heredoc there would let the =begin
	// body line open a block comment that swallows the real
	// terminator and the url after it.
	fixture := "cask \"trailing-ws\" do\n" +
		"  version \"1.0.0\"\n" +
		"  caveats <<~EOS\n" +
		"    EOS \n" +
		"=begin\n" +
		"  EOS\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"end\n"
	c, ok := parse_ruby_cask(fixture, "trailing-ws")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "trailing-whitespace body line must not end heredoc")
	testing.expect_value(t, c.url, "https://example.com/app.tar.gz")

	// Indentation and a CRLF line ending still terminate.
	tracker: Ruby_Noncode_Tracker
	_, opener_is_code := ruby_effective_code_line(&tracker, "  caveats <<~EOS")
	testing.expect(t, opener_is_code, "opener is code")
	_, body_is_code := ruby_effective_code_line(&tracker, "    EOS ")
	testing.expect(t, !body_is_code, "trailing space is body")
	_, term_is_code := ruby_effective_code_line(&tracker, "\tEOS\r")
	testing.expect(t, !term_is_code, "indented CRLF terminator")
	_, url_is_code := ruby_effective_code_line(&tracker, "  url \"https://example.com/app.tar.gz\"")
	testing.expect(t, url_is_code, "code resumes after terminator")
}

@(test)
test_multiline_literal_closing_suffix_keeps_scope :: proc(t: ^testing.T) {
	// Code after a multiline literal closes (`}; end`) is real code:
	// discarding the suffix left preflight open, so the postflight
	// write below was misattributed as a preflight file.
	fixture := "cask \"suffix-app\" do\n" +
		"  version \"1.0.0\"\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  preflight do\n" +
		"    note = %q{\n" +
		"text\n" +
		"}; end\n" +
		"  postflight do\n" +
		"    File.write(\"post-only.txt\", \"later\")\n" +
		"  end\n" +
		"end\n"
	c, ok := parse_ruby_cask(fixture, "suffix-app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "suffix fixture parses")
	testing.expect_value(t, len(c.preflight_files), 0)

	// Same for top-level scope: a helper method whose closing `end`
	// shares the literal's closing line must not swallow the real
	// cask header that follows.
	helper := "def helper\n" +
		"  note = %q{\n" +
		"text\n" +
		"}; end\n" +
		"cask \"real-app\" do\n" +
		"end\n"
	token, found := top_level_cask_token(helper)
	testing.expect(t, found, "cask header after helper method found")
	testing.expect_value(t, token, "real-app")
}

@(test)
test_top_level_cask_token_continuations :: proc(t: ^testing.T) {
	// A header split over several continuations is still the
	// header, token and `do` arriving on later physical lines.
	multi := "cask \\\n" +
		"  \"multi-app\" \\\n" +
		"  do\n" +
		"end\n"
	token, found := top_level_cask_token(multi)
	testing.expect(t, found, "multi-continuation header found")
	testing.expect_value(t, token, "multi-app")

	// A long continued statement before the header is joined
	// segment by segment (not rescanned per continuation) and
	// does not shadow or swallow the header after it.
	long_b := strings.builder_make(context.temp_allocator)
	strings.write_string(&long_b, "note = \"start\" \\\n")
	for _ in 0 ..< 200 {
		strings.write_string(&long_b, "  + \"a fairly long continued segment\" \\\n")
	}
	strings.write_string(&long_b, "  + \"end\"\n")
	strings.write_string(&long_b, "cask \"after-long\" do\nend\n")
	token, found = top_level_cask_token(strings.to_string(long_b))
	testing.expect(t, found, "header after long continued statement found")
	testing.expect_value(t, token, "after-long")

	// A backslash before a trailing comment still continues: the
	// comment ends the code segment, leaving the backslash last.
	commented := "cask \"comment-app\" \\ # trailing comment\n" +
		"  do\n" +
		"end\n"
	token, found = top_level_cask_token(commented)
	testing.expect(t, found, "header continued past trailing comment found")
	testing.expect_value(t, token, "comment-app")

	// A backslash inside a comment does not continue, so the
	// `do` on the next line is its own block opener, not this
	// header's: the real header after its `end` wins.
	comment_backslash := "cask \"nope\" # comment \\\n" +
		"do\n" +
		"end\n" +
		"cask \"real-app\" do\n" +
		"end\n"
	token, found = top_level_cask_token(comment_backslash)
	testing.expect(t, found, "header after comment-backslash line found")
	testing.expect_value(t, token, "real-app")

	// A comment-only continuation line ends the logical line:
	// its own trailing backslash is comment text, so the `do`
	// after it does not complete the header above.
	comment_only := "cask \"nope\" \\\n" +
		"# comment \\\n" +
		"do\n" +
		"end\n" +
		"cask \"real-app\" do\n" +
		"end\n"
	token, found = top_level_cask_token(comment_only)
	testing.expect(t, found, "header after comment-only continuation found")
	testing.expect_value(t, token, "real-app")

	// A '#' inside a quoted string that spans a continuation is
	// string content, not a comment: the string, and the logical
	// line, run on through the next continuation, so the fake
	// header it absorbs is not a declaration.
	quoted := "note = \"a \\\n" +
		"# b\" \\\n" +
		"cask \"fake\" do\n" +
		"end\n" +
		"cask \"real-app\" do\n" +
		"end\n"
	token, found = top_level_cask_token(quoted)
	testing.expect(t, found, "header after continued quoted string found")
	testing.expect_value(t, token, "real-app")

	// Same for a regexp literal spanning a continuation.
	regexp := "pattern = /a \\\n" +
		"# b/ \\\n" +
		"cask \"fake\" do\n" +
		"end\n" +
		"cask \"real-app\" do\n" +
		"end\n"
	token, found = top_level_cask_token(regexp)
	testing.expect(t, found, "header after continued regexp found")
	testing.expect_value(t, token, "real-app")

	// A header inside an ordinary multiline quoted string is
	// string content, not a declaration: a root helper file
	// holding only such an EXAMPLE must not validate as the
	// cask (single- and double-quoted alike), and the real
	// header after the string closes still counts.
	example_single := "EXAMPLE = '\n" +
		"cask \"app\" do\n" +
		"  url \"https://example.com/example.tar.gz\"\n" +
		"  binary \"app\"\n" +
		"end\n" +
		"'\n"
	_, found = top_level_cask_token(example_single)
	testing.expect(t, !found, "header inside multiline single-quoted string does not count")
	example_double := "EXAMPLE = \"\n" +
		"cask \"app\" do\n" +
		"end\n" +
		"\"\n" +
		"cask \"real-app\" do\n" +
		"end\n"
	token, found = top_level_cask_token(example_double)
	testing.expect(t, found, "header after multiline double-quoted string found")
	testing.expect_value(t, token, "real-app")
}

@(test)
test_percent_literal_not_heredoc :: proc(t: ^testing.T) {
	// Percent-literal content is string text: <<EOS inside %q{...}
	// must not queue a heredoc that swallows the url line.
	fixture := `cask "percent-app" do
  version "1.0.0"
  caveats %q{Use <<EOS in your shell script}
  caveats %Q[also <<~EOS here]
  caveats %(bare <<EOS form)
  caveats %q{nested {braces} and <<EOS}
  caveats %q{escaped \} then <<EOS}
  url "https://example.com/app.tar.gz"
end
`
	c, ok := parse_ruby_cask(fixture, "percent-app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "percent literal must not break parsing")
	testing.expect_value(t, c.url, "https://example.com/app.tar.gz")

	// A real heredoc after a percent literal on the same line is
	// still queued, and its body cannot supply the url.
	fixture2 := `cask "percent-heredoc" do
  version "1.0.0"
  caveats %q{note}, <<~EOS
    url "https://evil.example.com/fake.tar.gz"
  EOS
  url "https://example.com/real.tar.gz"
end
`
	c2, ok2 := parse_ruby_cask(fixture2, "percent-heredoc")
	defer destroy_ruby_cask(c2)
	testing.expect(t, ok2, "real heredoc after percent literal still tracked")
	testing.expect_value(t, c2.url, "https://example.com/real.tar.gz")

	// Modulo/format percent is not a literal opener, letter forms
	// included: `10 %q+1` is modulo by the variable q. Taking %q+
	// as a literal opener retains '+' as an unmatched delimiter
	// and hides the following url line from both scanners.
	fixture3 := `cask "percent-modulo" do
  version "1.0.0"
  q = 2
  unused = 10 %q+1
  url "https://example.com/app.tar.gz"
end
`
	c3, ok3 := parse_ruby_cask(fixture3, "percent-modulo")
	defer destroy_ruby_cask(c3)
	testing.expect(t, ok3, "letter-form modulo must not break parsing")
	testing.expect_value(t, c3.url, "https://example.com/app.tar.gz")

	testing.expect_value(t, percent_literal_end("x = a % b", 6), -1)
	testing.expect_value(t, percent_literal_end("x %= 2", 2), -1)
	testing.expect_value(t, percent_literal_end("x = 10 %(3)", 7), -1)
	testing.expect_value(t, percent_literal_end("unused = 10 %q+1", 12), -1)
	testing.expect_value(t, percent_literal_end("x = a) %w[b]", 7), -1)
	testing.expect(t, percent_literal_end("caveats %q{<<EOS}", 8) > 8, "%q literal recognized")
}

@(test)
test_regexp_literal_not_heredoc :: proc(t: ^testing.T) {
	// <<EOS inside a regexp is literal content, not a heredoc
	// opener: queuing EOS would skip the url line and reject the
	// cask. Escaped slashes, character classes, options, and a '#'
	// inside a regexp must not end the literal or start a comment.
	fixture := `cask "regexp-app" do
  version "1.0.0"
  pattern = /<<EOS/
  other = /a\/b <<~EOS [#] <<EOS/i
  url "https://example.com/app.tar.gz"
end
`
	c, ok := parse_ruby_cask(fixture, "regexp-app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "regexp literal must not break parsing")
	testing.expect_value(t, c.url, "https://example.com/app.tar.gz")

	// A real heredoc after a regexp on the same line is still
	// queued, and its body cannot supply the url.
	fixture2 := `cask "regexp-heredoc" do
  version "1.0.0"
  caveats(/x/), <<~EOS
    url "https://evil.example.com/fake.tar.gz"
  EOS
  url "https://example.com/real.tar.gz"
end
`
	c2, ok2 := parse_ruby_cask(fixture2, "regexp-heredoc")
	defer destroy_ruby_cask(c2)
	testing.expect(t, ok2, "real heredoc after regexp still tracked")
	testing.expect_value(t, c2.url, "https://example.com/real.tar.gz")

	// Division is not a regexp opener.
	testing.expect_value(t, regexp_literal_end("x = a / b", 6), -1)
	testing.expect_value(t, regexp_literal_end("x = 10 / 2", 7), -1)
	testing.expect_value(t, regexp_literal_end("x = (a + b) / c", 12), -1)
	testing.expect(t, regexp_literal_end("pattern = /<<EOS/", 10) > 10, "regexp after assignment recognized")
	testing.expect(t, regexp_literal_end("if /<<EOS/ =~ s", 3) > 3, "regexp after keyword recognized")
	_, _, regexp_heredoc := find_heredoc_terminator("pattern = /<<EOS/")
	testing.expect(t, !regexp_heredoc, "regexp <<EOS is not a heredoc in preflight scan")
}

@(test)
test_backtick_literal_not_heredoc :: proc(t: ^testing.T) {
	// <<EOS inside a backtick command literal is shell text, not a
	// Ruby heredoc opener: queuing EOS would skip the url line and
	// reject the cask. A '#' inside the literal is not a comment.
	fixture := "cask \"backtick-app\" do\n" +
		"  version \"1.0.0\"\n" +
		"  ignored = `cat <<EOS # shell comment`\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"end\n"
	c, ok := parse_ruby_cask(fixture, "backtick-app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "backtick literal must not break parsing")
	testing.expect_value(t, c.url, "https://example.com/app.tar.gz")

	// A real heredoc after a backtick literal on the same line is
	// still queued, and its body cannot supply the url. A backtick
	// heredoc delimiter (<<`EOS`) is still a heredoc.
	fixture2 := "cask \"backtick-heredoc\" do\n" +
		"  version \"1.0.0\"\n" +
		"  caveats `echo hi`, <<~EOS\n" +
		"    url \"https://evil.example.com/fake.tar.gz\"\n" +
		"  EOS\n" +
		"  url \"https://example.com/real.tar.gz\"\n" +
		"end\n"
	c2, ok2 := parse_ruby_cask(fixture2, "backtick-heredoc")
	defer destroy_ruby_cask(c2)
	testing.expect(t, ok2, "real heredoc after backtick literal still tracked")
	testing.expect_value(t, c2.url, "https://example.com/real.tar.gz")
	term, _, heredoc_ok := find_heredoc_terminator("caveats <<`EOS`")
	testing.expect(t, heredoc_ok && term == "EOS", "backtick heredoc delimiter still detected")
	_, _, backtick_heredoc := find_heredoc_terminator("ignored = `cat <<EOS`")
	testing.expect(t, !backtick_heredoc, "backtick <<EOS is not a heredoc in preflight scan")
}

@(test)
test_preflight_heredoc_exact_termination :: proc(t: ^testing.T) {
	// The preflight extractor's explicit heredoc consumer uses the
	// same exact termination as the tracker: "    EOS " (trailing
	// space) is caveats body, so the body's =begin is not a block
	// comment and the later preflight write is still extracted.
	fixture := "cask \"preflight-exact\" do\n" +
		"  version \"1.0.0\"\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  caveats <<~EOS\n" +
		"    EOS \n" +
		"=begin\n" +
		"  EOS\n" +
		"  preflight do\n" +
		"    File.write(\"#{staged_path}/note.txt\", <<~NOTE)\n" +
		"      hello\n" +
		"    NOTE\n" +
		"  end\n" +
		"end\n"
	c, ok := parse_ruby_cask(fixture, "preflight-exact")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "parse_ruby_cask should succeed")
	testing.expect_value(t, len(c.preflight_files), 1)
	if len(c.preflight_files) == 1 {
		testing.expect_value(t, c.preflight_files[0].path, "note.txt")
	}

	// A bare <<EOS terminator may not be indented; <<~EOS may, but
	// neither tolerates trailing whitespace.
	testing.expect(t, !heredoc_line_terminates("  EOS", "EOS", false), "indented bare terminator is body")
	testing.expect(t, heredoc_line_terminates("EOS", "EOS", false), "bare terminator")
	testing.expect(t, heredoc_line_terminates("  EOS\r", "EOS", true), "indented squiggly terminator with CRLF")
	testing.expect(t, !heredoc_line_terminates("  EOS ", "EOS", true), "trailing space is body")
}

@(test)
test_multiline_percent_literal_begin_not_block_comment :: proc(t: ^testing.T) {
	// =begin inside a multiline %q{...} literal is string content,
	// not a block comment: the url after the literal (shared
	// tracker) and the later preflight write (preflight consumer)
	// must both survive.
	fixture := `cask "percent-begin" do
  version "1.0.0"
  caveats %q{
=begin
example text
}
  url "https://example.com/app.tar.gz"
  preflight do
    File.write("#{staged_path}/note.txt", "hello")
  end
end
`
	c, ok := parse_ruby_cask(fixture, "percent-begin")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "multiline %q literal must not break parsing")
	testing.expect_value(t, c.url, "https://example.com/app.tar.gz")
	testing.expect_value(t, len(c.preflight_files), 1)
	if len(c.preflight_files) == 1 {
		testing.expect_value(t, c.preflight_files[0].path, "note.txt")
	}

	// A genuine block comment outside a literal is still filtered.
	fixture2 := `cask "percent-begin2" do
  version "1.0.0"
=begin
  url "https://evil.example.com/comment.tar.gz"
=end
  url "https://example.com/real.tar.gz"
end
`
	c2, ok2 := parse_ruby_cask(fixture2, "percent-begin2")
	defer destroy_ruby_cask(c2)
	testing.expect(t, ok2, "genuine block comment still filtered")
	testing.expect_value(t, c2.url, "https://example.com/real.tar.gz")
}

@(test)
test_quoted_heredoc_delimiter_with_hyphen :: proc(t: ^testing.T) {
	// <<~'END-TEXT' is a valid quoted delimiter: the body (with its
	// =begin line) is heredoc text and the real url follows.
	fixture := `cask "hyphen-heredoc" do
  version "1.0.0"
  caveats <<~'END-TEXT'
=begin
  END-TEXT
  url "https://example.com/app.tar.gz"
end
`
	c, ok := parse_ruby_cask(fixture, "hyphen-heredoc")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "quoted hyphen delimiter must be recognized")
	testing.expect_value(t, c.url, "https://example.com/app.tar.gz")

	term, indented, found := find_heredoc_terminator("caveats <<~'END-TEXT'")
	testing.expect(t, found && indented, "find_heredoc_terminator recognizes quoted hyphen delimiter")
	testing.expect_value(t, term, "END-TEXT")
}

@(test)
test_preflight_consumes_every_queued_heredoc :: proc(t: ^testing.T) {
	// Two heredocs queued on one line: the preflight consumer must
	// consume both bodies before directive scanning, or the second
	// body's =begin opens a block comment swallowing the write.
	fixture := `cask "two-heredocs" do
  version "1.0.0"
  url "https://example.com/app.tar.gz"
  notes = [<<~ONE, <<~TWO]
first
ONE
=begin
TWO
  preflight do
    File.write("#{staged_path}/note.txt", "hello")
  end
end
`
	c, ok := parse_ruby_cask(fixture, "two-heredocs")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "parse_ruby_cask should succeed")
	testing.expect_value(t, len(c.preflight_files), 1)
	if len(c.preflight_files) == 1 {
		testing.expect_value(t, c.preflight_files[0].path, "note.txt")
	}
}

@(test)
test_nine_heredocs_on_one_line_all_tracked :: proc(t: ^testing.T) {
	// Nine heredocs opened on one line: every terminator must be
	// queued, in order. Dropping the ninth left its body's =begin
	// to open a block comment that swallowed the real url after
	// the ninth terminator.
	fixture := "cask \"nine-heredocs\" do\n" +
		"  version \"1.0.0\"\n" +
		"  caveats [<<~H1, <<~H2, <<~H3, <<~H4, <<~H5, <<~H6, <<~H7, <<~H8, <<~H9]\n" +
		"one\nH1\ntwo\nH2\nthree\nH3\nfour\nH4\nfive\nH5\n" +
		"six\nH6\nseven\nH7\neight\nH8\n=begin\nH9\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"end\n"
	c, ok := parse_ruby_cask(fixture, "nine-heredocs")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "ninth heredoc body must not swallow the url")
	testing.expect_value(t, c.url, "https://example.com/app.tar.gz")

	// The queue is append-only with a consuming head: a heredoc
	// opened after earlier ones drained still tracks its own
	// terminator, not a stale queued one.
	tracker: Ruby_Noncode_Tracker
	_, is_code := ruby_effective_code_line(&tracker, "  caveats <<~FIRST")
	testing.expect(t, is_code, "first opener is code")
	_, is_code = ruby_effective_code_line(&tracker, "FIRST")
	testing.expect(t, !is_code, "first terminator is not code")
	_, is_code = ruby_effective_code_line(&tracker, "  caveats <<~SECOND")
	testing.expect(t, is_code, "second opener is code")
	_, is_code = ruby_effective_code_line(&tracker, "FIRST")
	testing.expect(t, !is_code, "stale terminator does not end second heredoc")
	_, is_code = ruby_effective_code_line(&tracker, "SECOND")
	testing.expect(t, !is_code, "second terminator is not code")
	_, is_code = ruby_effective_code_line(&tracker, "  url \"https://example.com/app.tar.gz\"")
	testing.expect(t, is_code, "code resumes after second terminator")
}

@(test)
test_ruby_cask_semicolon_scope_transitions_and_receiver_keyword :: proc(t: ^testing.T) {
	real_sha :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	// `end; on_linux do` closes the helper and opens the live
	// Linux block on one line (net delta zero): the checksum
	// inside must be retained, not discarded with the helper.
	transition := "cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  def helper\n" +
		"    1\n" +
		"  end; on_linux do\n" +
		"    sha256 \"" + real_sha + "\"\n" +
		"  end\n" +
		"end\n"
	c, ok := parse_ruby_cask(transition, "app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "semicolon transition cask parses")
	testing.expect_value(t, c.sha256, real_sha)
	// Helper opening and closing on one line, live block after.
	one_line := "cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  def helper; 1; end; on_linux do\n" +
		"    sha256 \"" + real_sha + "\"\n" +
		"  end\n" +
		"end\n"
	c2, ok2 := parse_ruby_cask(one_line, "app")
	defer destroy_ruby_cask(c2)
	testing.expect(t, ok2, "one-line helper transition cask parses")
	testing.expect_value(t, c2.sha256, real_sha)
	// `obj.then if true` inside a helper: `then` is a method
	// name, `if` a postfix modifier opening nothing; the
	// helper's end must clear exclusion before sha256.
	receiver := "cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  def helper\n" +
		"    value = obj.then if true\n" +
		"  end\n" +
		"  sha256 \"" + real_sha + "\"\n" +
		"end\n"
	c3, ok3 := parse_ruby_cask(receiver, "app")
	defer destroy_ruby_cask(c3)
	testing.expect(t, ok3, "receiver-then helper cask parses")
	testing.expect_value(t, c3.sha256, real_sha)
	testing.expect_value(t, ruby_block_depth_delta("value = obj.then if true"), 0)
	testing.expect_value(t, ruby_block_depth_delta("value = obj&.then if true"), 0)
	// Variable scope: assignment after the helper closes on a
	// semicolon line stays in scope for interpolation.
	var_scope := "cask \"app\" do\n" +
		"  def helper\n" +
		"    1\n" +
		"  end; base = \"kept\"\n" +
		"  url \"https://example.com/#{base}.tar.gz\"\n" +
		"  sha256 \"" + real_sha + "\"\n" +
		"end\n"
	c4, ok4 := parse_ruby_cask(var_scope, "app")
	defer destroy_ruby_cask(c4)
	testing.expect(t, ok4, "variable-scope transition cask parses")
	testing.expect_value(t, c4.url, "https://example.com/kept.tar.gz")
}

@(test)
test_ruby_cask_directive_before_trailing_end :: proc(t: ^testing.T) {
	// `url "..."; end` inside on_linux: the directive belongs to the
	// Linux scope and must not be discarded with the closure (which
	// used to fall back to the macOS URL).
	fixture := "cask \"app\" do\n" +
		"  version \"1.0.0\"\n" +
		"  on_macos do\n" +
		"    url \"https://example.com/mac.zip\"\n" +
		"    sha256 \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"\n" +
		"  end\n" +
		"  on_linux do\n" +
		"    sha256 \"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\"; end\n" +
		"  on_linux do\n" +
		"    url \"https://example.com/linux.tar.gz\"; end\n" +
		"end\n"
	c, ok := parse_ruby_cask(fixture, "app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "parse should succeed")
	testing.expect_value(t, c.url, "https://example.com/linux.tar.gz")
	testing.expect_value(t, c.sha256, "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")
}

@(test)
test_parse_ruby_cask_download_fields_scoped_to_selected_cask :: proc(t: ^testing.T) {
	// Helper methods are not called when the file loads: their
	// url/sha256 must not overwrite the selected cask's, whether
	// the helper sits after the cask, before it, or inside it.
	real_sha :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	helper_sha :: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
	after := "cask \"app\" do\n" +
		"  version \"1.0\"\n" +
		"  sha256 \"" + real_sha + "\"\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  binary \"app\"\n" +
		"end\n" +
		"def documentation_example\n" +
		"  sha256 \"" + helper_sha + "\"\n" +
		"  url \"https://example.com/example.tar.gz\"\n" +
		"end\n"
	c, ok := parse_ruby_cask(after, "app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "cask with trailing helper parses")
	testing.expect_value(t, c.url, "https://example.com/app.tar.gz")
	testing.expect_value(t, c.sha256, real_sha)

	before := "def documentation_example\n" +
		"  sha256 \"" + helper_sha + "\"\n" +
		"  url \"https://example.com/example.tar.gz\"\n" +
		"end\n" +
		"cask \"app\" do\n" +
		"  version \"1.0\"\n" +
		"  sha256 \"" + real_sha + "\"\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"end\n"
	c2, ok2 := parse_ruby_cask(before, "app")
	defer destroy_ruby_cask(c2)
	testing.expect(t, ok2, "cask with leading helper parses")
	testing.expect_value(t, c2.url, "https://example.com/app.tar.gz")
	testing.expect_value(t, c2.sha256, real_sha)

	inside := "cask \"app\" do\n" +
		"  version \"1.0\"\n" +
		"  def helper_url\n" +
		"    sha256 \"" + helper_sha + "\"\n" +
		"    url \"https://example.com/example.tar.gz\"\n" +
		"  end\n" +
		"  sha256 \"" + real_sha + "\"\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"end\n"
	c3, ok3 := parse_ruby_cask(inside, "app")
	defer destroy_ruby_cask(c3)
	testing.expect(t, ok3, "cask with nested helper parses")
	testing.expect_value(t, c3.url, "https://example.com/app.tar.gz")
	testing.expect_value(t, c3.sha256, real_sha)

	// A helper alone supplies no download fields: the cask has
	// no url of its own, so parsing must fail rather than fall
	// back to the helper's.
	only_helper := "cask \"app\" do\n" +
		"  version \"1.0\"\n" +
		"  binary \"app\"\n" +
		"end\n" +
		"def documentation_example\n" +
		"  url \"https://example.com/example.tar.gz\"\n" +
		"end\n"
	c4, ok4 := parse_ruby_cask(only_helper, "app")
	defer destroy_ruby_cask(c4)
	testing.expect(t, !ok4, "helper url does not satisfy a cask without one")
	testing.expect_value(t, c4.url, "")

	// Platform-block selection is preserved inside the scope:
	// the on_linux url wins over the top-level one, and a helper
	// after the cask still cannot overwrite it.
	platform := "cask \"app\" do\n" +
		"  version \"1.0\"\n" +
		"  url \"https://example.com/generic.tar.gz\"\n" +
		"  on_linux do\n" +
		"    sha256 \"" + real_sha + "\"\n" +
		"    url \"https://example.com/linux.tar.gz\"\n" +
		"  end\n" +
		"  on_macos do\n" +
		"    url \"https://example.com/macos.tar.gz\"\n" +
		"  end\n" +
		"end\n" +
		"def documentation_example\n" +
		"  url \"https://example.com/example.tar.gz\"\n" +
		"end\n"
	c5, ok5 := parse_ruby_cask(platform, "app")
	defer destroy_ruby_cask(c5)
	testing.expect(t, ok5, "platform cask with trailing helper parses")
	testing.expect_value(t, c5.url, "https://example.com/linux.tar.gz")
	testing.expect_value(t, c5.sha256, real_sha)

	// A multiline literal closing inside a hash: the suffix after
	// the literal delimiter is the hash-closing `}`, which must
	// count (stripping it left the helper exclusion open and
	// discarded the sha256 after the helper).
	hash_literal := "cask \"app\" do\n" +
		"  url \"https://example.com/app-linux.tar.gz\"\n" +
		"  binary \"app\"\n" +
		"  def helper\n" +
		"    {\n" +
		"      note: %q{\n" +
		"text\n" +
		"}}\n" +
		"  end\n" +
		"  sha256 \"" + real_sha + "\"\n" +
		"end\n"
	c6, ok6 := parse_ruby_cask(hash_literal, "app")
	defer destroy_ruby_cask(c6)
	testing.expect(t, ok6, "hash-literal helper cask parses")
	testing.expect_value(t, c6.sha256, real_sha)

	// `end while false` closes the begin block; the postfix
	// condition is not a new opener cancelling the close (which
	// likewise discarded the sha256 after the helper).
	postfix := "cask \"app\" do\n" +
		"  url \"https://example.com/app-linux.tar.gz\"\n" +
		"  binary \"app\"\n" +
		"  def helper\n" +
		"    begin\n" +
		"      1\n" +
		"    end while false\n" +
		"  end\n" +
		"  sha256 \"" + real_sha + "\"\n" +
		"end\n"
	c7, ok7 := parse_ruby_cask(postfix, "app")
	defer destroy_ruby_cask(c7)
	testing.expect(t, ok7, "postfix-while helper cask parses")
	testing.expect_value(t, c7.sha256, real_sha)

	// An unparenthesized setter (`def value= new_value`): the '='
	// belongs to the method name, so the definition opens a block
	// and its `end` must not close the cask before sha256. A
	// genuine endless definition (`def value = 1`) still has no end.
	setter := "cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  def value= new_value\n" +
		"    @value = new_value\n" +
		"  end\n" +
		"  def answer = 1\n" +
		"  sha256 \"" + real_sha + "\"\n" +
		"end\n"
	c8, ok8 := parse_ruby_cask(setter, "app")
	defer destroy_ruby_cask(c8)
	testing.expect(t, ok8, "setter helper cask parses")
	testing.expect_value(t, c8.sha256, real_sha)

	// Assigned loop expressions (`result = while false ... end`,
	// likewise until) open a block; their `end` must not close the
	// cask before sha256. A postfix condition on an assignment
	// does not open one.
	assigned_loop := "cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  binary \"app\"\n" +
		"  result = while false\n" +
		"    1\n" +
		"  end\n" +
		"  other = until true\n" +
		"    2\n" +
		"  end\n" +
		"  sha256 \"" + real_sha + "\"\n" +
		"end\n"
	c9, ok9 := parse_ruby_cask(assigned_loop, "app")
	defer destroy_ruby_cask(c9)
	testing.expect(t, ok9, "assigned-loop cask parses")
	testing.expect_value(t, c9.sha256, real_sha)

	// A postfix conditional on a literal assignment
	// (`value = "x" if true`) opens nothing: the masked literal
	// leaves an operand placeholder, so it cannot read as an
	// assigned `if` whose phantom scope kept helper exclusion
	// active past the helper's `end`, dropping the sha256 after
	// it. A genuine assigned `if` still opens.
	postfix_literal := "cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  binary \"app\"\n" +
		"  def helper\n" +
		"    value = \"x\" if true\n" +
		"    other = if true\n" +
		"      \"y\"\n" +
		"    end\n" +
		"  end\n" +
		"  sha256 \"" + real_sha + "\"\n" +
		"end\n"
	c9b, ok9b := parse_ruby_cask(postfix_literal, "app")
	defer destroy_ruby_cask(c9b)
	testing.expect(t, ok9b, "postfix-literal helper cask parses")
	testing.expect_value(t, c9b.sha256, real_sha)

	// Real whitespace before an assigned block is not a masked
	// literal: `value =   begin` (three spaces) opens the begin
	// scope, whose first `end` closes it and whose helper `end`
	// must not close the cask before sha256. The placeholder
	// keeps the postfix-literal reading above intact.
	testing.expect(t, strings.contains(strip_quoted_literals(`value = "x" if true`), "0 if"), "masked literal leaves operand placeholder")
	spaced_begin := "cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  binary \"app\"\n" +
		"  def helper\n" +
		"    value =   begin\n" +
		"      1\n" +
		"    end\n" +
		"  end\n" +
		"  sha256 \"" + real_sha + "\"\n" +
		"end\n"
	c9c, ok9c := parse_ruby_cask(spaced_begin, "app")
	defer destroy_ruby_cask(c9c)
	testing.expect(t, ok9c, "spaced assigned-begin helper cask parses")
	testing.expect_value(t, c9c.sha256, real_sha)

	// Division after a completed literal is not a regexp opener:
	// `quotient = /a/ / 2; end` and the character-literal form
	// `quotient = ?/ / 2; end` keep the helper's closing `end`
	// (masking and comment scanning alike), so the sha256 after
	// the helper survives.
	testing.expect(t, strings.contains(strip_quoted_literals("quotient = /a/ / 2; end"), "/ 2; end"), "division after regexp stays visible")
	testing.expect(t, strings.contains(strip_quoted_literals("quotient = ?/ / 2; end"), "/ 2; end"), "division after character literal stays visible")
	testing.expect_value(t, find_unquoted_comment_index("quotient = /a/ / 2 # note"), 19)
	testing.expect_value(t, find_unquoted_comment_index("quotient = ?/ / 2 # note"), 18)
	division_exprs := []string{"quotient = /a/ / 2; end", "quotient = ?/ / 2; end"}
	for expr in division_exprs {
		// The resumable comment scanner agrees: the trailing
		// '#' is a comment, not regexp content.
		state: Ruby_Comment_Scan_State
		comment_at := -1
		line := strings.concatenate([]string{expr, " # note"})
		for idx := 0; idx < len(line); idx += 1 {
			if ruby_comment_scan_byte(&state, line[idx]) {
				comment_at = idx
				break
			}
		}
		testing.expect_value(t, comment_at, len(expr) + 1)
		division := strings.concatenate([]string{
			"cask \"app\" do\n",
			"  url \"https://example.com/app.tar.gz\"\n",
			"  binary \"app\"\n",
			"  def helper\n    ",
			expr,
			"\n  sha256 \"",
			real_sha,
			"\"\nend\n",
		})
		cd, okd := parse_ruby_cask(division, "app")
		testing.expect(t, okd, "division-after-literal helper cask parses")
		testing.expect_value(t, cd.sha256, real_sha)
		destroy_ruby_cask(cd)
	}

	// `cask("app")do`: the closing parenthesis bounds the `do`,
	// so the header opens the cask body instead of selecting
	// only the header line and losing url/sha256.
	testing.expect(t, ruby_has_do_token(`cask("app")do`), "do after closing parenthesis counts")
	do_count, _ := ruby_do_token_counts(`cask("app")do`)
	testing.expect_value(t, do_count, 1)
	paren_do := "cask(\"app\")do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  sha256 \"" + real_sha + "\"\n" +
		"end\n"
	c9d, ok9d := parse_ruby_cask(paren_do, "app")
	defer destroy_ruby_cask(c9d)
	testing.expect(t, ok9d, "paren-do cask parses")
	testing.expect_value(t, c9d.sha256, real_sha)

	// `handlers[0]do` inside a helper: the closing bracket bounds
	// the `do`, so the block counts toward helper exclusion and
	// the sha256 after the helper survives. A receiver-qualified
	// `handlers[0].do` is a method name, not a block opener.
	testing.expect(t, ruby_has_do_token(`handlers[0]do`), "do after closing bracket counts")
	bracket_do_count, _ := ruby_do_token_counts(`handlers[0]do`)
	testing.expect_value(t, bracket_do_count, 1)
	testing.expect(t, !ruby_has_do_token(`handlers[0].do`), "receiver-qualified do is a method name")
	bracket_do := "cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  def helper\n" +
		"    handlers[0]do\n" +
		"      1\n" +
		"    end\n" +
		"  end\n" +
		"  sha256 \"" + real_sha + "\"\n" +
		"end\n"
	c9e, ok9e := parse_ruby_cask(bracket_do, "app")
	defer destroy_ruby_cask(c9e)
	testing.expect(t, ok9e, "bracket-do helper cask parses")
	testing.expect_value(t, c9e.sha256, real_sha)

	// An unparenthesized default argument (`def helper value = 1`)
	// is a regular definition requiring `end`, not an endless one:
	// treating it as endless made the helper's `end` close the
	// cask and discarded the sha256 after it. A genuine endless
	// definition (`def answer = 1`, above) still has no end.
	testing.expect(t, !ruby_def_is_endless("def helper value = 1"), "unparenthesized default is not endless")
	testing.expect(t, !ruby_def_is_endless("def helper value, other = 1"), "later unparenthesized default is not endless")
	testing.expect(t, !ruby_def_is_endless("private def helper value = 1"), "modified default def is not endless")
	testing.expect(t, ruby_def_is_endless("def helper = 1"), "genuine endless def")
	testing.expect(t, ruby_def_is_endless("def self.helper = 1"), "receiver endless def")
	testing.expect(t, ruby_def_is_endless("def helper(value = 1) = value"), "parenthesized default endless def")
	default_arg := "cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  def helper value = 1\n" +
		"    value\n" +
		"  end\n" +
		"  sha256 \"" + real_sha + "\"\n" +
		"end\n"
	c10, ok10 := parse_ruby_cask(default_arg, "app")
	defer destroy_ruby_cask(c10)
	testing.expect(t, ok10, "default-arg helper cask parses")
	testing.expect_value(t, c10.sha256, real_sha)

	// `end` before an expression delimiter (`end, 2`, `end]`)
	// closes its block; a longer identifier (`ending`) does not.
	// Missing the delimiter form left helper exclusion open and
	// discarded the sha256 after the helper.
	testing.expect_value(t, ruby_block_depth_delta("end, 2"), -1)
	testing.expect_value(t, ruby_block_depth_delta("end]"), -1)
	testing.expect_value(t, ruby_block_depth_delta("ending = 1"), 0)
	end_delim := "cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  def helper\n" +
		"    [\n" +
		"      begin\n" +
		"        1\n" +
		"      end, 2\n" +
		"    ]\n" +
		"  end\n" +
		"  sha256 \"" + real_sha + "\"\n" +
		"end\n"
	c11, ok11 := parse_ruby_cask(end_delim, "app")
	defer destroy_ruby_cask(c11)
	testing.expect(t, ok11, "end-delimiter helper cask parses")
	testing.expect_value(t, c11.sha256, real_sha)

	// An endless method whose body expression opens a block
	// (`def helper = begin ... end`) has no method-closing `end`,
	// but the expression's `end` must balance the begin, not
	// close the cask before sha256. Same for a `do` block body.
	testing.expect_value(t, ruby_block_depth_delta("def helper = begin"), 1)
	testing.expect_value(t, ruby_block_depth_delta("def helper = 1"), 0)
	endless_begin := "cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  binary \"app\"\n" +
		"  def helper = begin\n" +
		"    1\n" +
		"  end\n" +
		"  sha256 \"" + real_sha + "\"\n" +
		"end\n"
	ce, oke := parse_ruby_cask(endless_begin, "app")
	defer destroy_ruby_cask(ce)
	testing.expect(t, oke, "endless-begin helper cask parses")
	testing.expect_value(t, ce.sha256, real_sha)

	// `result = beginning` assigns a variable whose name starts
	// with the keyword: it must not open a block (leaving helper
	// exclusion active and discarding the sha256), while a real
	// assigned `= begin` expression still does.
	testing.expect_value(t, ruby_block_depth_delta("result = beginning"), 0)
	testing.expect_value(t, ruby_block_depth_delta("result = begin"), 1)
	beginning := "cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  binary \"app\"\n" +
		"  def helper\n" +
		"    result = beginning\n" +
		"  end\n" +
		"  sha256 \"" + real_sha + "\"\n" +
		"end\n"
	cb, okb := parse_ruby_cask(beginning, "app")
	defer destroy_ruby_cask(cb)
	testing.expect(t, okb, "beginning-variable helper cask parses")
	testing.expect_value(t, cb.sha256, real_sha)

	// Metadata and artifacts are scoped to the selected cask too:
	// a helper's version/name/binary must not supply them, while a
	// legitimate top-level variable the cask references stays in
	// scope for interpolation. A variable assigned only inside
	// the helper is not in scope.
	scoped := "def documentation_example\n" +
		"  version \"0.0\"\n" +
		"  name \"Example Only\"\n" +
		"  binary \"example-only\"\n" +
		"  channel = \"helper\"\n" +
		"end\n" +
		"channel = \"stable\"\n" +
		"cask \"app\" do\n" +
		"  version \"1.0\"\n" +
		"  name \"App\"\n" +
		"  url \"https://example.com/#{channel}/app-#{version}.tar.gz\"\n" +
		"  binary \"app\"\n" +
		"end\n"
	c12, ok12 := parse_ruby_cask(scoped, "app")
	defer destroy_ruby_cask(c12)
	testing.expect(t, ok12, "scoped metadata cask parses")
	testing.expect_value(t, c12.version, "1.0")
	testing.expect_value(t, c12.name, "App")
	testing.expect_value(t, c12.url, "https://example.com/stable/app-1.0.tar.gz")
	testing.expect_value(t, len(c12.binaries), 1)
	if len(c12.binaries) == 1 {
		testing.expect_value(t, c12.binaries[0], "app")
	}
}

@(test)
test_parse_ruby_cask_tab_do_and_compact_singleton_class :: proc(t: ^testing.T) {
	sha :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	// A tab between the cask token and `do` is ordinary Ruby
	// whitespace: the header opens a block, so the body (url and
	// sha256) belongs to the cask instead of the header reading
	// as a one-line cask with no download fields.
	testing.expect_value(t, ruby_block_depth_delta("cask      \tdo"), 1)
	testing.expect(t, !ruby_has_do_token("undo"), "identifier containing do is not a block opener")
	tabbed := "cask \"app\"\tdo\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  sha256 \"" + sha + "\"\n" +
		"end\n"
	c, ok := parse_ruby_cask(tabbed, "app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "tab-separated do cask parses")
	testing.expect_value(t, c.url, "https://example.com/app.tar.gz")
	testing.expect_value(t, c.sha256, sha)

	// `class<<self` (no spaces) opens a singleton-class helper
	// scope: depth accounting must count it, or its `end` closes
	// the cask and the sha256 after it is discarded, leaving an
	// empty checksum that validation accepts.
	testing.expect_value(t, ruby_block_depth_delta("class<<self"), 1)
	testing.expect_value(t, ruby_block_depth_delta("class << self"), 1)
	singleton := "cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  binary \"app\"\n" +
		"  class<<self\n" +
		"    def helper; 1; end\n" +
		"  end\n" +
		"  sha256 \"" + sha + "\"\n" +
		"end\n"
	c2, ok2 := parse_ruby_cask(singleton, "app")
	defer destroy_ruby_cask(c2)
	testing.expect(t, ok2, "compact singleton-class cask parses")
	testing.expect_value(t, c2.url, "https://example.com/app.tar.gz")
	testing.expect_value(t, c2.sha256, sha)
}

@(test)
test_ruby_cask_trigger6_regressions :: proc(t: ^testing.T) {
	sha :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	// A `do` inside a URL string is not a block opener: counting
	// `;do;` added a nesting level, kept in_macos set through the
	// Linux block, and the fallback returned the macOS archive.
	platforms := "cask \"app\" do\n" +
		"  on_macos do\n" +
		"    url \"https://example.com/mac;do;archive.tar.gz\"\n" +
		"  end\n" +
		"  on_linux do\n" +
		"    url \"https://example.com/linux.tar.gz\" # do\n" +
		"  end\n" +
		"  sha256 \"" + sha + "\"\n" +
		"end\n"
	c, ok := parse_ruby_cask(platforms, "app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "platform cask with ;do; in URL parses")
	testing.expect_value(t, c.url, "https://example.com/linux.tar.gz")
	testing.expect_value(t, c.sha256, sha)

	// Consecutive closing `end` tokens each close a block, while
	// a postfix condition still belongs to the closed block.
	testing.expect_value(t, ruby_block_depth_delta("end end"), -2)
	testing.expect_value(t, ruby_block_depth_delta("end while false"), -1)
	testing.expect_value(t, ruby_block_depth_delta("end end while false"), -2)
	testing.expect_value(t, ruby_block_depth_delta("begin end end"), -1)
	helper := "cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  def helper\n" +
		"    begin\n" +
		"      1\n" +
		"    end end\n" +
		"  sha256 \"" + sha + "\"\n" +
		"end\n"
	c2, ok2 := parse_ruby_cask(helper, "app")
	defer destroy_ruby_cask(c2)
	testing.expect(t, ok2, "helper closed by end end parses")
	testing.expect_value(t, c2.sha256, sha)

	// `class <<self` is a singleton-class declaration, not a
	// heredoc: queuing `self` as a terminator swallowed the
	// closing `end` and the sha256 after it. A real heredoc
	// after a method name still queues.
	_, _, singleton_heredoc := find_heredoc_terminator("class <<self")
	testing.expect(t, !singleton_heredoc, "class <<self is not a heredoc")
	term, _, caveats_heredoc := find_heredoc_terminator("caveats <<EOS")
	testing.expect(t, caveats_heredoc && term == "EOS", "caveats <<EOS is still a heredoc")
	decls := []string{"class <<self", "class << self"}
	for decl in decls {
		singleton := strings.concatenate([]string{
			"cask \"app\" do\n",
			"  url \"https://example.com/app.tar.gz\"\n",
			"  ", decl, "\n",
			"    def helper; 1; end\n",
			"  end\n",
			"  sha256 \"", sha, "\"\n",
			"end\n",
		}, context.temp_allocator)
		c3, ok3 := parse_ruby_cask(singleton, "app")
		testing.expect(t, ok3, "singleton-class cask parses")
		testing.expect_value(t, c3.sha256, sha)
		destroy_ruby_cask(c3)
	}

	// A multiline regexp is one literal: a cask header inside it
	// is not a declaration, and the real header after the closing
	// slash still validates. Division opens no such state.
	embedded :: "PATTERN = /\n" +
		"cask \"app\" do\n" +
		"  url \"example.tar.gz\"\n" +
		"end\n" +
		"/\n"
	_, embedded_found := top_level_cask_token(embedded)
	testing.expect(t, !embedded_found, "header inside multiline regexp does not validate")
	real := embedded +
		"cask \"real\" do\n" +
		"  url \"https://example.com/real.tar.gz\"\n" +
		"end\n"
	token, real_found := top_level_cask_token(real)
	testing.expect(t, real_found && token == "real", "header after multiline regexp validates")
	division := strings.concatenate([]string{"ratio = total / count\n", real[len(embedded):]}, context.temp_allocator)
	token, real_found = top_level_cask_token(division)
	testing.expect(t, real_found && token == "real", "division does not swallow the header")
}

@(test)
test_ruby_cask_scope_tracking_regressions :: proc(t: ^testing.T) {
	sha :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

	// A multiline quoted string before the cask is literal text:
	// a `def` inside it must not open a helper scope in the
	// variable-scope filter and exclude the assignment and cask
	// after it, leaving the interpolation unresolved.
	example := "EXAMPLE = '\n" +
		"def helper\n" +
		"'\n" +
		"channel=\"stable\"\n" +
		"cask \"app\" do\n" +
		"  url \"https://example.com/#{channel}/app.tar.gz\"\n" +
		"  sha256 \"" + sha + "\"\n" +
		"end\n"
	c, ok := parse_ruby_cask(example, "app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "cask after multiline string example parses")
	testing.expect_value(t, c.url, "https://example.com/stable/app.tar.gz")
	testing.expect_value(t, c.sha256, sha)

	// Nested block expressions on a declaration line each open a
	// scope: a default argument's `begin` and a `then begin`
	// need their own `end`, beyond the def/if opener. Postfix
	// conditions and endless definitions keep their distinctions.
	testing.expect_value(t, ruby_block_depth_delta("def helper(value = begin"), 2)
	testing.expect_value(t, ruby_block_depth_delta("if true then begin"), 2)
	testing.expect_value(t, ruby_block_depth_delta("result = if true then begin"), 2)
	testing.expect_value(t, ruby_block_depth_delta("def helper = if true then begin"), 2)
	testing.expect_value(t, ruby_block_depth_delta("x = compute while false"), 0)
	testing.expect_value(t, ruby_block_depth_delta("x = compute if true"), 0)
	testing.expect_value(t, ruby_block_depth_delta("def helper = 1"), 0)
	testing.expect_value(t, ruby_block_depth_delta("return if true"), 0)
	testing.expect_value(t, ruby_block_depth_delta("return begin"), 1)
	testing.expect_value(t, ruby_block_depth_delta("while true do"), 1)
	testing.expect_value(t, ruby_block_depth_delta("if true then items.each do"), 2)
	// A separator `do` belongs to its loop even when the loop is
	// nested under another primary: counting if+while+do as
	// three scopes for two `end`s left helper exclusion active
	// past the helper and dropped the sha256 after it. Genuine
	// method-call blocks around the loop still count: before it,
	// after its `then`, after its own separator, and inside a
	// parenthesized or begin/end condition expression.
	testing.expect_value(t, ruby_block_depth_delta("if true then while false do"), 2)
	testing.expect_value(t, ruby_block_depth_delta("if true then until false do"), 2)
	testing.expect_value(t, ruby_block_depth_delta("if true then for x in y do"), 2)
	testing.expect_value(t, ruby_block_depth_delta("begin while true do"), 2)
	testing.expect_value(t, ruby_block_depth_delta("begin begin"), 2)
	testing.expect_value(t, ruby_block_depth_delta("foo.begin while false"), 0)
	testing.expect_value(t, ruby_block_depth_delta("result = if true then while false do"), 2)
	testing.expect_value(t, ruby_block_depth_delta("def helper = if true then while false do"), 2)
	testing.expect_value(t, ruby_block_depth_delta("def helper(value = while true do"), 2)
	testing.expect_value(t, ruby_block_depth_delta("while true do while false do"), 2)
	testing.expect_value(t, ruby_block_depth_delta("while true do items.each do"), 2)
	testing.expect_value(t, ruby_block_depth_delta("while false then items.each do"), 2)
	testing.expect_value(t, ruby_block_depth_delta("if true then items.each do while false"), 3)
	testing.expect_value(t, ruby_block_depth_delta("if true then items.each do while false do"), 3)
	testing.expect_value(t, ruby_block_depth_delta("items.each do while false do"), 2)
	testing.expect_value(t, ruby_block_depth_delta("when 1 then while false do"), 1)
	testing.expect_value(t, ruby_block_depth_delta("while (items.each do end) do"), 1)
	testing.expect_value(t, ruby_block_depth_delta("while begin items.each do end end do"), 1)
	nested_loop := "cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  binary \"app\"\n" +
		"  def helper\n" +
		"    if true then while false do\n" +
		"      1\n" +
		"    end\n" +
		"    end\n" +
		"  end\n" +
		"  sha256 \"" + sha + "\"\n" +
		"end\n"
	c_nested, ok_nested := parse_ruby_cask(nested_loop, "app")
	testing.expect(t, ok_nested, "nested-loop helper cask parses")
	testing.expect_value(t, c_nested.sha256, sha)
	destroy_ruby_cask(c_nested)
	testing.expect_value(t, ruby_block_depth_delta("result = def foo"), 1)
	testing.expect_value(t, ruby_block_depth_delta("private def helper(value = begin"), 2)
	testing.expect_value(t, ruby_block_depth_delta("caveats <<begin"), 0)
	testing.expect_value(t, ruby_block_depth_delta("arr << begin"), 1)

	default_begin := "cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  binary \"app\"\n" +
		"  def helper(value = begin\n" +
		"    1\n" +
		"  end)\n" +
		"    value\n" +
		"  end\n" +
		"  sha256 \"" + sha + "\"\n" +
		"end\n"
	c2, ok2 := parse_ruby_cask(default_begin, "app")
	defer destroy_ruby_cask(c2)
	testing.expect(t, ok2, "default-begin helper cask parses")
	testing.expect_value(t, c2.sha256, sha)

	then_begin := "cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  binary \"app\"\n" +
		"  def helper\n" +
		"    if true then begin\n" +
		"      1\n" +
		"    end\n" +
		"    end\n" +
		"  end\n" +
		"  sha256 \"" + sha + "\"\n" +
		"end\n"
	c3, ok3 := parse_ruby_cask(then_begin, "app")
	defer destroy_ruby_cask(c3)
	testing.expect(t, ok3, "then-begin helper cask parses")
	testing.expect_value(t, c3.sha256, sha)

	// Character literals are not brace scopes: `?{` and `?\{`
	// inside a helper must not add a depth level that its `end`
	// then leaves open, discarding the sha256. Real hash/block
	// braces (ternary branches, predicate-method blocks) stay.
	// Masked to the operand placeholder, with no brace scope.
	testing.expect_value(t, strings.trim_space(strip_quoted_literals("?{")), "0")
	testing.expect_value(t, strings.trim_space(strip_quoted_literals("?\\{")), "0")
	testing.expect(t, strings.contains(strip_quoted_literals("x = cond ? {a: 1} : {}"), "{"), "ternary hash braces preserved")
	testing.expect(t, strings.contains(strip_quoted_literals("items.any?{ |x| x }"), "{"), "predicate block brace preserved")
	testing.expect(t, strings.contains(strip_quoted_literals("x = {a: 1}"), "{"), "hash brace preserved")

	char_literals := []string{"?{", "?\\{"}
	for literal in char_literals {
		fixture := strings.concatenate([]string{
			"cask \"app\" do\n",
			"  url \"https://example.com/app.tar.gz\"\n",
			"  binary \"app\"\n",
			"  def helper\n",
			"    ", literal, "\n",
			"  end\n",
			"  sha256 \"", sha, "\"\n",
			"end\n",
		}, context.temp_allocator)
		c4, ok4 := parse_ruby_cask(fixture, "app")
		testing.expect(t, ok4, "character-literal helper cask parses")
		testing.expect_value(t, c4.sha256, sha)
		destroy_ruby_cask(c4)
	}
}

@(test)
test_ruby_cask_trigger8_regressions :: proc(t: ^testing.T) {
	sha :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

	// Predicate/bang method names that spell a keyword
	// (`begin?`, `begin!`) call a method; they do not open a
	// `begin` block. Counting one left helper exclusion open
	// and discarded the sha256 after the helper. A real
	// assigned/returned `begin` still opens its scope.
	testing.expect_value(t, ruby_block_depth_delta("result = begin?"), 0)
	testing.expect_value(t, ruby_block_depth_delta("result = begin!"), 0)
	testing.expect_value(t, ruby_block_depth_delta("return begin?"), 0)
	testing.expect_value(t, ruby_block_depth_delta("result = begin"), 1)
	testing.expect_value(t, ruby_block_depth_delta("return begin"), 1)
	predicate := "cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  binary \"app\"\n" +
		"  def helper\n" +
		"    check = begin?\n" +
		"    other = begin!\n" +
		"  end\n" +
		"  sha256 \"" + sha + "\"\n" +
		"end\n"
	c, ok := parse_ruby_cask(predicate, "app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "begin?/begin! helper cask parses")
	testing.expect_value(t, c.sha256, sha)

	// Character literals whose byte is a literal delimiter
	// (`?/`, `?'`, `?%`, `?#`) open no multiline
	// regexp/quote/percent state: `?/` taken as a regexp
	// opener swallowed the helper's `end` and the sha256
	// after it as regexp content.
	char_literals := []string{"?/", "?'", "?%", "?#", "?\\u{2f}"}
	for literal in char_literals {
		fixture := strings.concatenate([]string{
			"cask \"app\" do\n",
			"  url \"https://example.com/app.tar.gz\"\n",
			"  binary \"app\"\n",
			"  def helper\n",
			"    marker = ", literal, "\n",
			"  end\n",
			"  sha256 \"", sha, "\"\n",
			"end\n",
		}, context.temp_allocator)
		c2, ok2 := parse_ruby_cask(fixture, "app")
		testing.expect(t, ok2, "delimiter character-literal helper cask parses")
		testing.expect_value(t, c2.sha256, sha)
		destroy_ruby_cask(c2)
	}

	// A real regexp after a ternary `?` still scans as a
	// regexp (its `#` is content, not a comment), and the
	// sha256 after the helper survives.
	ternary_regexp := "cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  binary \"app\"\n" +
		"  def helper\n" +
		"    pattern = cond ? /a#b/ : /c/\n" +
		"  end\n" +
		"  sha256 \"" + sha + "\"\n" +
		"end\n"
	c3, ok3 := parse_ruby_cask(ternary_regexp, "app")
	defer destroy_ruby_cask(c3)
	testing.expect(t, ok3, "ternary-regexp helper cask parses")
	testing.expect_value(t, c3.sha256, sha)

	// The resumable comment scanner agrees with the
	// whole-line scan on character literals: the delimiter
	// byte opens no regexp/quote/percent/comment state.
	samples := []string{
		"marker = ?/ # comment",
		"marker = ?# # comment",
		"marker = ?' # comment",
		"marker = ?% # comment",
		"marker = ?\\u{23} # comment",
		"marker = ?\\x23 # comment",
		"marker = ?\\043 # comment",
		"marker = ?\\C-a # comment",
		"marker = ?\\M-\\C-a # comment",
		"x = cond ? /re#x/ : y # comment",
		"x = foo? # comment",
		"x = items.any?{ |v| v } # comment",
	}
	for sample in samples {
		state: Ruby_Comment_Scan_State
		comment_idx := -1
		for i in 0 ..< len(sample) {
			if ruby_comment_scan_byte(&state, sample[i]) {
				comment_idx = i
				break
			}
		}
		testing.expect_value(t, comment_idx, find_unquoted_comment_index(sample))
	}
}

@(test)
test_ruby_cask_trigger11_regressions :: proc(t: ^testing.T) {
	sha :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

	// A nested string inside interpolation pairs its own quotes:
	// the "{" in "#{helper("{")}" is string content, not a scope
	// brace. Masking it as one kept helper exclusion active past
	// the helper's `end` and discarded the sha256 after it. Real
	// hash braces around an interpolated string stay visible, and
	// a '#' inside a nested string is not a comment (whole-line
	// and resumable comment scans agree).
	testing.expect(
		t,
		!strings.contains(strip_quoted_literals(`note = "#{helper("{")}"`), "{"),
		"nested-string brace masked",
	)
	testing.expect(
		t,
		strings.contains(strip_quoted_literals(`x = {a: "#{1}"}`), "{"),
		"real hash brace preserved around interpolation",
	)
	testing.expect(
		t,
		!strings.contains(strip_quoted_literals(`note = %Q{#{helper("}")}}`), "}"),
		"percent-literal nested-string brace masked",
	)
	testing.expect(
		t,
		!strings.contains(strip_quoted_literals(`pattern = /#{helper("}")}/`), "}"),
		"regexp nested-string brace masked",
	)
	comment_samples := []string{
		`note = "#{helper("#")}" # comment`,
		`note = "#{helper("{")}" # comment`,
		`note = %Q{#{helper("#")}} # comment`,
		`pattern = /#{helper("#")}/ # comment`,
		`note = "#{/a/ / 2}" # comment`,
		`note = "#{"a" / 2}" # comment`,
	}
	for sample in comment_samples {
		testing.expect_value(
			t,
			find_unquoted_comment_index(sample),
			len(sample) - len("# comment"),
		)
		state: Ruby_Comment_Scan_State
		comment_idx := -1
		for i in 0 ..< len(sample) {
			if ruby_comment_scan_byte(&state, sample[i]) {
				comment_idx = i
				break
			}
		}
		testing.expect_value(t, comment_idx, find_unquoted_comment_index(sample))
	}
	nested := "cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  binary \"app\"\n" +
		"  def helper\n" +
		"    note = \"#{helper(\"{\")}\"\n" +
		"  end\n" +
		"  sha256 \"" + sha + "\"\n" +
		"end\n"
	c, ok := parse_ruby_cask(nested, "app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "nested-interpolation helper cask parses")
	testing.expect_value(t, c.sha256, sha)

	// The same nesting carried across lines: the nested string
	// on the interpolation's second line cannot close the outer
	// string, so the helper still ends at its own `end`.
	multiline_nested := "cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  binary \"app\"\n" +
		"  def helper\n" +
		"    note = \"#{\n" +
		"      helper(\"}\")\n" +
		"    }\"\n" +
		"  end\n" +
		"  sha256 \"" + sha + "\"\n" +
		"end\n"
	cm, okm := parse_ruby_cask(multiline_nested, "app")
	defer destroy_ruby_cask(cm)
	testing.expect(t, okm, "multiline nested-interpolation helper cask parses")
	testing.expect_value(t, cm.sha256, sha)

	// A closing `end` inside an expression counts where it sits:
	// `(begin 1 end)` nets to zero instead of leaving the begin
	// scope for the helper's `end` to close. Longer identifiers,
	// labels, symbols, and method calls named `end` close
	// nothing, and a postfix condition after the closer still
	// opens nothing.
	testing.expect_value(t, ruby_block_depth_delta("value = (begin 1 end)"), 0)
	testing.expect_value(t, ruby_block_depth_delta("value = (begin 1 end) while false"), 0)
	testing.expect_value(t, ruby_block_depth_delta("ending = 1"), 0)
	testing.expect_value(t, ruby_block_depth_delta("x = {end: 1}"), 0)
	testing.expect_value(t, ruby_block_depth_delta("x = :end"), 0)
	testing.expect_value(t, ruby_block_depth_delta("x = range.end"), 0)
	testing.expect_value(t, ruby_block_depth_delta("def foo(value = begin 1 end)"), 1)
	paren_begin := "cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  binary \"app\"\n" +
		"  def helper\n" +
		"    value = (begin 1 end)\n" +
		"  end\n" +
		"  sha256 \"" + sha + "\"\n" +
		"end\n"
	c2, ok2 := parse_ruby_cask(paren_begin, "app")
	defer destroy_ruby_cask(c2)
	testing.expect(t, ok2, "parenthesized begin/end helper cask parses")
	testing.expect_value(t, c2.sha256, sha)

	// A multiline literal's closing suffix keeps its completed
	// operand: `} if false` is a postfix conditional on the
	// literal, not a new conditional block, and `} / 2` is
	// division, not a regexp opener. Either misreading left the
	// helper exclusion active and discarded the sha256.
	suffixes := []string{" if false", " unless true", " while false", " / 2"}
	for suffix in suffixes {
		fixture := strings.concatenate([]string{
			"cask \"app\" do\n",
			"  url \"https://example.com/app.tar.gz\"\n",
			"  binary \"app\"\n",
			"  def helper\n",
			"    note = %q{\n",
			"text\n",
			"}", suffix, "\n",
			"  end\n",
			"  sha256 \"", sha, "\"\n",
			"end\n",
		}, context.temp_allocator)
		c3, ok3 := parse_ruby_cask(fixture, "app")
		testing.expect(t, ok3, "multiline-literal suffix helper cask parses")
		testing.expect_value(t, c3.sha256, sha)
		destroy_ruby_cask(c3)
	}
}

@(test)
test_parenthesized_cask_header_spanning_lines :: proc(t: ^testing.T) {
	// A parenthesized header may span lines without a backslash:
	// the unmatched '(' continues the logical line until the
	// assembled header reaches parse_cask_header_line.
	fixture := "cask(\n" +
		"  \"paren-app\"\n" +
		") do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  sha256 \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"\n" +
		"end\n"
	token, found := top_level_cask_token(fixture)
	testing.expect(t, found, "parenthesized multiline header found")
	testing.expect_value(t, token, "paren-app")
	c, ok := parse_ruby_cask(fixture, "paren-app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "parenthesized multiline header cask parses")
	testing.expect_value(t, c.url, "https://example.com/app.tar.gz")
	testing.expect_value(t, c.sha256, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")

	// Blank and comment-only lines inside the parentheses are
	// part of the same logical line in Ruby.
	commented := "cask( # the token follows\n" +
		"\n" +
		"  # still the header\n" +
		"  \"commented-app\")do\n" +
		"  url \"https://example.com/commented.tar.gz\"\n" +
		"end\n"
	token, found = top_level_cask_token(commented)
	testing.expect(t, found, "commented parenthesized header found")
	testing.expect_value(t, token, "commented-app")
	c2, ok2 := parse_ruby_cask(commented, "commented-app")
	defer destroy_ruby_cask(c2)
	testing.expect(t, ok2, "commented parenthesized header cask parses")
	testing.expect_value(t, c2.url, "https://example.com/commented.tar.gz")
}

@(test)
test_percent_after_local_variable_is_modulo :: proc(t: ^testing.T) {
	// `total` is a local, so `%q+1` is modulo by q, not a %q+...+
	// literal: taking it as one left a literal open across the
	// sha256 line and emptied the checksum.
	fixture := `cask "modulo-app" do
  version "1.0.0"
  url "https://example.com/app.tar.gz"
  q = 2
  total = 10
  unused = total %q+1
  sha256 "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
end
`
	c, ok := parse_ruby_cask(fixture, "modulo-app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "local-variable modulo cask parses")
	testing.expect_value(t, c.sha256, "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")

	// The same distinction on one line, and the method-call form
	// staying a literal: `caveats` is not a known local.
	line := "q = 2; total = 10; unused = total %q+1"
	testing.expect_value(t, percent_literal_end(line, strings.index(line, "%")), -1)
	testing.expect(t, percent_literal_end("caveats %q{text}", 8) > 8, "caveats %q stays a literal")
	// A numeric literal ending in a-f is still an operand:
	// `0xff %q+1` is modulo, not a %q+...+ literal hiding the
	// helper's end and the sha256 after it.
	testing.expect_value(t, percent_literal_end("unused = 0xff %q+1", 14), -1)
	hex_fixture := `cask "hex-modulo-app" do
  version "1.0.0"
  url "https://example.com/app.tar.gz"
  binary "app"
  def helper(q = 2)
    unused = 0xff %q+1
  end
  sha256 "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
end
`
	hc, hok := parse_ruby_cask(hex_fixture, "hex-modulo-app")
	defer destroy_ruby_cask(hc)
	testing.expect(t, hok, "hex modulo cask parses")
	testing.expect_value(t, hc.sha256, "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")
	// A local bound by interpolation in an interpolating
	// heredoc body is in scope after it: `total %q+1` is
	// modulo, not a literal hiding the sha256.
	heredoc_fixture := "cask \"heredoc-local-app\" do\n" +
		"  version \"1.0.0\"\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  binary \"app\"\n" +
		"  def helper(q = 2)\n" +
		"    text = <<~EOS\n" +
		"      value #{total = 10}\n" +
		"    EOS\n" +
		"    unused = total %q+1\n" +
		"  end\n" +
		"  sha256 \"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\"\n" +
		"end\n"
	dc, dok := parse_ruby_cask(heredoc_fixture, "heredoc-local-app")
	defer destroy_ruby_cask(dc)
	testing.expect(t, dok, "heredoc local cask parses")
	testing.expect_value(t, dc.sha256, "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")

	// A local assigned inside a helper method is not in scope in
	// the cask body: `caveats %q{...}` there is still the DSL
	// method taking a string literal, fake sha256 included.
	scoped := "def helper\n" +
		"  caveats = 1\n" +
		"end\n" +
		"cask \"scoped-app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  sha256 \"cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc\"\n" +
		"  caveats %q{\n" +
		"    sha256 \"dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd\"\n" +
		"  }\n" +
		"end\n"
	c2, ok2 := parse_ruby_cask(scoped, "scoped-app")
	defer destroy_ruby_cask(c2)
	testing.expect(t, ok2, "helper-local scope cask parses")
	testing.expect_value(t, c2.sha256, "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc")
}

@(test)
test_sha256_locals_same_line_multiline_params_and_interpolation :: proc(t: ^testing.T) {
	sha :: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
	// Binding established before the header on the same physical
	// line (`total = 10; cask ...`): the synthetic bindings must
	// preserve it, or `total %q+1` hides the sha256.
	same_line := "q = 2\n" +
		"total = 10; cask \"same-line-app\" do\n" +
		"  version \"1.0.0\"\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  unused = total %q+1\n" +
		"  sha256 \"" + sha + "\"\n" +
		"end\n"
	c, ok := parse_ruby_cask(same_line, "same-line-app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "same-line binding cask parses")
	testing.expect_value(t, c.sha256, sha)
	testing.expect(t, c.sha256_declared, "sha256 declared")

	// Multiline method parameters bind like single-line ones.
	single := "cask \"params-app\" do\n" +
		"  version \"1.0.0\"\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  def helper(total, q = 2)\n" +
		"    total %q+1\n" +
		"  end\n" +
		"  sha256 \"" + sha + "\"\n" +
		"end\n"
	multi := "cask \"params-app\" do\n" +
		"  version \"1.0.0\"\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  def helper(\n" +
		"    total,\n" +
		"    q = 2\n" +
		"  )\n" +
		"    total %q+1\n" +
		"  end\n" +
		"  sha256 \"" + sha + "\"\n" +
		"end\n"
	cs, oks := parse_ruby_cask(single, "params-app")
	defer destroy_ruby_cask(cs)
	cm, okm := parse_ruby_cask(multi, "params-app")
	defer destroy_ruby_cask(cm)
	testing.expect(t, oks && okm, "param casks parse")
	testing.expect_value(t, cs.sha256, sha)
	testing.expect_value(t, cm.sha256, sha)

	// Interpolation assignment opening mid-line on a multiline
	// literal's continuation line binds the local.
	interp := "cask \"interp-app\" do\n" +
		"  version \"1.0.0\"\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  q = 2\n" +
		"  note = \"first\n" +
		"  text #{total = 10} more\n" +
		"  last\"\n" +
		"  unused = total %q+1\n" +
		"  sha256 \"" + sha + "\"\n" +
		"end\n"
	ci, oki := parse_ruby_cask(interp, "interp-app")
	defer destroy_ruby_cask(ci)
	testing.expect(t, oki, "interpolation local cask parses")
	testing.expect_value(t, ci.sha256, sha)

	// Declared but unresolved sha256 is recorded as declared
	// (download fails closed); explicit no_check and absent
	// declarations are distinguishable.
	unresolved := "cask \"unresolved-app\" do\n" +
		"  version \"1.0.0\"\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  sha256 some_checksum_variable\n" +
		"end\n"
	cu, oku := parse_ruby_cask(unresolved, "unresolved-app")
	defer destroy_ruby_cask(cu)
	testing.expect(t, oku, "unresolved sha cask parses")
	testing.expect(t, cu.sha256_declared, "unresolved sha256 still declared")
	testing.expect_value(t, cu.sha256, "")
	no_check := "cask \"no-check-app\" do\n" +
		"  version \"1.0.0\"\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  sha256 :no_check\n" +
		"end\n"
	cn, okn := parse_ruby_cask(no_check, "no-check-app")
	defer destroy_ruby_cask(cn)
	testing.expect(t, okn, "no_check cask parses")
	testing.expect(t, cn.sha256_declared, "no_check sha256 declared")
	testing.expect_value(t, cn.sha256, "no_check")

	// Parenthesized call forms resolve like the bare forms:
	// sha256(:no_check) is the explicit opt-out, not an
	// unresolved declaration, and sha256("...") is the value.
	paren_no_check := "cask \"paren-no-check-app\" do\n" +
		"  version \"1.0.0\"\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  sha256(:no_check)\n" +
		"end\n"
	cp, okp := parse_ruby_cask(paren_no_check, "paren-no-check-app")
	defer destroy_ruby_cask(cp)
	testing.expect(t, okp, "parenthesized no_check cask parses")
	testing.expect_value(t, cp.sha256, "no_check")
	paren_sha := "cask \"paren-sha-app\" do\n" +
		"  version \"1.0.0\"\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  sha256(\"" + sha + "\")\n" +
		"end\n"
	cq, okq := parse_ruby_cask(paren_sha, "paren-sha-app")
	defer destroy_ruby_cask(cq)
	testing.expect(t, okq, "parenthesized sha256 cask parses")
	testing.expect_value(t, cq.sha256, sha)

	// A macOS arch opt-out must not override the declared
	// Linux checksum: intel: names the macOS value, the
	// x86_64_linux: key is selected on Linux x64. The
	// reverse mixed declaration selects the Linux opt-out.
	mixed := "sha256 intel: :no_check, x86_64_linux: \"" + sha + "\"\n"
	picked := pick_sha256_for_host(mixed, "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked)
	testing.expect_value(t, picked, sha)
	mixed_reverse := "sha256 intel: \"" + sha + "\", x86_64_linux: :no_check\n"
	picked_reverse := pick_sha256_for_host(mixed_reverse, "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_reverse)
	testing.expect_value(t, picked_reverse, "no_check")

	// Multi-line continuation preserves the full sha256 statement and
	// platform scope so host opt-outs and host digests both reach the
	// parsed cask (even alongside an inactive intel: :no_check).
	host := current_cask_host()
	host_key := fmt.tprintf("%s_%s:", "x86_64" if host.arch == "x64" else host.arch, host.os)
	inactive_key := "intel:" if host.os == "linux" || host.arch != "x64" else "arm:"

	multiline_optout := fmt.tprintf(
		"cask \"ml-optout\" do\n  version \"1.0.0\"\n  url \"https://example.com/app.tar.gz\"\n  sha256 %s \"%s\",\n         %s :no_check\nend\n",
		inactive_key, sha, host_key,
	)
	cmlo, okmlo := parse_ruby_cask(multiline_optout, "ml-optout")
	defer destroy_ruby_cask(cmlo)
	testing.expect(t, okmlo, "multiline opt-out cask parses")
	testing.expect(t, cmlo.sha256_declared, "multiline opt-out declared")
	testing.expect_value(t, cmlo.sha256, "no_check")

	multiline_digest := fmt.tprintf(
		"cask \"ml-digest\" do\n  version \"1.0.0\"\n  url \"https://example.com/app.tar.gz\"\n  sha256 %s :no_check,\n         %s \"%s\"\nend\n",
		inactive_key, host_key, sha,
	)
	cmld, okmld := parse_ruby_cask(multiline_digest, "ml-digest")
	defer destroy_ruby_cask(cmld)
	testing.expect(t, okmld, "multiline host digest cask parses")
	testing.expect(t, cmld.sha256_declared, "multiline host digest declared")
	testing.expect_value(t, cmld.sha256, sha)

	// An unresolved host checksum must not fall back to an inactive
	// platform's :no_check or borrow a later key's quoted digest.
	unresolved_optout := fmt.tprintf(
		"cask \"unresolved-optout\" do\n  version \"1.0.0\"\n  url \"https://example.com/app.tar.gz\"\n  sha256 %s ENV[\"APP_SHA\"],\n         %s :no_check\nend\n",
		host_key, inactive_key,
	)
	cuo, okuo := parse_ruby_cask(unresolved_optout, "unresolved-optout")
	defer destroy_ruby_cask(cuo)
	testing.expect(t, okuo, "unresolved host checksum cask parses")
	testing.expect(t, cuo.sha256_declared, "unresolved host checksum stays declared")
	testing.expect_value(t, cuo.sha256, "")

	unresolved_digest := "sha256 x86_64_linux: some_var, intel: \"" + sha + "\"\n"
	picked_unresolved := pick_sha256_for_host(unresolved_digest, "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_unresolved)
	testing.expect_value(t, picked_unresolved, "")

	// Redundant balanced parentheses around a static quoted checksum
	// literal remain valid, while grouped expressions are rejected.
	grouped_digest := "sha256 linux: (\"" + sha + "\"), intel: :no_check\n"
	picked_grouped := pick_sha256_for_host(grouped_digest, "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_grouped)
	testing.expect_value(t, picked_grouped, sha)
	grouped_expr := "sha256 linux: (\"" + sha + "\" + \"x\"), intel: :no_check\n"
	picked_grouped_expr := pick_sha256_for_host(grouped_expr, "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_grouped_expr)
	testing.expect_value(t, picked_grouped_expr, "")

	// `end=>` inside a helper hash literal is a closing `end` followed
	// by a hash rocket, not a setter name; it must not unbalance nesting
	// and hide the following sha256 directive.
	end_rocket_cask := "cask \"end-rocket\" do\n" +
		"  version \"1.0.0\"\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  def helper\n" +
		"    { begin 1 end=>2 }\n" +
		"  end\n" +
		"  sha256 \"" + sha + "\"\n" +
		"end\n"
	cer, oker := parse_ruby_cask(end_rocket_cask, "end-rocket")
	defer destroy_ruby_cask(cer)
	testing.expect(t, oker, "end=> helper cask parses")
	testing.expect(t, cer.sha256_declared, "sha256 after end=> helper remains declared")
	testing.expect_value(t, cer.sha256, sha)

	// Compound :no_check expressions must not opt out of verification.
	testing.expect(t, !ruby_sha256_no_check("sha256 :no_check || \"" + sha + "\"\n", nil), "compound || opt-out rejected")
	testing.expect(t, !ruby_sha256_no_check("sha256(:no_check) if true\n", nil), "conditional opt-out rejected")
	testing.expect(t, !ruby_sha256_no_check("sha256 x86_64_linux: :no_check.to_s, intel: :no_check\n", []string{"x86_64_linux:"}), "chained method on :no_check rejected")
	picked_compound := pick_sha256_for_host("sha256 x86_64_linux: :no_check.to_s, intel: :no_check\n", "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_compound)
	testing.expect_value(t, picked_compound, "")

	// Shorthand punctuation global interpolation (#$") inside a multiline
	// string in a helper must not prematurely close the string or hide
	// the cask's sha256 directive.
	shorthand_interp_cask := "cask \"shorthand-interp\" do\n" +
		"  version \"1.0.0\"\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  def helper\n" +
		"    \"line1\n" +
		"#$\"\n" +
		"\"\n" +
		"  end\n" +
		"  sha256 \"" + sha + "\"\n" +
		"end\n"
	csi, oksi := parse_ruby_cask(shorthand_interp_cask, "shorthand-interp")
	defer destroy_ruby_cask(csi)
	testing.expect(t, oksi, "shorthand punctuation global helper cask parses")
	testing.expect(t, csi.sha256_declared, "sha256 after #$\" helper remains declared")
	testing.expect_value(t, csi.sha256, sha)

	// Explicitly braced hash syntax after a keyed digest or :no_check.
	picked_braced := pick_sha256_for_host("sha256({ x86_64_linux: \"" + sha + "\" })\n", "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_braced)
	testing.expect_value(t, picked_braced, sha)
	testing.expect(t, ruby_sha256_no_check("sha256({ x86_64_linux: :no_check })\n", []string{"x86_64_linux:"}), "braced :no_check recognized")
	testing.expect(t, !ruby_sha256_no_check("sha256({ x86_64_linux: :no_check }) || \"" + sha + "\"\n", []string{"x86_64_linux:"}), "braced :no_check with trailing || rejected")
	if current_cask_host().os == "linux" {
		testing.expect(t, ruby_sha256_no_check("sha256 :no_check if OS.linux?\n", nil), "host-active OS.linux? postfix conditional accepted")
		testing.expect(t, ruby_sha256_no_check("sha256 :no_check if (OS.linux?)\n", nil), "parenthesized host-active OS.linux? postfix conditional accepted")
		testing.expect(t, ruby_sha256_no_check("sha256 :no_check if(OS.linux?)\n", nil), "if(OS.linux?) without space accepted")
		testing.expect(t, ruby_sha256_no_check("sha256(:no_check,)\n", nil), "trailing comma in parenthesized :no_check accepted")
		testing.expect(t, !ruby_sha256_no_check("sha256 :no_check if OS.mac?\n", nil), "inactive OS.mac? postfix conditional rejected")
	}
	// Transformed hash expressions must remain unresolved instead of
	// accepting the first hash literal's value before .merge; static
	// hashes with an active OS guard stay resolved.
	picked_merged := pick_sha256_for_host("sha256({ x86_64_linux: \"" + sha + "\" }.merge(x86_64_linux: \"other\"))\n", "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_merged)
	testing.expect_value(t, picked_merged, "")
	picked_guarded_hash := pick_sha256_for_host("sha256({ x86_64_linux: \"" + sha + "\", arm64_linux: \"other\" }) if OS.linux?\n", "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_guarded_hash)
	testing.expect_value(t, picked_guarded_hash, sha)
	picked_trailing_hash := pick_sha256_for_host("sha256({ x86_64_linux: \"" + sha + "\", arm64_linux: \"other\" },)\n", "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_trailing_hash)
	testing.expect_value(t, picked_trailing_hash, sha)
	picked_semicolon_hash := pick_sha256_for_host("sha256({ x86_64_linux: \"" + sha + "\", arm64_linux: \"other\" }); name \"App\"\n", "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_semicolon_hash)
	testing.expect_value(t, picked_semicolon_hash, sha)
	picked_semicolon_merged := pick_sha256_for_host("sha256({ x86_64_linux: \"" + sha + "\" }.merge(x86_64_linux: \"other\")); name \"App\"\n", "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_semicolon_merged)
	testing.expect_value(t, picked_semicolon_merged, "")
	picked_semicolon_second := pick_sha256_for_host("sha256 arm64_linux: \"a;b\"; sha256 x86_64_linux: \"" + sha + "\"\n", "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_semicolon_second)
	testing.expect_value(t, picked_semicolon_second, sha)

	// Compact single-line platform blocks must retain scope so an inactive
	// on_macos checksum never matches a Linux cask download.
	compact_scope_cask := "cask \"compact-scope\" do\n" +
		"  url \"https://example.com/linux.tar.gz\"\n" +
		"  on_macos do; sha256 x86_64_linux: \"mac-digest\"; end\n" +
		"  on_linux do; sha256 x86_64_linux: \"" + sha + "\"; end\n" +
		"end\n"
	ccs, okcs := parse_ruby_cask(compact_scope_cask, "compact-scope")
	defer destroy_ruby_cask(ccs)
	testing.expect(t, okcs, "compact platform block cask parses")
	if current_cask_host().arch == "x64" {
		testing.expect_value(t, ccs.sha256, sha)
	}

	// Same-segment conditional inside on_macos has net depth 0, and nested
	// blocks inside an unrelated sha256 value must not discard the directive.
	picked_nested_block := pick_sha256_for_host("sha256 x86_64_linux: \"" + sha + "\", arm64_linux: (checksums.fetch(:arm64_linux) do \"other\" end)\n", "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_nested_block)
	testing.expect_value(t, picked_nested_block, sha)
	picked_inactive_guard := pick_sha256_for_host("sha256(x86_64_linux: \"" + sha + "\") if OS.mac?\n", "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_inactive_guard)
	testing.expect_value(t, picked_inactive_guard, "")

	inline_cond_src := "on_macos do\n  if true then nil end\nend\nsha256 x86_64_linux: \"" + sha + "\"\n"
	picked_inline_cond := find_sha256_value_for_key(inline_cond_src, "x86_64_linux:")
	defer delete(picked_inline_cond)
	testing.expect_value(t, picked_inline_cond, sha)

	inline_cond_cask := fmt.tprintf("cask \"inline-cond\" do\n  url \"https://example.com/linux.tar.gz\"\n%send\n", inline_cond_src)
	cic, okic := parse_ruby_cask(inline_cond_cask, "inline-cond")
	defer destroy_ruby_cask(cic)
	testing.expect(t, okic, "inline cond inside on_macos cask parses")
	if current_cask_host().arch == "x64" {
		testing.expect_value(t, cic.sha256, sha)
	}

	// Receiver-qualified `obj. do` inside on_macos must not keep inactive_depth
	// open, and multiline parenthesized sha256 calls must buffer until balanced.
	recv_do_src := "on_macos do; obj. do; end\nsha256 x86_64_linux: \"" + sha + "\"\n"
	picked_recv_do := find_sha256_value_for_key(recv_do_src, "x86_64_linux:")
	defer delete(picked_recv_do)
	testing.expect_value(t, picked_recv_do, sha)

	def_in_macos_src := "on_macos do\n  def helper\n    1\n  end\nend\nsha256 x86_64_linux: \"" + sha + "\"\n"
	picked_def_in_macos := find_sha256_value_for_key(def_in_macos_src, "x86_64_linux:")
	defer delete(picked_def_in_macos)
	testing.expect_value(t, picked_def_in_macos, sha)

	multiline_paren_sha := "sha256(x86_64_linux: \"" + sha + "\",\n       arm64_linux: \"other\"\n)\n"
	picked_ml_paren := pick_sha256_for_host(multiline_paren_sha, "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_ml_paren)
	testing.expect_value(t, picked_ml_paren, sha)
	testing.expect(t, ruby_sha256_no_check("sha256(x86_64_linux: :no_check,\n       arm64_linux: :no_check\n)\n", []string{"x86_64_linux:"}), "multiline parenthesized keyed opt-out stays buffered until closing paren")

	// Sigil-qualified names (`@rescue`, `@@rescue`) and conditional value
	// expressions (`arm64_linux: if true ... end`) are not postfix guards.
	picked_ivar_rescue := pick_sha256_for_host("sha256 x86_64_linux: \"" + sha + "\", arm64_linux: @rescue\n", "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_ivar_rescue)
	testing.expect_value(t, picked_ivar_rescue, sha)
	picked_cvar_rescue := pick_sha256_for_host("sha256 x86_64_linux: \"" + sha + "\", arm64_linux: @@rescue\n", "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_cvar_rescue)
	testing.expect_value(t, picked_cvar_rescue, sha)
	picked_cond_value := pick_sha256_for_host("sha256 x86_64_linux: \"" + sha + "\", arm64_linux: if true then \"other\" else \"fallback\" end\n", "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_cond_value)
	testing.expect_value(t, picked_cond_value, sha)
	picked_cond_value_guarded := pick_sha256_for_host("sha256 x86_64_linux: \"" + sha + "\", arm64_linux: if true then \"other\" else \"fallback\" end if OS.mac?\n", "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_cond_value_guarded)
	testing.expect_value(t, picked_cond_value_guarded, "")
	picked_loop_do := pick_sha256_for_host("sha256 x86_64_linux: \"" + sha + "\", arm64_linux: while true do break \"other\" end\n", "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_loop_do)
	testing.expect_value(t, picked_loop_do, sha)
	picked_begin_semicolon := pick_sha256_for_host("sha256 x86_64_linux: \"" + sha + "\", arm64_linux: begin; \"other\"; end\n", "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_begin_semicolon)
	testing.expect_value(t, picked_begin_semicolon, sha)
	testing.expect(t, ruby_sha256_no_check("sha256 x86_64_linux: :no_check, arm64_linux: begin; \"other\"; end\n", []string{"x86_64_linux:"}), "semicolons inside begin/end value do not split opt-out statement")
	testing.expect(t, ruby_source_declares_sha256("(nil; sha256(checksum))\n"), "grouped sha256 call remains declared")
	picked_block_kw := pick_sha256_for_host("sha256 x86_64_linux: \"" + sha + "\", arm64_linux: begin; checksum_for x86_64_linux: \"other\"; end\n", "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_block_kw)
	testing.expect_value(t, picked_block_kw, sha)
	ml_begin_src := "sha256 x86_64_linux: \"" + sha + "\", arm64_linux: begin\n  \"other\"\nend\n"
	picked_ml_begin := pick_sha256_for_host(ml_begin_src, "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_ml_begin)
	testing.expect_value(t, picked_ml_begin, sha)
	testing.expect(t, ruby_sha256_no_check("sha256 x86_64_linux: :no_check, arm64_linux: begin\n  \"other\"\nend\n", []string{"x86_64_linux:"}), "multiline begin/end value stays buffered in opt-out check")
	ml_begin_cask := fmt.tprintf("cask \"ml-begin\" do\n  url \"https://example.com/linux.tar.gz\"\n%send\n", ml_begin_src)
	cmb, okmb := parse_ruby_cask(ml_begin_cask, "ml-begin")
	defer destroy_ruby_cask(cmb)
	testing.expect(t, okmb, "multiline begin/end sha256 cask parses")
	if current_cask_host().arch == "x64" {
		testing.expect_value(t, cmb.sha256, sha)
	}
	picked_final_guard := pick_sha256_for_host("sha256 x86_64_linux: \"" + sha + "\" if OS.linux?\n", "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_final_guard)
	if current_cask_host().os == "linux" {
		testing.expect_value(t, picked_final_guard, sha)
	}
	picked_end_neq := pick_sha256_for_host("sha256 x86_64_linux: \"" + sha + "\", arm64_linux: begin 1 end!=nil\n", "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_end_neq)
	testing.expect_value(t, picked_end_neq, sha)
	picked_pred_guard := pick_sha256_for_host("sha256 x86_64_linux: \"" + sha + "\", arm64_linux: ready? if OS.linux?\n", "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_pred_guard)
	if current_cask_host().os == "linux" {
		testing.expect_value(t, picked_pred_guard, sha)
	}
	picked_pred_inactive := pick_sha256_for_host("sha256 x86_64_linux: \"" + sha + "\", arm64_linux: ready? if OS.mac?\n", "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_pred_inactive)
	testing.expect_value(t, picked_pred_inactive, "")
	picked_ternary_if := pick_sha256_for_host("sha256 x86_64_linux: \"" + sha + "\", arm64_linux: cond ? if true then \"a\" else \"b\" end : \"c\"\n", "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_ternary_if)
	testing.expect_value(t, picked_ternary_if, sha)
	picked_merged_optout := pick_sha256_for_host("sha256({\n  x86_64_linux: :no_check,\n  arm64_linux: :no_check\n}.merge(x86_64_linux: \"" + sha + "\"))\n", "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_merged_optout)
	testing.expect_value(t, picked_merged_optout, "")

	// `%Q$#$ # do` closes the percent literal at the second `$` when no
	// global token follows, so `# do` stays a comment and does not hide
	// the cask header.
	pct_dollar_src := "note = %Q$#$ # do\ncask \"real-token\" do\n  version \"1.0.0\"\n  url \"https://example.com/app.tar.gz\"\n  sha256 \"" + sha + "\"\nend\n"
	cpct, okpct := parse_ruby_cask(pct_dollar_src, "fallback")
	defer destroy_ruby_cask(cpct)
	testing.expect(t, okpct, "%Q$#$ comment cask parses")
	testing.expect_value(t, cpct.token, "real-token")
	testing.expect(t, cpct.sha256_declared, "sha256 declared after %Q$#$")
	testing.expect_value(t, cpct.sha256, sha)

	// `%Q$#$-(1) # do` and `%Q-#$-(1) # do` both close before `(` because
	// `$-(` is not shorthand interpolation; `%Q$#$-0` also closes at `$`
	// because shorthand interpolation rejects digit-only option names after `$-`.
	pct_dash_src := "note = %Q$#$-(1) # do\ncask \"dash-token\" do\n  version \"1.0.0\"\n  url \"https://example.com/app.tar.gz\"\n  sha256 \"" + sha + "\"\nend\n"
	cpct_dash, okpct_dash := parse_ruby_cask(pct_dash_src, "fallback")
	defer destroy_ruby_cask(cpct_dash)
	testing.expect(t, okpct_dash, "%Q$#$-(1) comment cask parses")
	testing.expect_value(t, cpct_dash.token, "dash-token")
	testing.expect(t, cpct_dash.sha256_declared, "sha256 declared after %Q$#$-(1)")
	testing.expect_value(t, cpct_dash.sha256, sha)

	pct_hyphen_src := "note = %Q-#$-(1) # do\ncask \"hyphen-token\" do\n  version \"1.0.0\"\n  url \"https://example.com/app.tar.gz\"\n  sha256 \"" + sha + "\"\nend\n"
	cpct_hyphen, okpct_hyphen := parse_ruby_cask(pct_hyphen_src, "fallback")
	defer destroy_ruby_cask(cpct_hyphen)
	testing.expect(t, okpct_hyphen, "%Q-#$-(1) comment cask parses")
	testing.expect_value(t, cpct_hyphen.token, "hyphen-token")
	testing.expect(t, cpct_hyphen.sha256_declared, "sha256 declared after %Q-#$-(1)")
	testing.expect_value(t, cpct_hyphen.sha256, sha)

	pct_dash_zero_cask := "cask \"dash-zero\" do\n  version \"1.0.0\"\n  url \"https://example.com/app.tar.gz\"\n  def helper\n    note = %Q$#$-0\n  end\n  sha256 \"" + sha + "\"\nend\n"
	cpct_dz, okpct_dz := parse_ruby_cask(pct_dash_zero_cask, "dash-zero")
	defer destroy_ruby_cask(cpct_dz)
	testing.expect(t, okpct_dz, "%Q$#$-0 helper cask parses")
	testing.expect(t, cpct_dz.sha256_declared, "sha256 after %Q$#$-0 remains declared")
	testing.expect_value(t, cpct_dz.sha256, sha)

	// Reprocessed `%` after delayed `$` or `-` close sees completed-operand state
	// (modulo operator, not `%q+...+`), keeping trailing `# do` as a comment.
	pct_mod_src := "note = %Q$#$%q+1 # do\ncask \"mod-token\" do\n  version \"1.0.0\"\n  url \"https://example.com/app.tar.gz\"\n  sha256 \"" + sha + "\"\nend\n"
	cpct_mod, okpct_mod := parse_ruby_cask(pct_mod_src, "fallback")
	defer destroy_ruby_cask(cpct_mod)
	testing.expect(t, okpct_mod, "%Q$#$%q+1 comment cask parses")
	testing.expect_value(t, cpct_mod.token, "mod-token")
	testing.expect(t, cpct_mod.sha256_declared, "sha256 declared after %Q$#$%q+1")
	testing.expect_value(t, cpct_mod.sha256, sha)

	pct_dash_mod_src := "note = %Q-#$-%q+1 # do\ncask \"dash-mod-token\" do\n  version \"1.0.0\"\n  url \"https://example.com/app.tar.gz\"\n  sha256 \"" + sha + "\"\nend\n"
	cpct_dm, okpct_dm := parse_ruby_cask(pct_dash_mod_src, "fallback")
	defer destroy_ruby_cask(cpct_dm)
	testing.expect(t, okpct_dm, "%Q-#$-%q+1 comment cask parses")
	testing.expect_value(t, cpct_dm.token, "dash-mod-token")
	testing.expect(t, cpct_dm.sha256_declared, "sha256 declared after %Q-#$-%q+1")
	testing.expect_value(t, cpct_dm.sha256, sha)

	// Reprocessed `%` must not inherit literal_completed_at_byte so a following
	// regexp opener `/a#b/` is recognized and does not drop `; end`.
	pct_mod_re_src := "def helper; note = %Q$#$%/a#b/; end\ncask \"mod-re-token\" do\n  version \"1.0.0\"\n  url \"https://example.com/app.tar.gz\"\n  sha256 \"" + sha + "\"\nend\n"
	cpct_mr, okpct_mr := parse_ruby_cask(pct_mod_re_src, "fallback")
	defer destroy_ruby_cask(cpct_mr)
	testing.expect(t, okpct_mr, "%Q$#$%/a#b/ helper cask parses")
	testing.expect_value(t, cpct_mr.token, "mod-re-token")
	testing.expect(t, cpct_mr.sha256_declared, "sha256 declared after %Q$#$%/a#b/")
	testing.expect_value(t, cpct_mr.sha256, sha)

	pct_dash_mod_re_src := "def helper; note = %Q-#$-%/a#b/; end\ncask \"dash-mod-re-token\" do\n  version \"1.0.0\"\n  url \"https://example.com/app.tar.gz\"\n  sha256 \"" + sha + "\"\nend\n"
	cpct_dmr, okpct_dmr := parse_ruby_cask(pct_dash_mod_re_src, "fallback")
	defer destroy_ruby_cask(cpct_dmr)
	testing.expect(t, okpct_dmr, "%Q-#$-%/a#b/ helper cask parses")
	testing.expect_value(t, cpct_dmr.token, "dash-mod-re-token")
	testing.expect(t, cpct_dmr.sha256_declared, "sha256 declared after %Q-#$-%/a#b/")
	testing.expect_value(t, cpct_dmr.sha256, sha)

	// Brace-free keyed opt-outs must still honor postfix guards and reject
	// duplicate selected keys so later digests or inactive guards cannot bypass verification.
	testing.expect(t, !ruby_sha256_no_check("sha256 x86_64_linux: :no_check, intel: :no_check if OS.mac?\n", []string{"x86_64_linux:"}), "inactive postfix guard rejects brace-free keyed opt-out")
	testing.expect(t, ruby_sha256_no_check("sha256 x86_64_linux: :no_check, intel: :no_check if OS.linux?\n", []string{"x86_64_linux:"}), "active postfix guard keeps brace-free keyed opt-out")
	testing.expect(t, !ruby_sha256_no_check("sha256 x86_64_linux: :no_check, x86_64_linux: \"" + sha + "\", intel: :no_check\n", []string{"x86_64_linux:"}), "duplicate selected key rejects opt-out")
	picked_dup_key := pick_sha256_for_host("sha256 x86_64_linux: :no_check, x86_64_linux: \"" + sha + "\", intel: :no_check\n", "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_dup_key)
	testing.expect_value(t, picked_dup_key, "")
	picked_dup_digests := pick_sha256_for_host("sha256 x86_64_linux: \"" + sha + "\", x86_64_linux: \"other\"\n", "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_dup_digests)
	testing.expect_value(t, picked_dup_digests, "")
	picked_nested_computed := pick_sha256_for_host("sha256({ x86_64_linux: { x86_64_linux: \"" + sha + "\" }.fetch(:x86_64_linux).reverse })\n", "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_nested_computed)
	testing.expect_value(t, picked_nested_computed, "")
	picked_other_nested := pick_sha256_for_host("sha256({ arm64_linux: { x86_64_linux: \"other\" }, x86_64_linux: \"" + sha + "\" })\n", "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_other_nested)
	testing.expect_value(t, picked_other_nested, sha)
	picked_bracefree_nested := pick_sha256_for_host("sha256 arm64_linux: { metadata: \"other\" }, x86_64_linux: \"" + sha + "\"\n", "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_bracefree_nested)
	testing.expect_value(t, picked_bracefree_nested, sha)
	picked_nested_call := pick_sha256_for_host("sha256 arm64_linux: checksum_for(x86_64_linux: pending), x86_64_linux: \"" + sha + "\"\n", "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_nested_call)
	testing.expect_value(t, picked_nested_call, sha)
	picked_nested_array := pick_sha256_for_host("sha256 arm64_linux: [x86_64_linux: pending], x86_64_linux: \"" + sha + "\"\n", "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_nested_array)
	testing.expect_value(t, picked_nested_array, sha)
	testing.expect(t, ruby_sha256_no_check("sha256 x86_64_linux: :no_check, arm64_linux: { x86_64_linux: \"other\" }\n", []string{"x86_64_linux:"}), "nested duplicate key does not override outer opt-out")
	testing.expect(t, ruby_sha256_no_check("sha256 x86_64_linux: :no_check, arm64_linux: checksum_for(x86_64_linux: other)\n", []string{"x86_64_linux:"}), "nested call keyword does not override outer opt-out")
	testing.expect(t, ruby_sha256_no_check("sha256({ x86_64_linux: :no_check, arm64_linux: { x86_64_linux: \"other\" } })\n", []string{"x86_64_linux:"}), "nested duplicate key in explicit hash does not override outer opt-out")
	testing.expect(t, ruby_sha256_no_check("sha256({ x86_64_linux: :no_check },)\n", []string{"x86_64_linux:"}), "trailing comma after braced opt-out accepted")
	testing.expect(t, ruby_sha256_no_check("sha256(({ x86_64_linux: :no_check }))\n", []string{"x86_64_linux:"}), "double-parenthesized keyed opt-out accepted")
	testing.expect(t, ruby_sha256_no_check("sha256 x86_64_linux: :no_check, arm64_linux: false ? @x86_64_linux: \"other\"\n", []string{"x86_64_linux:"}), "ternary ivar reference not mistaken for duplicate key opt-out")
	picked_ternary_ivar := pick_sha256_for_host("sha256 x86_64_linux: \"" + sha + "\", arm64_linux: false ? @x86_64_linux: \"other\"\n", "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_ternary_ivar)
	testing.expect_value(t, picked_ternary_ivar, sha)
	nested_paren_begin := "sha256 x86_64_linux: \"" + sha + "\", arm64_linux: begin\n  checksum_for(begin\n    \"other\"\n  end)\nend\n"
	picked_npb := pick_sha256_for_host(nested_paren_begin, "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_npb)
	testing.expect_value(t, picked_npb, sha)
	npb_cask := fmt.tprintf("cask \"npb\" do\n  url \"https://example.com/linux.tar.gz\"\n%send\n", nested_paren_begin)
	cnpb, oknpb := parse_ruby_cask(npb_cask, "npb")
	defer destroy_ruby_cask(cnpb)
	testing.expect(t, oknpb, "nested paren begin/end sha256 cask parses")
	if current_cask_host().arch == "x64" {
		testing.expect_value(t, cnpb.sha256, sha)
	}
	picked_nested_then := pick_sha256_for_host("sha256 x86_64_linux: \"" + sha + "\", arm64_linux: if true then if false then \"a\" end if OS.mac?; \"arm\" end\n", "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_nested_then)
	testing.expect_value(t, picked_nested_then, sha)
	cont_close_cask := "cask \"cont-close\" do\n" +
		"  on_linux do\n" +
		"    url \"https://example.com/linux.tar.gz\"\n" +
		"    sha256 x86_64_linux: \"" + sha + "\", arm64_linux: [\n" +
		"      \"arm-digest\"\n" +
		"    ].first; end\n" +
		"  on_macos do\n" +
		"    url \"https://example.com/mac.zip\"\n" +
		"  end\n" +
		"end\n"
	ccc, okcc := parse_ruby_cask(cont_close_cask, "cont-close")
	defer destroy_ruby_cask(ccc)
	testing.expect(t, okcc, "continuation closing delimiter + ; end parses")
	testing.expect_value(t, ccc.url, "https://example.com/linux.tar.gz")
	if current_cask_host().arch == "x64" {
		testing.expect_value(t, ccc.sha256, sha)
	}
	testing.expect(t, !ruby_sha256_no_check("sha256({ x86_64_linux: :no_check },) if OS.mac?\n", []string{"x86_64_linux:"}), "inactive guard after trailing comma rejected")

	// Whole-line percent and regexp scanners must consume shorthand interpolation
	// (`#$!`, `#$/`) before treating the punctuation byte as a closing delimiter.
	shorthand_punct_cask := "cask \"shorthand-punct\" do\n" +
		"  version \"1.0.0\"\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  def helper\n" +
		"    note = %Q!#$!#text!\n" +
		"    pattern = /#$/#x/\n" +
		"  end\n" +
		"  sha256 \"" + sha + "\"\n" +
		"end\n"
	csp, oksp := parse_ruby_cask(shorthand_punct_cask, "shorthand-punct")
	defer destroy_ruby_cask(csp)
	testing.expect(t, oksp, "shorthand punct percent/regexp helper cask parses")
	testing.expect(t, csp.sha256_declared, "sha256 after #$! and #$/ remains declared")
	testing.expect_value(t, csp.sha256, sha)

	// Whole-line quote, comment, and continuation scanners must agree on
	// #$" followed by '#' so the digest after it is not swallowed.
	quote_hash_cask := "cask \"quote-hash\" do\n" +
		"  version \"1.0.0\"\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  binary \"app\"\n" +
		"  note = \"#$\"#\"\n" +
		"  sha256 \"" + sha + "\"\n" +
		"end\n"
	cqh, okqh := parse_ruby_cask(quote_hash_cask, "quote-hash")
	defer destroy_ruby_cask(cqh)
	testing.expect(t, okqh, "quote-hash cask parses")
	testing.expect(t, cqh.sha256_declared, "sha256 after #$\"# stays declared")
	testing.expect_value(t, cqh.sha256, sha)

	// Shorthand @/@@ variables stop before ! and ? delimiters.
	shorthand_delim_cask := "cask \"shorthand-delim\" do\n" +
		"  version \"1.0.0\"\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  def helper\n" +
		"    %Q!#@name!\n" +
		"    %Q? #@@cls?\n" +
		"    \"#{'/'}#{\"/\"}\"\n" +
		"  end\n" +
		"  sha256 \"" + sha + "\"\n" +
		"end\n"
	csd, oksd := parse_ruby_cask(shorthand_delim_cask, "shorthand-delim")
	defer destroy_ruby_cask(csd)
	testing.expect(t, oksd, "shorthand !/? delimiter helper cask parses")
	testing.expect(t, csd.sha256_declared, "sha256 after !/? shorthand vars remains declared")
	testing.expect_value(t, csd.sha256, sha)

	// Braced interpolation remains active inside regexp character classes.
	regexp_class_interp_cask := "cask \"regexp-class-interp\" do\n" +
		"  version \"1.0.0\"\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  def helper\n" +
		"    pattern = /[#{\"]/\" ; \"a\"}\n" +
		"]/\n" +
		"  end\n" +
		"  sha256 \"" + sha + "\"\n" +
		"end\n"
	crci, okrci := parse_ruby_cask(regexp_class_interp_cask, "regexp-class-interp")
	defer destroy_ruby_cask(crci)
	testing.expect(t, okrci, "regexp class interp helper cask parses")
	testing.expect(t, crci.sha256_declared, "sha256 after regexp class interp helper remains declared")
	testing.expect_value(t, crci.sha256, sha)

	// Valid Ruby whitespace (\f, \v, \r) separates sha256 from its args.
	ws_optout := "sha256\f:no_check\n"
	testing.expect(t, ruby_sha256_no_check(ws_optout, nil), "form-feed sha256 :no_check recognized")
	ws_host := "sha256\vx86_64_linux:\r\"" + sha + "\", intel: :no_check\n"
	picked_ws := pick_sha256_for_host(ws_host, "intel", "linux", Cask_Host{arch = "x64", os = "linux"})
	defer delete(picked_ws)
	testing.expect_value(t, picked_ws, sha)

	// Directive-like lines inside a multiline quoted string
	// are caveats text, not binary/artifact directives.
	quoted_directives := "cask \"quoted-directives-app\" do\n" +
		"  version \"1.0.0\"\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  binary \"app\"\n" +
		"  caveats '\n" +
		"binary \"documentation-only\"\n" +
		"artifact \"documentation-only.desktop\"\n" +
		"'\n" +
		"end\n"
	cd, okd := parse_ruby_cask(quoted_directives, "quoted-directives-app")
	defer destroy_ruby_cask(cd)
	testing.expect(t, okd, "quoted directives cask parses")
	testing.expect_value(t, len(cd.binaries), 1)
	if len(cd.binaries) == 1 {
		testing.expect_value(t, cd.binaries[0], "app")
	}
	testing.expect_value(t, len(cd.artifact_sources), 0)

	// A sha256 mention after a semicolon inside a caveats
	// string or a comment is not a declaration: masking must
	// precede statement splitting, or the empty checksum is
	// rejected as declared-but-unresolved.
	false_decl := "cask \"false-decl-app\" do\n" +
		"  version \"1.0.0\"\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  caveats \"For integrity; sha256 is optional\"\n" +
		"  # Instructions; sha256 optional\n" +
		"end\n"
	cf, okf := parse_ruby_cask(false_decl, "false-decl-app")
	defer destroy_ruby_cask(cf)
	testing.expect(t, okf, "false declaration cask parses")
	testing.expect(t, !cf.sha256_declared, "string/comment sha256 mention not declared")
	testing.expect_value(t, cf.sha256, "")

	// A local bound inside an interpolation, then used before
	// a letter-form % on the same line inside a helper: the
	// masked-prefix lookup must keep the binding, or %q opens
	// an unterminated literal hiding the helper's end and the
	// checksum after it.
	helper_interp := "cask \"helper-interp-app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  binary \"app\"\n" +
		"  def helper(q = 2)\n" +
		"    note = \"#{total = 10}\"; unused = total %q+1; end\n" +
		"  sha256 \"" + sha + "\"\n" +
		"end\n"
	ch, okh := parse_ruby_cask(helper_interp, "helper-interp-app")
	defer destroy_ruby_cask(ch)
	testing.expect(t, okh, "helper interpolation cask parses")
	testing.expect_value(t, ch.sha256, sha)
	testing.expect(t, ch.sha256_declared, "helper interpolation sha256 declared")
}

@(test)
test_quote_adjacent_do_opens_block :: proc(t: ^testing.T) {
	// `cask "app"do` is valid Ruby: masking the token leaves a `0`
	// placeholder glued to `do`, which must still read as the
	// block opener in both do scanners.
	fixture := "cask \"adjacent-app\"do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  sha256 \"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee\"\n" +
		"end\n"
	c, ok := parse_ruby_cask(fixture, "adjacent-app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "quote-adjacent do cask parses")
	testing.expect_value(t, c.url, "https://example.com/app.tar.gz")
	testing.expect_value(t, c.sha256, "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee")

	masked := strip_quoted_literals(`cask "app"do`)
	testing.expect(t, ruby_has_do_token(masked), "masked quote-adjacent do recognized")
	count, _ := ruby_do_token_counts(masked)
	testing.expect_value(t, count, 1)
	// Longer identifiers merely containing the letters, and a
	// digit glued to an identifier, are not `do` tokens.
	testing.expect(t, !ruby_has_do_token("undo"), "undo is not do")
	testing.expect(t, !ruby_has_do_token("foo0do"), "foo0do is not do")
	count, _ = ruby_do_token_counts("dodo")
	testing.expect_value(t, count, 0)
}

@(test)
test_spaced_local_shovel_is_not_heredoc :: proc(t: ^testing.T) {
	// `args` is a local, so `args << "--flag"` appends a string:
	// queuing --flag as a heredoc terminator skipped the sha256.
	fixture := `cask "shovel-app" do
  version "1.0.0"
  url "https://example.com/app.tar.gz"
  args = []
  args << "--flag"
  args <<EOS
  sha256 "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"
  caveats <<EOS
    sha256 "0000000000000000000000000000000000000000000000000000000000000000"
  EOS
end
`
	c, ok := parse_ruby_cask(fixture, "shovel-app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "local shovel cask parses")
	testing.expect_value(t, c.sha256, "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff")

	// Both heredoc consumers make the same distinction, including
	// an assignment earlier on the same line, while the method
	// command heredoc stays a heredoc.
	_, _, shovel_ok := find_heredoc_terminator(`args = []; args << "--flag"`)
	testing.expect(t, !shovel_ok, "same-line local shovel is not a heredoc")
	term, _, heredoc_ok := find_heredoc_terminator("caveats <<EOS")
	testing.expect(t, heredoc_ok && term == "EOS", "caveats heredoc still detected")
}

@(test)
test_local_scope_assignment_forms :: proc(t: ^testing.T) {
	// Multiple assignment, block parameters, and def parameters
	// all bind locals; a block local does not leak past its block,
	// so the caveats literal after it stays a literal.
	fixture := "cask \"forms-app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  (q, total) = [2, 10]\n" +
		"  unused = total %q+1\n" +
		"  [1].each do |args|\n" +
		"    args << \"--flag\"\n" +
		"  end\n" +
		"  sha256 \"1111111111111111111111111111111111111111111111111111111111111111\"\n" +
		"  caveats %q{\n" +
		"    sha256 \"2222222222222222222222222222222222222222222222222222222222222222\"\n" +
		"  }\n" +
		"end\n"
	c, ok := parse_ruby_cask(fixture, "forms-app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "assignment-forms cask parses")
	testing.expect_value(t, c.sha256, "1111111111111111111111111111111111111111111111111111111111111111")

	// A second parenthesized cask does not overwrite the first
	// (selected) one, a top-level variable still interpolates
	// into its url, and a local shovel in preflight does not
	// swallow the heredoc write after it.
	multi := "base = \"https://example.com\"\n" +
		"cask(\n" +
		"  \"picked-app\"\n" +
		") do\n" +
		"  url \"#{base}/picked.tar.gz\"\n" +
		"  preflight do\n" +
		"    args = []\n" +
		"    args << \"--flag\"\n" +
		"    write_file \"#{staged_path}/picked.txt\", <<~EOS\n" +
		"      picked\n" +
		"    EOS\n" +
		"  end\n" +
		"end\n" +
		"cask(\n" +
		"  \"other-app\"\n" +
		") do\n" +
		"  url \"https://evil.example.com/other.tar.gz\"\n" +
		"end\n"
	c2, ok2 := parse_ruby_cask(multi, "picked-app")
	defer destroy_ruby_cask(c2)
	testing.expect(t, ok2, "picked parenthesized cask parses")
	testing.expect_value(t, c2.token, "picked-app")
	testing.expect_value(t, c2.url, "https://example.com/picked.tar.gz")
	testing.expect_value(t, len(c2.preflight_files), 1)
	if len(c2.preflight_files) == 1 {
		testing.expect_value(t, c2.preflight_files[0].path, "picked.txt")
		testing.expect_value(t, c2.preflight_files[0].content, "picked\n")
	}
}

@(test)
test_ruby_method_name_keywords_and_interp_comments :: proc(t: ^testing.T) {
	sha := "2222222222222222222222222222222222222222222222222222222222222222"
	// A keyword used as a method name opens/closes nothing:
	// `def do` is one scope (its single end balances), `def do()`
	// the parenthesized control, and alias/undef names named
	// end/do neither close nor open a block. Each helper sits
	// between url and sha256, so a miscount drops the sha256.
	helpers := []string{
		"  def do\n    1\n  end\n",
		"  def do()\n    1\n  end\n",
		"  def self.do\n    1\n  end\n",
		"  def helper\n    alias end to_s\n  end\n",
		"  def helper\n    alias do to_s\n  end\n",
		"  def helper\n    undef end, begin\n  end\n",
		// A comment inside interpolation: the } and " in it
		// close nothing, and `; begin` after them is comment
		// text, not a block opener.
		"  def helper\n    note = \"#{1 # }\"; begin\n}\"\n  end\n",
	}
	for helper in helpers {
		fixture := strings.concatenate([]string{
			"cask \"app\" do\n",
			"  url \"https://example.com/app.tar.gz\"\n",
			helper,
			"  sha256 \"",
			sha,
			"\"\nend\n",
		}, context.temp_allocator)
		c, ok := parse_ruby_cask(fixture, "app")
		testing.expect(t, ok, "keyword-method-name helper cask parses")
		testing.expect_value(t, c.sha256, sha)
		destroy_ruby_cask(c)
	}
	testing.expect_value(t, ruby_block_depth_delta("def do"), 1)
	testing.expect_value(t, ruby_block_depth_delta("def do()"), 1)
	testing.expect_value(t, ruby_block_depth_delta("private def do"), 1)
	testing.expect_value(t, ruby_block_depth_delta("alias end to_s"), 0)
	testing.expect_value(t, ruby_block_depth_delta("undef end, begin"), 0)
	// Genuine blocks after the method name still count.
	testing.expect_value(t, ruby_block_depth_delta("def foo(x = items.each do"), 2)
	testing.expect_value(t, ruby_block_depth_delta("items.each do"), 1)
	testing.expect_value(t, ruby_end_closer_count("end"), 1)
	testing.expect_value(t, ruby_end_closer_count("alias end end"), 0)
	// The comment scanners agree the '#' inside interpolation
	// starts the comment.
	testing.expect_value(t, find_unquoted_comment_index("note = \"#{1 # }\"; begin"), 12)
}

@(test)
test_ruby_percent_literal_prefix_scan_not_exponential :: proc(t: ^testing.T) {
	// Repeated method-command percent literals after an
	// assignment: each operand check used to remask the whole
	// prefix, whose earlier percent literals each remasked
	// theirs (2^32 prefix masks at 32 expressions). The masked
	// prefix is now judged in hand, so this parses promptly
	// and the sha256 after the helper survives. The local
	// modulo reading is preserved: total is a local, so
	// `total %q+1` is modulo by q, not a percent literal.
	sha := "3333333333333333333333333333333333333333333333333333333333333333"
	builder := strings.builder_make(context.temp_allocator)
	strings.write_string(&builder, "cask \"app\" do\n  url \"https://example.com/app.tar.gz\"\n  def helper\n    values = [")
	for i in 0 ..< 32 {
		if i > 0 {
			strings.write_string(&builder, ", ")
		}
		strings.write_string(&builder, "(note %q{x})")
	}
	strings.write_string(&builder, "]\n    total = 10\n    unused = total %q+1\n  end\n  sha256 \"")
	strings.write_string(&builder, sha)
	strings.write_string(&builder, "\"\nend\n")
	c, ok := parse_ruby_cask(strings.to_string(builder), "app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "repeated percent-literal helper cask parses")
	testing.expect_value(t, c.sha256, sha)
	testing.expect(t, strings.contains(strip_quoted_literals("total = 10; unused = total %q+1"), "%q+1"), "local modulo stays visible")
	testing.expect(t, !strings.contains(strip_quoted_literals("values = [(note %q{x}), (note %q{y})]"), "%q"), "method-command percent literals masked")
}

@(test)
test_ruby_regexp_literal_prefix_scan_not_exponential :: proc(t: ^testing.T) {
	// Regexp counterpart of the percent-literal case above:
	// repeated method-command regexps after an assignment, each
	// operand check remasking the whole prefix, whose earlier
	// regexps each remasked theirs (2^32 prefix masks at 32
	// expressions). Both strip_quoted_literals and the comment
	// scanner now judge the operand from the masked prefix in
	// hand, so this parses promptly and the sha256 after the
	// helper survives. The local division reading is preserved:
	// total is a local, so `total /x/` is division by x, not a
	// regexp literal.
	sha := "4444444444444444444444444444444444444444444444444444444444444444"
	builder := strings.builder_make(context.temp_allocator)
	strings.write_string(&builder, "cask \"app\" do\n  url \"https://example.com/app.tar.gz\"\n  def helper\n    values = [")
	for i in 0 ..< 32 {
		if i > 0 {
			strings.write_string(&builder, ", ")
		}
		strings.write_string(&builder, "(note /x/)")
	}
	strings.write_string(&builder, "]\n    total = 10\n    unused = total /x/\n  end\n  sha256 \"")
	strings.write_string(&builder, sha)
	strings.write_string(&builder, "\"\nend\n")
	c, ok := parse_ruby_cask(strings.to_string(builder), "app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "repeated regexp-literal helper cask parses")
	testing.expect_value(t, c.sha256, sha)
	testing.expect(t, strings.contains(strip_quoted_literals("total = 10; unused = total /x/"), "/x/"), "local division stays visible")
	testing.expect(t, !strings.contains(strip_quoted_literals("values = [(note /x/), (note /y/)]"), "/x/"), "method-command regexp literals masked")
	// The comment scanner takes the same masked-prefix route.
	line_builder := strings.builder_make(context.temp_allocator)
	strings.write_string(&line_builder, "values = [")
	for i in 0 ..< 32 {
		if i > 0 {
			strings.write_string(&line_builder, ", ")
		}
		strings.write_string(&line_builder, "(note /x/)")
	}
	strings.write_string(&line_builder, "] # comment")
	line := strings.to_string(line_builder)
	testing.expect_value(t, find_unquoted_comment_index(line), len(line) - len("# comment"))
}

@(test)
test_parse_ruby_cask_outer_local_bindings :: proc(t: ^testing.T) {
	// Outer locals are in scope inside the cask block: `total %q+1`
	// is modulo by q, not an unterminated percent literal that
	// swallows the checksum. Filtering the cask source must carry
	// the outer bindings into later scans without letting an
	// outside-cask directive supply fields.
	fixture := `total = 10
q = 2
sha256 "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
cask "app" do
  url "https://example.com/app.tar.gz"
  binary "app"
  unused = total %q+1
  sha256 "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
end
`
	c, ok := parse_ruby_cask(fixture, "app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "outer-local cask parses")
	testing.expect_value(t, c.sha256, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
}

@(test)
test_parse_ruby_cask_continued_postfix_in_helper :: proc(t: ^testing.T) {
	// A backslash-continued postfix conditional inside a helper is
	// one logical statement: `if true` must not open a scope whose
	// unmatched depth swallows the checksum after the helper.
	fixture := "cask \"app\" do\n  url \"https://example.com/app.tar.gz\"\n  binary \"app\"\n  def helper\n    value = \"x\" \\\n      if true\n  end\n  sha256 \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"\nend\n"
	c, ok := parse_ruby_cask(fixture, "app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "continued-postfix cask parses")
	testing.expect_value(t, c.sha256, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
}

@(test)
test_parse_ruby_cask_os_guard_header :: proc(t: ^testing.T) {
	// A cask declared inside a top-level OS conditional executes
	// when the file loads on the matching OS: its token and
	// download fields count, where the depth check alone ignored
	// the header and validation rejected the file outright.
	guards := []string{
		"if OS.linux?",
		"unless OS.mac?",
		"if OS.linux? && RUBY_PLATFORM.include?(\"linux\")",
	}
	for guard in guards {
		fixture := strings.concatenate([]string{
			guard,
			"\n  cask \"app\" do\n    url \"https://example.com/app.tar.gz\"\n    binary \"app\"\n    sha256 \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"\n  end\nend\n",
		}, context.temp_allocator)
		c, ok := parse_ruby_cask(fixture, "app")
		testing.expect(t, ok, "OS-guarded cask parses")
		testing.expect_value(t, c.token, "app")
		testing.expect_value(t, c.url, "https://example.com/app.tar.gz")
		testing.expect_value(t, c.sha256, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
		testing.expect_value(t, len(c.binaries), 1)
		destroy_ruby_cask(c)
	}

	// The same guard inside a helper declares nothing at load
	// time: the header is still rejected, so a root-level helper
	// cannot shadow the real cask.
	helper := "def helper\n" +
		"  if OS.linux?\n" +
		"    cask \"app\" do\n" +
		"      url \"https://example.com/app.tar.gz\"\n" +
		"    end\n" +
		"  end\n" +
		"end\n"
	_, found := top_level_cask_token(helper)
	testing.expect(t, !found, "OS-guarded header inside a helper does not count")

	// A generic top-level conditional is not an OS guard: only a
	// condition referencing OS re-admits the header.
	generic := "if RUBY_PLATFORM.include?(\"linux\")\n" +
		"  cask \"app\" do\n" +
		"    url \"https://example.com/app.tar.gz\"\n" +
		"  end\n" +
		"end\n"
	_, found = top_level_cask_token(generic)
	testing.expect(t, !found, "header inside a generic conditional does not count")

	// Guard and header inside literal text are string content,
	// not a declaration.
	literal := "EXAMPLE = '\n" +
		"if OS.linux?\n" +
		"  cask \"app\" do\n" +
		"    url \"https://example.com/app.tar.gz\"\n" +
		"  end\n" +
		"end\n" +
		"'\n"
	_, found = top_level_cask_token(literal)
	testing.expect(t, !found, "OS-guarded header inside a literal does not count")

	// Host-inactive branches are skipped for the host-active
	// declaration, including else/elsif transitions.
	sha :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	branch_fixtures := []string{
		"if OS.mac?\n  cask \"app\" do\n    url \"https://example.com/mac.zip\"\n  end\nend\n" +
		"if OS.linux?\n  cask \"app\" do\n    url \"https://example.com/linux.tar.gz\"\n    sha256 \"" + sha + "\"\n  end\nend\n",
		"if OS.mac?\n  cask \"app\" do\n    url \"https://example.com/mac.zip\"\n  end\nelse\n" +
		"  cask \"app\" do\n    url \"https://example.com/linux.tar.gz\"\n    sha256 \"" + sha + "\"\n  end\nend\n",
		"if OS.mac?\n  cask \"app\" do\n    url \"https://example.com/mac.zip\"\n  end\nelsif OS.linux?\n" +
		"  cask \"app\" do\n    url \"https://example.com/linux.tar.gz\"\n    sha256 \"" + sha + "\"\n  end\nend\n",
		"if OS.linux?\n  cask \"app\" do\n    url \"https://example.com/linux.tar.gz\"\n    sha256 \"" + sha + "\"\n  end\nelse\n" +
		"  cask \"app\" do\n    url \"https://example.com/mac.zip\"\n  end\nend\n",
		"unless OS.linux?\n  cask \"app\" do\n    url \"https://example.com/mac.zip\"\n  end\nelse\n" +
		"  cask \"app\" do\n    url \"https://example.com/linux.tar.gz\"\n    sha256 \"" + sha + "\"\n  end\nend\n",
	}
	for fixture in branch_fixtures {
		c, ok := parse_ruby_cask(fixture, "app")
		testing.expect(t, ok, "host-active branch cask parses")
		testing.expect_value(t, c.url, "https://example.com/linux.tar.gz")
		testing.expect_value(t, c.sha256, sha)
		destroy_ruby_cask(c)
	}
}

@(test)
test_parse_ruby_cask_heredoc_end_delimiter :: proc(t: ^testing.T) {
	// `caveats <<end`: the delimiter is not a block closer, so
	// the selected source extends through the checksum.
	sha :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	fixture := "cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  binary \"app\"\n" +
		"  caveats <<end\nnotes\nend\n" +
		"  sha256 \"" + sha + "\"\nend\n"
	c, ok := parse_ruby_cask(fixture, "app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "heredoc-end cask parses")
	testing.expect_value(t, c.sha256, sha)
}

@(test)
test_parse_ruby_cask_nested_do_local_frames :: proc(t: ^testing.T) {
	// Same-line nested do blocks: the inner parameter expires
	// at the inner end, so `caveats %q{` after it is a percent
	// literal, not modulo, and the checksum survives.
	sha :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	fixture := "cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  binary \"app\"\n" +
		"  def helper\n" +
		"    [1].each do |outer| [1].each do |caveats|\n" +
		"    end\n" +
		"    caveats %q{\n=begin\n    }\n" +
		"    end\n" +
		"  end\n" +
		"  sha256 \"" + sha + "\"\nend\n"
	c, ok := parse_ruby_cask(fixture, "app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "nested-do helper cask parses")
	testing.expect_value(t, c.sha256, sha)
}

@(test)
test_parse_ruby_cask_rescue_binding_forms :: proc(t: ^testing.T) {
	// `rescue StandardError => total` binds total just as
	// `rescue => total` does: without the binding, `total %q+1`
	// in the rescue body read as an unterminated percent literal
	// that swallowed the helper's terminators and the sha256
	// after it, leaving an empty checksum.
	sha :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	rescues := []string{
		"rescue => total",
		"rescue StandardError => total",
		"rescue Foo, Bar::Baz => total",
	}
	for rescue in rescues {
		fixture := strings.concatenate([]string{
			"cask \"app\" do\n  url \"https://example.com/app.tar.gz\"\n  def helper(q = 2)\n    begin\n      nil\n    ",
			rescue,
			"\n      unused = total %q+1\n    end\n  end\n  sha256 \"",
			sha,
			"\"\nend\n",
		}, context.temp_allocator)
		c, ok := parse_ruby_cask(fixture, "app")
		testing.expect(t, ok, "rescue-binding helper cask parses")
		testing.expect_value(t, c.sha256, sha)
		destroy_ruby_cask(c)
	}

	// A modifier rescue's hash argument is not a binding: the
	// `(` after `bar` is not exception-class syntax, so `v`
	// stays unbound (only the assignment to x binds).
	set: Ruby_Local_Set
	ruby_local_set_seed(&set, nil)
	_ = ruby_scan_local_assignments("x = foo rescue bar(k => v)", &set)
	testing.expect(t, ruby_local_set_contains(&set, "x"), "assignment binds x")
	testing.expect(t, !ruby_local_set_contains(&set, "v"), "hash value in modifier rescue does not bind")
}

@(test)
test_ruby_cask_global_variable_tokens :: proc(t: ^testing.T) {
	sha :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

	// Complete global tokens: punctuation specials and
	// back-references, nth-references, $-x options, $name.
	globals := []string {
		`$/`, `$"`, `$'`, "$`", `$$`, `$?`, `$!`, `$@`, `$~`,
		`$&`, `$+`, `$=`, `$<`, `$>`, `$.`, `$,`, `$;`, `$:`,
		`$\`, `$0`, `$_`, `$*`, `$1`, `$9`, `$12`, `$-v`,
		`$-W`, `$-0`, `$LOAD_PATH`, `$DEBUG`,
	}
	for token in globals {
		testing.expect_value(t, ruby_global_var_end(token, 0), len(token))
		testing.expect_value(
			t,
			ruby_global_var_end(strings.concatenate([]string{token, " / 2"}, context.temp_allocator), 0),
			len(token),
		)
	}
	// A '$' starting no global keeps the next byte's meaning.
	non_global_samples := []string{"$", "$%", "$#", "$-", "$- ", "$ /re/"}
	for sample in non_global_samples {
		testing.expect_value(t, ruby_global_var_end(sample, 0), -1)
	}

	// The reported fixture: `separator = $/` inside a helper
	// opened multiline regexp state that swallowed the
	// helper's `end` and the sha256 after it. Every
	// punctuation global in that position must leave the
	// checksum intact.
	for token in globals {
		fixture := strings.concatenate([]string{
			"cask \"app\" do\n",
			"  url \"https://example.com/app.tar.gz\"\n",
			"  binary \"app\"\n",
			"  def helper\n",
			"    separator = ", token, "\n",
			"  end\n",
			"  sha256 \"", sha, "\"\n",
			"end\n",
		}, context.temp_allocator)
		c, ok := parse_ruby_cask(fixture, "app")
		testing.expect(t, ok, "global-variable helper cask parses")
		testing.expect_value(t, c.sha256, sha)
		destroy_ruby_cask(c)
	}

	// Masking: the token becomes the operand placeholder, so
	// no second byte survives as an opener and a following
	// operator keeps its meaning (division, ternary braces).
	testing.expect(t, !strings.contains(strip_quoted_literals(`separator = $/`), "/"), "global slash masked")
	testing.expect(t, strings.contains(strip_quoted_literals(`quotient = $1 / 2; end`), "/ 2; end"), "division after global stays visible")
	testing.expect(t, strings.contains(strip_quoted_literals(`x = $? ? {a: 1} : {}`), "{"), "ternary braces after global preserved")
	testing.expect(t, !strings.contains(strip_quoted_literals(`check = $<<EOS`), "<<"), "global $< is not a heredoc shift")

	// Controls: a genuine regexp still scans as a regexp
	// (its '#' is content), including after a ternary '?',
	// and a global inside interpolation opens nothing.
	testing.expect_value(t, find_unquoted_comment_index(`pattern = /a#b/ # note`), 16)
	interp_fixture := "cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  binary \"app\"\n" +
		"  def helper\n" +
		`    note = "#{$/} #{$"}"` + "\n" +
		"    pattern = cond ? /a#b/ : /c/\n" +
		"  end\n" +
		"  sha256 \"" + sha + "\"\n" +
		"end\n"
	c, ok := parse_ruby_cask(interp_fixture, "app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "global-in-interpolation helper cask parses")
	testing.expect_value(t, c.sha256, sha)

	// The resumable comment scanner agrees with the
	// whole-line scan on globals, interpolation included,
	// and on a '$' that starts no global.
	samples := []string {
		`separator = $/ # comment`,
		`marker = $" # comment`,
		`marker = $' # comment`,
		"marker = $` # comment",
		`marker = $? # comment`,
		`marker = $LOAD_PATH # comment`,
		`marker = $-v # comment`,
		`marker = $1 / 2 # comment`,
		`note = "#{$/}" # comment`,
		`note = "#{$"}" # comment`,
		`note = "#{ $/ / 2 }" # comment`,
		`pattern = /a#b/ # comment`,
		`x = $ # comment`,
	}
	for sample in samples {
		testing.expect_value(t, find_unquoted_comment_index(sample), len(sample) - len("# comment"))
		state: Ruby_Comment_Scan_State
		comment_idx := -1
		for i in 0 ..< len(sample) {
			if ruby_comment_scan_byte(&state, sample[i]) {
				comment_idx = i
				break
			}
		}
		testing.expect_value(t, comment_idx, find_unquoted_comment_index(sample))
	}
}

@(test)
test_ruby_os_condition_boolean_precedence :: proc(t: ^testing.T) {
	// Ruby precedence: `!` > `&&` > `||` > `not` > `and`/`or`
	// (keyword pair at one left-associative level), evaluated
	// for this host (linux true, mac false).
	Case :: struct {
		cond: string,
		want: Ruby_Guard_Branch,
	}
	cases := []Case {
		// Cited: mac? and (linux? || true); not (mac? && false).
		{"OS.mac? and OS.linux? || true", .Inactive},
		{"not OS.mac? && false", .Active},
		// Keyword and/or share one left-associative level:
		// (mac? or linux?) and mac?, not mac? or (linux? and mac?).
		{"OS.mac? or OS.linux? and OS.mac?", .Inactive},
		{"OS.linux? and OS.mac? or OS.linux?", .Active},
		// `not` binds tighter than and/or, looser than ||/&&.
		{"not OS.linux? or OS.linux?", .Active},
		{"not OS.linux? || OS.linux?", .Inactive},
		{"not OS.mac? and OS.linux?", .Active},
		{"OS.linux? and not OS.mac? && false", .Active}, // linux? and not (mac? && false)
		// Symbolic: && tighter than ||, ! tightest.
		{"OS.linux? || OS.mac? && OS.mac?", .Active},
		{"OS.mac? && OS.linux? || OS.linux?", .Active},
		{"!OS.mac? && OS.linux?", .Active},
		{"!OS.linux? || OS.linux?", .Active},
		// Parentheses override every level.
		{"(OS.mac? and OS.linux?) || true", .Active},
		{"not (OS.mac? && false)", .Active},
		// Three-valued: unknown atoms still degrade, but a
		// provable verdict under correct grouping survives.
		{"OS.mac? and RUBY_PLATFORM || true", .Inactive},
		{"not RUBY_PLATFORM && false", .Active},
		{"OS.linux? and RUBY_PLATFORM", .Unknown},
		{"OS.mac? || RUBY_PLATFORM", .Unknown},
	}
	for c in cases {
		testing.expectf(t, ruby_os_condition_branch(c.cond) == c.want, "%s: want %v", c.cond, c.want)
	}

	// Integration: the cited inactive guard must not supply
	// the cask, and the cited active guard must.
	sha :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	inactive_first := "if OS.mac? and OS.linux? || true\n" +
		"  cask \"app\" do\n    url \"https://example.com/mac.zip\"\n  end\nend\n" +
		"if OS.linux?\n  cask \"app\" do\n    url \"https://example.com/linux.tar.gz\"\n" +
		"    sha256 \"" + sha + "\"\n  end\nend\n"
	c1, ok1 := parse_ruby_cask(inactive_first, "app")
	defer destroy_ruby_cask(c1)
	testing.expect(t, ok1, "precedence-inactive branch skipped")
	testing.expect_value(t, c1.url, "https://example.com/linux.tar.gz")
	testing.expect_value(t, c1.sha256, sha)

	active_guard := "if not OS.mac? && false\n" +
		"  cask \"app\" do\n    url \"https://example.com/linux.tar.gz\"\n" +
		"    sha256 \"" + sha + "\"\n  end\nend\n"
	c2, ok2 := parse_ruby_cask(active_guard, "app")
	defer destroy_ruby_cask(c2)
	testing.expect(t, ok2, "precedence-active branch kept")
	testing.expect_value(t, c2.sha256, sha)
}

@(test)
test_ruby_cask_spaced_receiver_regexp_command_and_control_escape :: proc(t: ^testing.T) {
	sha :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	// Helper bodies that must not disturb block depth or the
	// sha256 after the helper: spaced receiver-qualified
	// keyword method names, a regexp as a command argument,
	// and a lowercase control character literal.
	bodies := []string{
		"    result = obj. end\n",
		"    result = obj. do\n",
		"    puts /{/\n",
		"    marker = ?\\c{\n",
		// A receiver-qualified `def` is a method call, not a
		// definition opening a scope past the helper's end.
		"    obj. def value\n",
		"    obj.def value\n",
		// `defined` is not reserved: an assigned local of
		// that name makes the following % modulo.
		"    defined = 10\n    unused = defined %q+1\n",
		// Instance/class variables are completed operands:
		// % is modulo and << is the shovel operator.
		"    unused = @total %q+1\n",
		"    unused = @@total %q+1\n",
		"    @args << \"--flag\"\n",
		"    @@args << \"--flag\"\n",
		// Pattern matching binds captures with no assignment
		// operator, in both case/in and one-line forms.
		"    case 10\n    in total\n    unused = total %q+1\n    end\n",
		"    10 => total\n    unused = total %q+1\n",
		// Assignments inside interpolation bind in the
		// enclosing scope, same line and later lines.
		"    note = \"#{total = 10; total %q+1}\"\n",
		"    note = \"#{total = 10}\"\n    unused = total %q+1\n",
	}
	for body in bodies {
		fixture := strings.concatenate([]string{
			"cask \"app\" do\n",
			"  url \"https://example.com/app.tar.gz\"\n",
			"  binary \"app\"\n",
			"  def helper\n",
			body,
			"  end\n",
			"  sha256 \"", sha, "\"\n",
			"end\n",
		}, context.temp_allocator)
		c, ok := parse_ruby_cask(fixture, "app")
		testing.expect(t, ok, "helper cask parses")
		testing.expect_value(t, c.sha256, sha)
		destroy_ruby_cask(c)
	}
	// Controls: division after an assigned local and after a
	// spaced slash stays division; genuine do/end still count.
	testing.expect_value(t, regexp_literal_end("x = a / b", 6), -1)
	testing.expect(t, regexp_literal_end("puts /{/", 5) > 5, "command-argument regexp recognized")
	testing.expect_value(t, ruby_char_literal_end("marker = ?\\c{", 9), 13)
	testing.expect_value(t, ruby_end_closer_count("result = obj. end"), 0)
	testing.expect_value(t, ruby_end_closer_count("end"), 1)
	count, _ := ruby_do_token_counts("result = obj. do")
	testing.expect_value(t, count, 0)
	count, _ = ruby_do_token_counts("items.each do")
	testing.expect_value(t, count, 1)
	// `private def` still opens a scope; a receiver-qualified
	// def does not.
	testing.expect_value(t, ruby_block_depth_delta("private def inner"), 1)
	testing.expect_value(t, ruby_block_depth_delta("obj. def value"), 0)
	// Pattern captures bind; hash-rocket values do not.
	testing.expect(t, ruby_prefix_has_local("10 => total; unused = ", "total", nil), "one-line pattern binds total")
	testing.expect(t, ruby_prefix_has_local("case 10; in total; unused = ", "total", nil), "case/in binds total")
	testing.expect(t, !ruby_prefix_has_local("foo(k => v); unused = ", "v", nil), "hash-rocket value binds nothing")
	testing.expect(t, !ruby_prefix_has_local("foo k => v; unused = ", "v", nil), "command hash-rocket value binds nothing")
	testing.expect(t, !ruby_prefix_has_local("x = {k => v}; unused = ", "v", nil), "hash literal value binds nothing")
}

@(test)
test_parse_ruby_cask_lambda_param_scope :: proc(t: ^testing.T) {
	// A lambda parameter expires when the lambda closes: kept in
	// the enclosing scope, `caveats %q{` read as modulo and its
	// literal body's =begin swallowed the checksum.
	sha :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	fixture := "cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  def helper\n" +
		"    fn = ->(caveats) { caveats }\n" +
		"    caveats %q{\n=begin\n    }\n" +
		"  end\n" +
		"  sha256 \"" + sha + "\"\nend\n"
	c, ok := parse_ruby_cask(fixture, "app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "lambda-param helper cask parses")
	testing.expect_value(t, c.sha256, sha)

	// An outer binding of the same name survives the lambda.
	set: Ruby_Local_Set
	ruby_local_set_seed(&set, []string{"caveats"})
	_ = ruby_scan_local_assignments("fn = ->(caveats) { caveats }", &set)
	testing.expect(t, ruby_local_set_contains(&set, "caveats"), "outer caveats binding preserved")
}

@(test)
test_parse_ruby_cask_interpolation_bindings :: proc(t: ^testing.T) {
	// Interpolation bodies are scanned whole: a leading hash or
	// a semicolon before the assignment must not lose the
	// binding, or `total %q+1` reads as a percent literal that
	// hides the checksum.
	sha :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	notes := []string{
		`note = "#{ {}.size + (total = 10) }"`,
		`note = "#{ {}; total = 10 }"`,
	}
	for note in notes {
		fixture := strings.concatenate([]string{
			"cask \"app\" do\n",
			"  url \"https://example.com/app.tar.gz\"\n",
			"  def helper(q = 2)\n    ",
			note,
			"\n    unused = total %q+1\n  end\n  sha256 \"",
			sha,
			"\"\nend\n",
		}, context.temp_allocator)
		c, ok := parse_ruby_cask(fixture, "app")
		testing.expect(t, ok, "interpolation-binding helper cask parses")
		testing.expect_value(t, c.sha256, sha)
		destroy_ruby_cask(c)
	}
}

@(test)
test_parse_ruby_cask_backtick_method_name :: proc(t: ^testing.T) {
	// `def `(cmd)` defines the backtick operator method: the
	// method-name backtick opens no command literal, so the
	// helper's end and the checksum stay visible. An actual
	// command literal still masks its content.
	sha :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	fixture := "cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  def `(cmd)\n" +
		"    cmd\n" +
		"  end\n" +
		"  sha256 \"" + sha + "\"\nend\n"
	c, ok := parse_ruby_cask(fixture, "app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "backtick-method cask parses")
	testing.expect_value(t, c.sha256, sha)
	testing.expect(t, ruby_backtick_is_method_name("def `(cmd)", 4), "def backtick is a method name")
	testing.expect(t, !ruby_backtick_is_method_name("x = `ls`", 4), "command literal stays a literal")
}

@(test)
test_parse_ruby_cask_percent_method_name :: proc(t: ^testing.T) {
	// `def %(other)` defines the modulo operator method: the
	// % opens no percent literal, its parameter is recorded,
	// and a later `other %q+1` is modulo by q — not a literal
	// swallowing the checksum. `caveats %(text)` stays a literal.
	sha :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	fixture := "cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  def %(other)\n" +
		"    unused = other %q+1\n" +
		"  end\n" +
		"  sha256 \"" + sha + "\"\nend\n"
	c, ok := parse_ruby_cask(fixture, "app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "percent-method cask parses")
	testing.expect_value(t, c.sha256, sha)
	testing.expect_value(t, percent_literal_end("def %(other)", 4), -1)
	testing.expect_value(t, percent_literal_end("def self.%(other)", 9), -1)
	testing.expect(t, percent_literal_end("caveats %(text)", 8) > 8, "caveats percent literal stays a literal")
}

@(test)
test_parse_ruby_cask_nested_block_depth_with_conditional :: proc(t: ^testing.T) {
	// A conditional between two same-segment block openers
	// consumes a depth level no opener reports: the inner
	// block's parameter must still die at the inner end, or
	// `caveats %q{` reads as modulo, the literal never opens,
	// and its =begin line swallows the checksum. The
	// single-block-after-conditional shape likewise.
	sha :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	fixtures := []string{
		"cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  def helper\n" +
		"    items.each do |outer| if true then items.each do |caveats|\n" +
		"    end\n" +
		"    end\n" +
		"    caveats %q{\n=begin\n}\n" +
		"    end\n" +
		"  end\n" +
		"  sha256 \"" + sha + "\"\nend\n",
		"cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  def helper\n" +
		"    if true then items.each do |caveats|\n" +
		"    end\n" +
		"    caveats %q{\n=begin\n}\n" +
		"    end\n" +
		"  end\n" +
		"  sha256 \"" + sha + "\"\nend\n",
	}
	for fixture in fixtures {
		c, ok := parse_ruby_cask(fixture, "app")
		testing.expect(t, ok, "nested-block cask parses")
		testing.expect_value(t, c.sha256, sha)
		destroy_ruby_cask(c)
	}
}

@(test)
test_parse_ruby_cask_multiline_interpolation_binding :: proc(t: ^testing.T) {
	// A local assigned inside a multiline interpolation binds
	// in the enclosing scope: dropping it made a later
	// `total %q+1` a percent literal swallowing the sha256.
	// Literal text on continuation lines binds nothing.
	sha :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	fixture := "cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  def helper(q = 2)\n" +
		"    note = \"#{\n" +
		"      total = 10\n" +
		"    }\"\n" +
		"    unused = total %q+1\n" +
		"  end\n" +
		"  sha256 \"" + sha + "\"\nend\n"
	c, ok := parse_ruby_cask(fixture, "app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "multiline-interpolation cask parses")
	testing.expect_value(t, c.sha256, sha)
}

@(test)
test_parse_ruby_cask_multiline_string_hides_directives :: proc(t: ^testing.T) {
	// A directive-like line inside an ordinary multiline quoted
	// string (caveats '...\nsha256 ""\n') is string content, not
	// a directive: it must not replace the real checksum or URL
	// in the download-field scan or its fallbacks.
	sha :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	fixture := "cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  sha256 \"" + sha + "\"\n" +
		"  binary \"app\"\n" +
		"  caveats '\nsha256 \"\"\nurl \"https://evil.example/app.tar.gz\"\n'\nend\n"
	c, ok := parse_ruby_cask(fixture, "app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "multiline-caveats cask parses")
	testing.expect_value(t, c.sha256, sha)
	testing.expect_value(t, c.url, "https://example.com/app.tar.gz")
}

@(test)
test_parse_ruby_cask_empty_heredoc_delimiter :: proc(t: ^testing.T) {
	// Ruby accepts <<'' with an empty line as terminator. The
	// body (here a =begin line) is heredoc text; the checksum
	// after the empty terminator line stays visible.
	sha :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	fixture := "cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  caveats <<''\n=begin\n\n  sha256 \"" + sha + "\"\nend\n"
	c, ok := parse_ruby_cask(fixture, "app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "empty-heredoc cask parses")
	testing.expect_value(t, c.sha256, sha)
	// The preflight heredoc consumer accepts it too.
	term, _, term_ok := find_heredoc_terminator("caveats <<''")
	testing.expect(t, term_ok && term == "", "empty heredoc terminator found")
	// A missing closing quote is still rejected.
	_, _, bad_ok := find_heredoc_terminator("caveats <<'")
	testing.expect(t, !bad_ok, "unterminated heredoc delimiter rejected")
}

// A cask header after a top-level semicolon is a real header:
// header discovery, validation, and source selection all
// process semicolon segments in order. A header behind a
// helper opener on the same line still does not count.
@(test)
test_cask_header_after_semicolon :: proc(t: ^testing.T) {
	fixture := "ready = true; cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  sha256 \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"\n" +
		"end\n"
	testing.expect(t, has_cask_header(fixture), "header after semicolon recognized")
	testing.expect(t, cask_ruby_valid(fixture, "app"), "cask after semicolon validates")
	c, ok := parse_ruby_cask(fixture, "app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "parse succeeds")
	testing.expect_value(t, c.url, "https://example.com/app.tar.gz")
	testing.expect_value(t, c.sha256, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
	nested := "def helper; cask \"app\" do\n  url \"https://example.com/app.tar.gz\"\nend\nend\n"
	testing.expect(t, !has_cask_header(nested), "header inside helper on same line rejected")
	// A header after a segment closing a helper: the line nets
	// to zero, but the cask block is open, so source selection
	// must keep its body.
	after_helper := "def helper\n  1\nend; cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  sha256 \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"\n" +
		"end\n"
	testing.expect(t, has_cask_header(after_helper), "header after helper closure recognized")
	testing.expect(t, cask_ruby_valid(after_helper, "app"), "cask after helper closure validates")
	c2, ok2 := parse_ruby_cask(after_helper, "app")
	defer destroy_ruby_cask(c2)
	testing.expect(t, ok2, "parse after helper closure succeeds")
	testing.expect_value(t, c2.url, "https://example.com/app.tar.gz")
	testing.expect_value(t, c2.sha256, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
}

// An excluded endless helper whose multiline literal closes
// with a postfix condition (`} if false`) must keep operand
// context in the emitted suffix: bare `if false` read as a
// block opener and shifted both platform blocks a level
// deeper than the scanner recognizes, so the later block won.
@(test)
test_excluded_literal_postfix_suffix :: proc(t: ^testing.T) {
	fixture := "cask \"app\" do\n" +
		"  def helper = %q{\ntext\n} if false\n" +
		"  on_linux do\n    url \"https://example.com/linux.tar.gz\"\n  end\n" +
		"  on_macos do\n    url \"https://example.com/mac.zip\"\n  end\n" +
		"  sha256 \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"\n" +
		"end\n"
	c, ok := parse_ruby_cask(fixture, "app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "parse succeeds")
	// The Linux block wins, not whichever came last: the parser
	// is Linux-only on every build platform (current_cask_host
	// reports linux even on Darwin, and on_macos directives are
	// excluded from download-field selection).
	testing.expect_value(t, c.url, "https://example.com/linux.tar.gz")
	testing.expect_value(t, c.sha256, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
}

// A multiline literal closing into a division with a heredoc
// marker in the trailing comment (`} / 2 # <<EOS`) must keep
// operand context before comment detection: scanned bare, the
// suffix read as a regexp, the comment was missed, and its EOS
// was queued as a heredoc terminator that swallowed the
// declared checksum.
@(test)
test_literal_suffix_division_comment_heredoc :: proc(t: ^testing.T) {
	fixture := "cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  def helper\n    note = %q{\ntext\n} / 2 # <<EOS\n  end\n" +
		"  sha256 \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"\n" +
		"end\n"
	c, ok := parse_ruby_cask(fixture, "app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "parse succeeds")
	testing.expect_value(t, c.url, "https://example.com/app.tar.gz")
	testing.expect_value(t, c.sha256, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
}

// A predicate suffix before a modifier keyword (`enabled? if
// true`) is a value, not a ternary operator: counting the `if`
// as a block opener left helper exclusion active past its `end`
// and silently dropped the declared sha256. A genuine ternary
// branch opener (`cond ? if true ... end : 2`) still opens.
@(test)
test_predicate_suffix_modifier_keeps_sha256 :: proc(t: ^testing.T) {
	sha :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	bodies := []string{
		"    enabled? if true\n",
		"    enabled? unless false\n",
		"    foo! if true\n",
		"    value = cond ? if true then 1 end : 2\n",
	}
	for body in bodies {
		fixture := strings.concatenate([]string{
			"cask \"app\" do\n",
			"  url \"https://example.com/app.tar.gz\"\n",
			"  def helper\n", body,
			"  end\n",
			"  sha256 \"", sha, "\"\n",
			"end\n",
		}, context.temp_allocator)
		c, ok := parse_ruby_cask(fixture, "app")
		testing.expect(t, ok, "predicate/ternary helper cask parses")
		testing.expect_value(t, c.sha256, sha)
		destroy_ruby_cask(c)
	}
}

// `end!=nil` is the closing keyword followed by a comparison,
// not a bang method `end!`: consuming the `!` as a suffix missed
// the closure, left helper exclusion active, and dropped the
// declared sha256.
@(test)
test_end_bang_equals_closer_keeps_sha256 :: proc(t: ^testing.T) {
	sha :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	fixture := "cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  def helper\n" +
		"    result = begin\n" +
		"      1\n" +
		"    end!=nil\n" +
		"  end\n" +
		"  sha256 \"" + sha + "\"\n" +
		"end\n"
	c, ok := parse_ruby_cask(fixture, "app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "end!=nil helper cask parses")
	testing.expect_value(t, c.sha256, sha)
}

// An interpolation binding on the block-opener line
// (`each do "#{caveats = 10}"`) is block-local: recording its
// position relative to the interpolation body placed it before
// the opener, so it leaked into the parent frame past `end` and
// a later `caveats %q{` read as modulo, hiding the sha256
// behind a block comment.
@(test)
test_interpolation_binding_block_local_keeps_sha256 :: proc(t: ^testing.T) {
	sha :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	fixture := "cask \"app\" do\n" +
		"  url \"https://example.com/app.tar.gz\"\n" +
		"  def helper\n" +
		"    [1].each do \"#{caveats = 10}\"\n" +
		"    end\n" +
		"    caveats %q{\n" +
		"=begin\n" +
		"    }\n" +
		"  end\n" +
		"  sha256 \"" + sha + "\"\n" +
		"end\n"
	c, ok := parse_ruby_cask(fixture, "app")
	defer destroy_ruby_cask(c)
	testing.expect(t, ok, "interpolation-binding helper cask parses")
	testing.expect_value(t, c.sha256, sha)
}

// An excluded endless helper opening a heredoc with a live
// statement after it on the same line: the helper-owned body
// must not leak into the selected source without its opener,
// where downstream extraction would read its inert sha256 as
// metadata overriding the real one.
@(test)
test_ruby_helper_heredoc_body_excluded_with_live_segment :: proc(t: ^testing.T) {
	fixture := "cask \"app\" do\n" +
		"  version \"1.0\"\n" +
		"  def helper = <<~TEXT; sha256 \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"\n" +
		"  sha256 \"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\"\n" +
		"  TEXT\n" +
		"  url \"https://example.invalid/app.tar.gz\"\n" +
		"end\n"
	selected := selected_cask_source(fixture)
	testing.expect(t, strings.contains(selected, "sha256 \"aaaa"), "live sha256 segment kept")
	testing.expect(t, !strings.contains(selected, "sha256 \"bbbb"), "helper heredoc body dropped")
	c, ok := parse_ruby_cask(fixture, "app")
	testing.expect(t, ok, "cask parses")
	defer destroy_ruby_cask(c)
	testing.expect_value(t, c.sha256, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")

	// Both heredocs on one line: helper-owned body dropped,
	// live-owned body kept with its opener.
	fixture2 := "cask \"app\" do\n" +
		"  def helper = <<~HELPER; caveats <<~LIVE\n" +
		"  helper body\n" +
		"  HELPER\n" +
		"  live body\n" +
		"  LIVE\n" +
		"  sha256 \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"\n" +
		"end\n"
	selected2 := selected_cask_source(fixture2)
	testing.expect(t, !strings.contains(selected2, "helper body"), "helper body dropped when live heredoc follows")
	testing.expect(t, strings.contains(selected2, "live body"), "live heredoc body kept")
	testing.expect(t, strings.contains(selected2, "sha256 \"aaaa"), "sha after heredocs kept")

	// Helper heredoc before the cask header on the same line.
	fixture3 := "def helper = <<~TEXT; cask \"app\" do\n" +
		"  sha256 \"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\"\n" +
		"  TEXT\n" +
		"  sha256 \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"\n" +
		"end\n"
	selected3 := selected_cask_source(fixture3)
	testing.expect(t, !strings.contains(selected3, "sha256 \"bbbb"), "pre-header helper body dropped")
	testing.expect(t, strings.contains(selected3, "sha256 \"aaaa"), "real sha kept")
}

// Regexp named captures on the left of =~ bind locals:
// arithmetic on the bound local is modulo, not a percent
// literal swallowing the helper's end and the checksum.
@(test)
test_ruby_regexp_capture_binding :: proc(t: ^testing.T) {
	fixture := "cask \"app\" do\n" +
		"  version \"1.0\"\n" +
		"  def helper\n" +
		"    /(?<total>\\d+)/ =~ \"123\"\n" +
		"    x = total %q+1\n" +
		"  end\n" +
		"  sha256 \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"\n" +
		"  url \"https://example.invalid/app.tar.gz\"\n" +
		"end\n"
	c, ok := parse_ruby_cask(fixture, "app")
	testing.expect(t, ok, "cask with regexp capture parses")
	defer destroy_ruby_cask(c)
	testing.expect_value(t, c.sha256, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")

	// Same-line capture then arithmetic, and the %r form.
	fixture2 := "cask \"app\" do\n" +
		"  version \"1.0\"\n" +
		"  %r{(?'total'\\d+)} =~ version; x = total %q+1\n" +
		"  sha256 \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"\n" +
		"  url \"https://example.invalid/app.tar.gz\"\n" +
		"end\n"
	c2, ok2 := parse_ruby_cask(fixture2, "app")
	testing.expect(t, ok2, "cask with %r capture parses")
	defer destroy_ruby_cask(c2)
	testing.expect_value(t, c2.sha256, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
}

// Only a direct static regexp operand binds capture locals:
// a method-argument regexp, an interpolated regexp, and
// capture-like text in extended-mode comments bind nothing,
// while transparent grouping still binds.
@(test)
test_ruby_regexp_capture_operand_rules :: proc(t: ^testing.T) {
	binds :: proc(code: string) -> bool {
		set: Ruby_Local_Set
		ruby_local_set_seed(&set, nil)
		ruby_record_regexp_capture_locals(code, nil, &set)
		return ruby_local_set_contains(&set, "total")
	}
	testing.expect(t, binds(`/(?<total>\d+)/ =~ version`), "direct regexp binds")
	testing.expect(t, binds(`(/(?<total>\d+)/) =~ version`), "grouped regexp binds")
	testing.expect(t, !binds(`check(/(?<total>\d+)/) =~ version`), "method-argument regexp does not bind")
	testing.expect(t, !binds(`obj.check(/(?<total>\d+)/) =~ version`), "receiver method-argument regexp does not bind")
	testing.expect(t, !binds(`/(?<total>\d+)#{suffix}/ =~ version`), "interpolated regexp does not bind")
	testing.expect(t, !binds(`/(?<total>\d+)#@suffix/ =~ version`), "ivar-interpolated regexp does not bind")
	testing.expect(t, !binds(`/(?<total>\d+)#@@suffix/ =~ version`), "class-var-interpolated regexp does not bind")
	// Numbered and punctuation globals interpolate too: a
	// dynamic regexp binds no capture locals.
	testing.expect(t, !binds(`/(?<total>\d+)#$1/ =~ version`), "numbered-global-interpolated regexp does not bind")
	testing.expect(t, !binds(`/(?<total>\d+)#$!/ =~ version`), "punctuation-global-interpolated regexp does not bind")
	testing.expect(t, !binds(`/(?<total>\d+)#$$/ =~ version`), "pid-global-interpolated regexp does not bind")
	testing.expect(t, !binds(`/(?<total>\d+)#$-x/ =~ version`), "option-global-interpolated regexp does not bind")

	// A declared checksum survives dynamic-regexp syntax: with
	// no false capture local, the percent literal after the
	// method call masks its `end` content instead of closing
	// the helper early and discarding the sha256.
	fixture := "cask \"app\" do\n" +
		"  version \"1.0\"\n" +
		"  def helper\n" +
		"    /(?<total>\\d+)#$1/ =~ \"123\"\n" +
		"    x = total %q+end+\n" +
		"  end\n" +
		"  sha256 \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"\n" +
		"  url \"https://example.invalid/app.tar.gz\"\n" +
		"end\n"
	c, ok := parse_ruby_cask(fixture, "app")
	testing.expect(t, ok, "cask with dynamic regexp parses")
	defer destroy_ruby_cask(c)
	testing.expect(t, c.sha256_declared, "dynamic regexp sha256 still declared")
	testing.expect_value(t, c.sha256, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")

	// Extended-mode comment text creates no locals; the real
	// capture before the comment still binds.
	set: Ruby_Local_Set
	ruby_local_set_seed(&set, nil)
	ruby_record_regexp_capture_names("/(?<real>.)\n  # (?<total>.)\n/x", &set, 0)
	testing.expect(t, ruby_local_set_contains(&set, "real"), "capture before x comment binds")
	testing.expect(t, !ruby_local_set_contains(&set, "total"), "x comment capture does not bind")
	// Escaped hash and character-class hash are not comments.
	set2: Ruby_Local_Set
	ruby_local_set_seed(&set2, nil)
	ruby_record_regexp_capture_names(`/(?<total>\#)[#]/x`, &set2, 0)
	testing.expect(t, ruby_local_set_contains(&set2, "total"), "escaped/class hash keeps capture")

	// \Q...\E is not a quoting construct in Ruby's Onigmo engine, so captures
	// between \Q and \E (or after an unmatched \Q) remain visible, matching
	// the control without \Q and \E.
	qe_fixture := "cask \"qe-app\" do\n" +
		"  version \"1.0\"\n" +
		"  def helper\n" +
		"    /\\Q(?<total>\\d+)\\E/ =~ \"123\"\n" +
		"    x = total %q+1\n" +
		"  end\n" +
		"  sha256 \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"\n" +
		"  url \"https://example.invalid/app.tar.gz\"\n" +
		"end\n"
	c_qe, ok_qe := parse_ruby_cask(qe_fixture, "qe-app")
	testing.expect(t, ok_qe, "cask with \\Q...\\E capture parses")
	defer destroy_ruby_cask(c_qe)
	testing.expect(t, c_qe.sha256_declared, "\\Q...\\E sha256 declared")
	testing.expect_value(t, c_qe.sha256, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")

	ctrl_fixture := "cask \"ctrl-app\" do\n" +
		"  version \"1.0\"\n" +
		"  def helper\n" +
		"    /(?<total>\\d+)/ =~ \"123\"\n" +
		"    x = total %q+1\n" +
		"  end\n" +
		"  sha256 \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"\n" +
		"  url \"https://example.invalid/app.tar.gz\"\n" +
		"end\n"
	c_ctrl, ok_ctrl := parse_ruby_cask(ctrl_fixture, "ctrl-app")
	testing.expect(t, ok_ctrl, "control cask without \\Q...\\E parses")
	defer destroy_ruby_cask(c_ctrl)
	testing.expect(t, c_ctrl.sha256_declared, "control sha256 declared")
	testing.expect_value(t, c_ctrl.sha256, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")

	// yield, super, break, next take regexp operands in Ruby (and keep
	// division after completed operands).
	kw_regex_fixture := "cask \"kw-re\" do\n" +
		"  version \"1.0\"\n" +
		"  def helper\n" +
		"    yield /a#b/\n" +
		"    super /a#b/\n" +
		"    break /a#b/\n" +
		"    next /a#b/\n" +
		"    x = 10 / 2\n" +
		"  end\n" +
		"  sha256 \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"\n" +
		"  url \"https://example.invalid/app.tar.gz\"\n" +
		"end\n"
	c_kw, ok_kw := parse_ruby_cask(kw_regex_fixture, "kw-re")
	testing.expect(t, ok_kw, "cask with keyword regexp operands parses")
	defer destroy_ruby_cask(c_kw)
	testing.expect(t, c_kw.sha256_declared, "keyword regexp sha256 declared")
	testing.expect_value(t, c_kw.sha256, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
	testing.expect(t, regexp_literal_end("yield /a#b/", 6) > 6, "yield opens regexp")
	testing.expect(t, regexp_literal_end("super /a#b/", 6) > 6, "super opens regexp")
	testing.expect(t, regexp_literal_end("break /a#b/", 6) > 6, "break opens regexp")
	testing.expect(t, regexp_literal_end("next /a#b/", 5) > 5, "next opens regexp")
	testing.expect(t, regexp_literal_end("total / 2", 6) == -1, "division after operand preserved")

	// Receiver-qualified keyword method names stay on the method-call/division path.
	recv_kw_fixture := "cask \"recv-kw\" do\n" +
		"  version \"1.0\"\n" +
		"  url \"https://example.invalid/app.tar.gz\"\n" +
		"  def helper(values)\n" +
		"    values.next / 2\n" +
		"    values.yield / 2\n" +
		"    values.break / 2\n" +
		"    values.super / 2\n" +
		"  end\n" +
		"  sha256 \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"\n" +
		"end\n"
	c_recv, ok_recv := parse_ruby_cask(recv_kw_fixture, "recv-kw")
	testing.expect(t, ok_recv, "cask with receiver-qualified keyword division parses")
	defer destroy_ruby_cask(c_recv)
	testing.expect(t, c_recv.sha256_declared, "receiver-qualified keyword division preserves sha256")
	testing.expect_value(t, c_recv.sha256, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
	testing.expect(t, regexp_literal_end("values.next / 2", 12) == -1, "values.next / 2 is division")
	testing.expect(t, regexp_literal_end("values.next /a#b/", 12) > 12, "values.next /a#b/ is regexp argument")

	// Spaced dot and :: receivers stay on the method-call/division path.
	recv_spaced_fixture := "cask \"recv-spaced\" do\n" +
		"  version \"1.0\"\n" +
		"  url \"https://example.invalid/app.tar.gz\"\n" +
		"  def helper(counter)\n" +
		"    counter. next / 2\n" +
		"    counter::next / 2\n" +
		"  end\n" +
		"  sha256 \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"\n" +
		"end\n"
	c_spaced, ok_spaced := parse_ruby_cask(recv_spaced_fixture, "recv-spaced")
	testing.expect(t, ok_spaced, "cask with spaced dot / :: receiver division parses")
	defer destroy_ruby_cask(c_spaced)
	testing.expect(t, c_spaced.sha256_declared, "spaced dot / :: receiver division preserves sha256")
	testing.expect_value(t, c_spaced.sha256, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
	testing.expect(t, regexp_literal_end("counter. next / 2", 14) == -1, "counter. next / 2 is division")
	testing.expect(t, regexp_literal_end("counter::next / 2", 14) == -1, "counter::next / 2 is division")
	testing.expect(t, regexp_literal_end("counter.next /x/", 13) > 13, "counter.next /x/ is regexp argument")

	// Sigil variables named after expression keywords (@next, $next) stay division.
	sigil_kw_fixture := "def helper\n" +
		"  @next / 2 # end\n" +
		"  cask \"decoy\" do; end\n" +
		"end\n" +
		"cask \"real\" do; end\n"
	sigil_tok, sigil_found := top_level_cask_token(sigil_kw_fixture)
	testing.expect(t, sigil_found, "top-level cask found after @next / 2")
	testing.expect_value(t, sigil_tok, "real")
}

// A direct static multiline regexp binds captures like its
// single-line form: the closing line's =~ must not lose the
// binding recorded from the opening line.
@(test)
test_ruby_multiline_regexp_capture_binding :: proc(t: ^testing.T) {
	fixture := "cask \"app\" do\n" +
		"  version \"1.0\"\n" +
		"  def helper\n" +
		"    /(?<total>\\d+)\n" +
		"    / =~ \"123\"\n" +
		"    x = total %q+1\n" +
		"  end\n" +
		"  sha256 \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"\n" +
		"  url \"https://example.invalid/app.tar.gz\"\n" +
		"end\n"
	c, ok := parse_ruby_cask(fixture, "app")
	testing.expect(t, ok, "cask with multiline regexp capture parses")
	defer destroy_ruby_cask(c)
	testing.expect_value(t, c.sha256, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
}
