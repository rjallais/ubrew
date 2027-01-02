package api

// Unit tests for search-related helpers and JSON utilities in the api package.
// Run with: odin test src/api
//
// NOTE: Tests that require json.parse are deferred until we figure out the
// correct inline []u8 cast pattern for raw string literals in Odin test files.
// The functions tested here operate on raw JSON text or require no JSON parsing.

import "core:testing"
import "core:strings"

// ---------------------------------------------------------------------------
// json_field_string_raw — raw string field extraction from JSON text
// ---------------------------------------------------------------------------

@(test)
test_json_field_string_raw_extracts :: proc(t: ^testing.T) {
    result := json_field_string_raw(`{"name":"wget","version":"1.21.4"}`, "version")
    testing.expect_value(t, result, "1.21.4")
}

@(test)
test_json_field_string_raw_missing :: proc(t: ^testing.T) {
    result := json_field_string_raw(`{"name":"wget"}`, "version")
    testing.expect_value(t, result, "")
}

@(test)
test_json_field_string_raw_escaped :: proc(t: ^testing.T) {
    result := json_field_string_raw(`{"version":"1.2.3_4"}`, "version")
    testing.expect_value(t, result, "1.2.3_4")
}

@(test)
test_json_field_string_raw_decodes_unicode_escape :: proc(t: ^testing.T) {
    result := json_field_string_raw(`{"name":"f\u006fo"}`, "name")
    testing.expect_value(t, result, "foo")
}

@(test)
test_json_field_string_raw_decodes_standard_escapes :: proc(t: ^testing.T) {
    result := json_field_string_raw(`{"desc":"line1\nline2 \"quoted\" \\ tab\t"}`, "desc")
    testing.expect_value(t, result, "line1\nline2 \"quoted\" \\ tab\t")
}

@(test)
test_json_field_string_raw_decodes_surrogate_pair :: proc(t: ^testing.T) {
    result := json_field_string_raw(`{"desc":"\ud83d\ude00"}`, "desc")
    testing.expect_value(t, result, "😀")
}

@(test)
test_json_field_first_string_raw_decodes_escape :: proc(t: ^testing.T) {
    result := json_field_first_string_raw(`{"name":["Caf\u00e9 Editor"]}`, "name")
    testing.expect_value(t, result, "Café Editor")
}

@(test)
test_extract_api_entry_decodes_values :: proc(t: ^testing.T) {
    name, desc := extract_api_entry_key_and_desc(`{"name":"f\u006fo","desc":"a\nb"}`, true, false)
    testing.expect_value(t, name, "foo")
    testing.expect_value(t, desc, "a\nb")
}

@(test)
test_extract_api_entry_cask_keyed_by_token :: proc(t: ^testing.T) {
    name, _ := extract_api_entry_key_and_desc(`{"token":"app-two","name":["Example"]}`, false, true)
    testing.expect_value(t, name, "app-two")
}

// ---------------------------------------------------------------------------
// json_field_array_as_csv
// ---------------------------------------------------------------------------

@(test)
test_json_field_array_as_csv_strings :: proc(t: ^testing.T) {
    result := json_field_array_as_csv(`{"deps":["openssl","zlib","xz"]}`, "deps")
    testing.expect_value(t, result, "openssl,zlib,xz")
}

@(test)
test_json_field_array_as_csv_single :: proc(t: ^testing.T) {
    result := json_field_array_as_csv(`{"deps":["openssl"]}`, "deps")
    testing.expect_value(t, result, "openssl")
}

@(test)
test_json_field_array_as_csv_empty :: proc(t: ^testing.T) {
    result := json_field_array_as_csv(`{"deps":[]}`, "deps")
    testing.expect_value(t, result, "")
}

// ---------------------------------------------------------------------------
// registry_preferred_asset_key — platform key resolution
// ---------------------------------------------------------------------------

@(test)
test_registry_preferred_asset_key_not_empty :: proc(t: ^testing.T) {
    key := registry_preferred_asset_key()
    testing.expectf(t, len(key) > 0, "preferred asset key should not be empty, got %q", key)
}

@(test)
test_registry_preferred_asset_key_contains_os :: proc(t: ^testing.T) {
    key := registry_preferred_asset_key()
    testing.expectf(t,
        strings.contains(key, "linux") || strings.contains(key, "macos") || strings.contains(key, "windows"),
        "expected key %q to contain OS name (linux/macos/windows)", key)
}
