// Standalone compile-time cross-compilation SDK installer for Jai.
// Downloads and unpacks SDKs for Windows, macOS, Linux, and Android from any
// host OS (Windows, macOS, Linux) with zero external CLI tool dependencies.
//
// Usage:
//   jai sdk.jai - -windows                # Windows CRT + SDK x64 libraries
//   jai sdk.jai - -macos                  # macOS SDK (Apple public catalog)
//   jai sdk.jai - -linux                  # Linux x86_64 sysroot
//   jai sdk.jai - -android                # Android NDK + platform-tools + build-tools + platform
//   jai sdk.jai - -macos -list            # Show packages and download sizes without installing
//   jai sdk.jai - -macos -output <dir>    # Override destination directory (single target)
//   jai sdk.jai - -android -version 34
//   jai sdk.jai - -android -register      # Also persist SDK environment variables

// Set to false to build a standalone runtime executable instead of running at compile time.
AT_COMPILE_TIME :: true;

Command_Line_Arguments :: struct {
    windows:  bool;   @"?Download and extract Windows CRT + SDK x64 libraries (Microsoft VS manifest)."
    macos:    bool;   @"?Download and extract the latest macOS SDK (Apple Software Update catalog)."
    linux:    bool;   @"?Download and extract a Linux x86_64 sysroot (Chromium Debian sysroot)."
    android:  bool;   @"?Download and extract Android NDK, platform-tools, build-tools, and platform."
    list:     bool;   @"?List selected packages and download sizes without installing."
    register: bool;   @"?Persist SDK environment variables (HKCU\\Environment on Windows, shell profile on Linux/macOS)."
    output:   string; @"?Override destination directory (only valid for a single target)."
    version:  string; @"?Target SDK version to install (empty = latest; single target only)."
}

APPLE_SUCATALOG_URL     :: "https://swscan.apple.com/content/catalogs/others/index-15-14-13-12-10.16-10.15-10.14-10.13-10.12-10.11-10.10-10.9-mountainlion-lion-snowleopard-leopard.merged-1.sucatalog";
VS_CHANNEL_URL          :: "https://aka.ms/vs/17/release/channel";
LINUX_SYSROOTS_URL      :: "https://chromium.googlesource.com/chromium/src/+/main/build/linux/sysroot_scripts/sysroots.json?format=TEXT";
ANDROID_REPOSITORY_BASE :: "https://dl.google.com/android/repository/";
ANDROID_REPOSITORY_URL  :: "https://dl.google.com/android/repository/repository2-3.xml";

#if AT_COMPILE_TIME {
    #import "Compiler";

    #run {
        set_build_options_dc(.{do_output = false});
        if !run_sdk_installer(get_build_options().compile_time_command_line) exit(1);
    }
} else {
    main :: () {
        command_line := get_command_line_arguments();
        arguments := ifx command_line.count > 1 array_view(command_line, 1) else string.[];
        if !run_sdk_installer(arguments) exit(1);
    }
}

run_sdk_installer :: (command_line: [] string) -> bool {
    parse_ok, arguments := parse_arguments(Command_Line_Arguments, .ALIGN_HELP, args = command_line);
    if !parse_ok return false;

    target_count := cast(int) arguments.windows
                  + cast(int) arguments.macos
                  + cast(int) arguments.linux
                  + cast(int) arguments.android;
    if target_count == 0 {
        print("Specify -windows, -macos, -linux, or -android. Run with -help for options.\n");
        return false;
    }
    if target_count > 1 && arguments.output {
        log_error("-output can only be used with a single target.");
        return false;
    }
    if target_count > 1 && arguments.version {
        log_error("-version can only be used with a single target.");
        return false;
    }

    init_http_client();
    defer shutdown_http_client();

    environment_variables: [..] Environment_Variable;
    defer array_free(environment_variables);

    register_environment_variable :: (name: string, path: string) #expand {
        if `arguments.register && !`arguments.list {
            array_add(*`environment_variables, .{name, resolve_absolute_path(path)});
        }
    }

    if arguments.windows {
        destination := ifx arguments.output else default_sdk_directory("windows-sdk");
        if !install_windows_sdk(destination, arguments.list, arguments.version) return false;
        register_environment_variable("WINDOWS_SDK_PATH", destination);
    }

    if arguments.macos {
        destination := ifx arguments.output else default_sdk_directory("macos-sdk");
        if !install_macos_sdk(destination, arguments.list, arguments.version) return false;
        register_environment_variable("MACOS_SDK_PATH", destination);
        register_environment_variable("SDKROOT", destination);
    }

    if arguments.linux {
        destination := ifx arguments.output else default_sdk_directory("linux-sysroot");
        if !install_linux_sysroot(destination, arguments.list, arguments.version) return false;
        register_environment_variable("LINUX_SYSROOT", destination);
    }

    if arguments.android {
        destination := ifx arguments.output else default_sdk_directory("android-sdk");
        android_ok, ndk_directory := install_android_sdk(destination, arguments.list, arguments.version);
        if !android_ok return false;
        register_environment_variable("ANDROID_HOME", destination);
        if ndk_directory register_environment_variable("ANDROID_NDK_HOME", ndk_directory);
    }

    if environment_variables.count > 0 {
        if !save_environment_variables(environment_variables) return false;
    }

    return true;
}

// ============================================================================
// Binary, string, XML, and JSON helpers
// ============================================================================

// String.find_index_from_left(string, string) compares slices at every byte offset;
// jump via the SIMD-accelerated single-byte overload instead.
find_substring :: (haystack: string, needle: string, start_index: s64 = 0) -> s64 {
    if !needle || start_index < 0 return -1;
    limit := haystack.count - needle.count;
    position := start_index;
    while position <= limit {
        found := find_index_from_left(haystack, needle[0], position);
        if found < 0 || found > limit return -1;
        if slice(haystack, found, needle.count) == needle return found;
        position = found + 1;
    }
    return -1;
}

read_little_endian :: ($T: Type, data: string, offset: s64) -> T {
    value: T = ---;
    memcpy(*value, data.data + offset, size_of(T));
    return value;
}

write_little_endian :: (data: string, offset: s64, value: $T) {
    copy := value;
    memcpy(data.data + offset, *copy, size_of(T));
}

read_big_endian :: ($T: Type, data: string, offset: s64) -> T {
    return byte_swap(read_little_endian(T, data, offset));
}

is_all_digits :: (text: string) -> bool {
    if !text return false;
    for i: 0..text.count-1 if !is_digit(text[i]) return false;
    return true;
}

xml_extract_tag :: (scope: string, tag_name: string) -> bool, string {
    found, after_open := contains(scope, tprint("<%>", tag_name));
    if !found return false, "";
    closed, inner := split_from_left(after_open, tprint("</%>", tag_name));
    return closed, ifx closed inner else "";
}

xml_extract_s32 :: (scope: string, tag_name: string) -> s32 {
    found, text := xml_extract_tag(scope, tag_name);
    return ifx found cast(s32) string_to_int(text) else 0;
}

json_find_value :: (scope: string, key: string) -> bool, string {
    found, remaining := contains(scope, tprint("\"%\":", key));
    if !found return false, "";
    return true, trim_left(remaining, " \t");
}

json_find_int :: (scope: string, key: string) -> bool, s64 {
    found, remaining := json_find_value(scope, key);
    if !found return false, 0;
    value, parsed_ok := string_to_int(remaining);
    return parsed_ok, value;
}

json_find_string :: (scope: string, key: string) -> bool, string {
    found, remaining := json_find_value(scope, key);
    if !found || !remaining || remaining[0] != #char "\"" return false, "";
    advance(*remaining, 1);

    builder: String_Builder;
    builder.allocator = temp;
    index := 0;
    while index < remaining.count {
        character := remaining[index];
        if character == #char "\"" return true, builder_to_string(*builder,, temp);
        if character == #char "\\" && index + 1 < remaining.count {
            index += 1;
            append(*builder, remaining[index]);
        } else {
            append(*builder, character);
        }
        index += 1;
    }
    return false, "";
}

json_find_matching :: (data: string, open_index: s64, open_character: u8, close_character: u8) -> s64 {
    depth := 0;
    in_string := false;
    index := open_index;
    while index < data.count {
        character := data[index];
        if in_string {
            if character == #char "\\" {
                index += 2;
                continue;
            }
            if character == #char "\"" in_string = false;
        } else {
            if character == #char "\"" {
                in_string = true;
            } else if character == open_character {
                depth += 1;
            } else if character == close_character {
                depth -= 1;
                if depth == 0 return index;
            }
        }
        index += 1;
    }
    return -1;
}

// ============================================================================
// Platform, path, and symlink helpers
// ============================================================================

BYTES_PER_MEGABYTE         :: 1024.0 * 1024.0;
POSIX_PERMISSION_MASK      :: 0x1FF;
WINDOWS_SYMLINK_MAX_PASSES :: 8;
WINDOWS_DRIVE_ROOT_LENGTH  :: 3; // e.g. "C:\\"

get_environment_variable :: (name: string) -> string {
    #if OS == .WINDOWS {
        kernel32 :: #library,system "kernel32";
        GetEnvironmentVariableW :: (lpName: *u16, lpBuffer: *u16, nSize: u32) -> u32 #foreign kernel32;

        wide_name, name_ok := utf8_to_wide(name,, temp);
        if !name_ok || !wide_name return "";
        needed := GetEnvironmentVariableW(wide_name, null, 0);
        if needed == 0 return "";

        buffer := NewArray(needed, u16,, temp);
        written := GetEnvironmentVariableW(wide_name, buffer.data, needed);
        if written == 0 || written >= needed return "";

        value, decode_ok := wide_to_utf8(buffer.data, cast(s32) written,, temp);
        return ifx decode_ok value else "";
    } else {
        return to_string(getenv(temp_c_string(name)));
    }
}

default_sdk_directory :: (subdirectory: string) -> string {
    #if OS == .WINDOWS {
        base := get_environment_variable("LOCALAPPDATA");
        if !base base = tprint("%/AppData/Local", get_home_directory());
        result := sprint("%/%", base, subdirectory);
        path_overwrite_separators(result, "/");
        return result;
    } else #if OS == .MACOS {
        return sprint("%/Library/Application Support/%", get_home_directory(), subdirectory);
    } else {
        base := get_environment_variable("XDG_DATA_HOME");
        if !base base = tprint("%/.local/share", get_home_directory());
        return sprint("%/%", base, subdirectory);
    }
}

default_cache_directory :: () -> string {
    #if OS == .WINDOWS {
        base := get_environment_variable("LOCALAPPDATA");
        if !base base = tprint("%/AppData/Local", get_home_directory());
        result := sprint("%/jai-sdk/cache", base);
        path_overwrite_separators(result, "/");
        return result;
    } else #if OS == .MACOS {
        return sprint("%/Library/Caches/jai-sdk", get_home_directory());
    } else {
        base := get_environment_variable("XDG_CACHE_HOME");
        if !base base = tprint("%/.cache", get_home_directory());
        return sprint("%/jai-sdk", base);
    }
}

fnv1a_64 :: (data: string) -> u64 {
    hash: u64 = 0xcbf29ce484222325;
    for i: 0..data.count-1 {
        hash ^= cast(u64) data[i];
        hash *= 0x100000001b3;
    }
    return hash;
}

strip_trailing_separators :: (path: string) -> string {
    result := path;
    while result.count > 1 && (result[result.count - 1] == #char "/" || result[result.count - 1] == #char "\\") {
        if result.count == WINDOWS_DRIVE_ROOT_LENGTH && result[1] == #char ":" break;
        result.count -= 1;
    }
    return result;
}

create_temp_directory :: (tag: string) -> string {
    #if OS == .WINDOWS {
        temp_root := get_environment_variable("TEMP");
        directory := sprint("%/jai_sdk_%", ifx temp_root else ".", tag);
        path_overwrite_separators(directory, "/");
    } else {
        directory := sprint("/tmp/jai_sdk_%", tag);
    }
    if file_exists(directory) delete_directory(directory);
    make_directory_if_it_does_not_exist(directory, recursive = true);
    return directory;
}

ensure_parent_directory :: (path: string, last_created_directory: *string = null) {
    parent := path_strip_filename(path);
    if !parent return;
    if last_created_directory {
        if last_created_directory.* == parent return;
        make_directory_if_it_does_not_exist(parent, recursive = true);
        free(last_created_directory.*);
        last_created_directory.* = copy_string(parent);
    } else {
        make_directory_if_it_does_not_exist(parent, recursive = true);
    }
}

// Create a sibling staging directory in destination's parent so commit_staging_directory
// stays on the same filesystem and leaves any existing SDK intact if a step fails.
create_staging_directory :: (destination: string, tag: string) -> string {
    clean_destination := strip_trailing_separators(destination);
    ensure_parent_directory(clean_destination);
    staging := sprint("%.staging_%", path_strip_filename(clean_destination), tag);
    if file_exists(staging) delete_directory(staging);
    make_directory_if_it_does_not_exist(staging, recursive = true);
    return staging;
}

commit_staging_directory :: (source_directory: string, destination_directory: string) -> bool {
    clean_destination := strip_trailing_separators(destination_directory);
    if file_exists(clean_destination) delete_directory(clean_destination);
    if !file_move(source_directory, clean_destination) {
        log_error("Failed to move staged directory '%' -> '%'.", source_directory, clean_destination);
        return false;
    }
    return true;
}

format_megabytes :: (bytes: s64) -> string {
    megabytes := cast(float64) bytes / BYTES_PER_MEGABYTE;
    return tprint("% MB", formatFloat(megabytes, trailing_width = 1, zero_removal = .NO));
}

create_posix_symlink :: (target: string, link_path: string) {
    #if OS != .WINDOWS {
        unlink(temp_c_string(link_path));
        symlink(temp_c_string(target), temp_c_string(link_path));
    }
}

set_posix_permissions :: (path: string, mode: u32) {
    #if OS != .WINDOWS {
        permissions := mode & POSIX_PERMISSION_MASK;
        if permissions != 0 chmod(temp_c_string(path), cast(mode_t) permissions);
    }
}

#if OS == .WINDOWS {
    Deferred_Symlink :: struct {
        link_path: string;
        target:    string;
    }

    // Try unprivileged CreateSymbolicLinkW first, falling back to copying the
    // resolved target (multi-pass so chained symlinks resolve in order).
    resolve_deferred_symlinks :: (links: [..] Deferred_Symlink) {
        kernel32 :: #library,system "kernel32";
        CreateSymbolicLinkW :: (lpSymlinkFileName: *u16, lpTargetFileName: *u16, dwFlags: u32) -> u8 #foreign kernel32;
        SYMBOLIC_LINK_FLAG_DIRECTORY                 :: 0x1;
        SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE :: 0x2;

        pending := links;
        for pass: 0..WINDOWS_SYMLINK_MAX_PASSES-1 {
            if pending.count == 0 break;
            next_pending: [..] Deferred_Symlink;

            for link: pending {
                parent := path_strip_filename(link.link_path);
                resolved := ifx is_absolute_path(link.target) link.target else tprint("%%", parent, link.target);
                if !file_exists(resolved) {
                    array_add(*next_pending, link);
                    continue;
                }

                target_is_directory := is_directory(resolved);
                flags: u32 = SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE;
                if target_is_directory flags |= SYMBOLIC_LINK_FLAG_DIRECTORY;

                windows_target := copy_temporary_string(link.target);
                path_overwrite_separators(windows_target, "\\");

                wide_link,   link_ok   := utf8_to_wide(link.link_path,, temp);
                wide_target, target_ok := utf8_to_wide(windows_target,, temp);
                symlink_created := link_ok && target_ok && wide_link && wide_target
                    && CreateSymbolicLinkW(wide_link, wide_target, flags) != 0;

                if !symlink_created {
                    if target_is_directory copy_directory(resolved, link.link_path);
                    else                   copy_file(resolved, link.link_path);
                }
                free(link.link_path);
                free(link.target);
            }

            array_free(pending);
            pending = next_pending;
        }
        for pending {
            free(it.link_path);
            free(it.target);
        }
        array_free(pending);
    }
} else {
    Deferred_Symlink :: struct {}
    resolve_deferred_symlinks :: (links: [..] Deferred_Symlink) {}
}

write_symlink :: (target: string, link_path: string, deferred: *[..] Deferred_Symlink, last_created_directory: *string = null) {
    ensure_parent_directory(link_path, last_created_directory);
    #if OS != .WINDOWS {
        create_posix_symlink(target, link_path);
    } else {
        array_add(deferred, .{copy_string(link_path), copy_string(target)});
    }
}

// ============================================================================
// HTTP downloads (libcurl)
// ============================================================================

HTTP_PARTIAL_CONTENT           :: 206;
HTTP_NOT_MODIFIED              :: 304;
HTTP_CONNECT_TIMEOUT_SECONDS   :: 30;
HTTP_LOW_SPEED_LIMIT_BYTES     :: 1024;
HTTP_LOW_SPEED_TIMEOUT_SECONDS :: 60;
HTTP_MAX_CONCURRENT            :: 6;
PROGRESS_BAR_WIDTH             :: 30;
USER_AGENT                     :: "jai-sdk-installer/1";

http_client_initialized := false;
http_shared_curl: *CURL = null;

init_http_client :: () {
    if http_client_initialized return;
    #if OS == .WINDOWS {
        // Jai's bundled libcurl.dll defaults to LibreSSL with a missing cert.pem path;
        // select native Schannel so Windows' built-in certificate store is used.
        curl_global_sslset(.SCHANNEL, null, null);
    }
    curl_global_init(CURL_GLOBAL_DEFAULT);
    http_shared_curl = curl_easy_init();
    http_client_initialized = true;
}

shutdown_http_client :: () {
    if !http_client_initialized return;
    if http_shared_curl {
        curl_easy_cleanup(http_shared_curl);
        http_shared_curl = null;
    }
    curl_global_cleanup();
    http_client_initialized = false;
}

Download_State :: struct {
    file:         *File;
    builder:      *String_Builder;
    last_percent: s64 = -1;
}

print_progress_bar :: (done: s64, total: s64, last_percent: *s64) {
    if total <= 0 return;
    percent := clamp((done * 100) / total, 0, 100);
    if percent == last_percent.* return;
    last_percent.* = percent;

    filled := (percent * PROGRESS_BAR_WIDTH) / 100;
    bar: [PROGRESS_BAR_WIDTH] u8 = ---;
    for i: 0..PROGRESS_BAR_WIDTH-1 {
        bar[i] = cast(u8) ifx i < filled #char "=" else ifx i == filled && percent < 100 #char ">" else #char " ";
    }
    print("\r  [%] %\%  % / %   ",
          string.{PROGRESS_BAR_WIDTH, bar.data},
          formatInt(percent, minimum_digits = 3, padding = #char " "),
          format_megabytes(done),
          format_megabytes(total));
}

download_write_callback :: (contents: *u8, count: u64, size: u64, user_data: *void) -> u64 #c_call {
    total_size := count * size;
    state := cast(*Download_State) user_data;
    push_context {
        if state.file    && !file_write(state.file, contents, cast(s64) total_size) return 0;
        if state.builder append(state.builder, contents, cast(s64) total_size);
    }
    return total_size;
}

download_progress_callback :: (user_data: *void, download_total: s64, download_now: s64, upload_total: s64, upload_now: s64) -> s32 #c_call {
    state := cast(*Download_State) user_data;
    if download_total > 0 {
        push_context {
            print_progress_bar(download_now, download_total, *state.last_percent);
        }
    }
    return 0;
}

curl_set_common_options :: (curl: *CURL, url: string) {
    curl_easy_setopt(curl, .URL, temp_c_string(url));
    curl_easy_setopt(curl, .FOLLOWLOCATION, 1);
    curl_easy_setopt(curl, .FAILONERROR, 1);
    curl_easy_setopt(curl, .USERAGENT, USER_AGENT);
    curl_easy_setopt(curl, .CONNECTTIMEOUT, HTTP_CONNECT_TIMEOUT_SECONDS);
    curl_easy_setopt(curl, .LOW_SPEED_LIMIT, HTTP_LOW_SPEED_LIMIT_BYTES);
    curl_easy_setopt(curl, .LOW_SPEED_TIME, HTTP_LOW_SPEED_TIMEOUT_SECONDS);
}

acquire_curl_handle :: (existing_curl: *CURL = null) -> (curl: *CURL, owns_handle: bool) {
    init_http_client();
    if existing_curl return existing_curl, false;
    if http_shared_curl return http_shared_curl, false;
    curl := curl_easy_init();
    if !curl log_error("Failed to initialize libcurl.");
    return curl, curl != null;
}

http_get :: (
    url:             string,
    state:           *Download_State,
    show_progress:   bool,
    existing_curl:   *CURL       = null,
    range            := "",
    headers:         *curl_slist = null,
    response_etag:   *string     = null,
    status_code_out: *s64        = null
) -> bool {
    curl, owns_curl := acquire_curl_handle(existing_curl);
    if !curl return false;
    defer if owns_curl curl_easy_cleanup(curl);

    curl_set_common_options(curl, url);
    curl_easy_setopt(curl, .NOBODY, 0);
    curl_easy_setopt(curl, .HTTPHEADER, headers);
    curl_easy_setopt(curl, .HEADERFUNCTION, ifx response_etag then etag_header_callback else null);
    curl_easy_setopt(curl, .HEADERDATA, response_etag);
    curl_easy_setopt(curl, .WRITEFUNCTION, download_write_callback);
    curl_easy_setopt(curl, .WRITEDATA, state);
    if range {
        curl_easy_setopt(curl, .RANGE, temp_c_string(range));
        curl_easy_setopt(curl, .ACCEPT_ENCODING, null);
    } else {
        curl_easy_setopt(curl, .RANGE, null);
        // Empty string tells libcurl to accept all supported encodings (e.g. gzip/deflate).
        curl_easy_setopt(curl, .ACCEPT_ENCODING, temp_c_string(""));
    }
    if show_progress {
        curl_easy_setopt(curl, .NOPROGRESS, 0);
        curl_easy_setopt(curl, .XFERINFOFUNCTION, download_progress_callback);
        curl_easy_setopt(curl, .XFERINFODATA, state);
    } else {
        curl_easy_setopt(curl, .NOPROGRESS, 1);
    }

    code := curl_easy_perform(curl);
    curl_easy_setopt(curl, .HTTPHEADER, null);
    curl_easy_setopt(curl, .HEADERFUNCTION, null);
    curl_easy_setopt(curl, .HEADERDATA, null);
    if show_progress && state.last_percent >= 0 print("\n");
    if code != .OK {
        if !range log_error("Download failed (%): %", to_string(curl_easy_strerror(code)), url);
        return false;
    }

    http_status_code: s64;
    curl_easy_getinfo(curl, .RESPONSE_CODE, *http_status_code);
    if status_code_out status_code_out.* = http_status_code;
    if range && http_status_code != HTTP_PARTIAL_CONTENT return false;
    return true;
}

download_file :: (url: string, destination: string, show_progress := true) -> bool {
    file, open_ok := file_open(destination, for_writing = true);
    if !open_ok {
        log_error("Failed to open '%' for writing.", destination);
        return false;
    }
    defer file_close(*file);

    state := Download_State.{file = *file};
    return http_get(url, *state, show_progress);
}

download_memory :: (url: string, show_progress := false, existing_curl: *CURL = null, range := "") -> bool, string {
    builder: String_Builder;
    state := Download_State.{builder = *builder};
    if !http_get(url, *state, show_progress, existing_curl, range) {
        reset(*builder);
        return false, "";
    }
    return true, builder_to_string(*builder);
}

etag_header_callback :: (buffer: *u8, count: u64, size: u64, user_data: *void) -> u64 #c_call {
    total_size := count * size;
    etag_out := cast(*string) user_data;
    line := string.{cast(s64) total_size, buffer};
    push_context {
        if line.count > 5 && equal_nocase(slice(line, 0, 5), "etag:") {
            value := trim(advance(line, 5));
            if value {
                free(etag_out.*);
                etag_out.* = copy_string(value);
            }
        }
    }
    return total_size;
}

prune_cache_prefix :: (cache_dir: string, prefix: string, keep_filename: string) {
    Prune_Data :: struct {
        prefix:        string;
        keep_filename: string;
    }
    visit_proc :: (info: *File_Visit_Info, data: *Prune_Data) {
        if begins_with(info.short_name, data.prefix) && info.short_name != data.keep_filename {
            file_delete(info.full_name);
        }
    }
    data := Prune_Data.{prefix, keep_filename};
    visit_files(cache_dir, false, *data, visit_proc);
}

// Downloads a remote manifest into memory using the OS cache directory.
// When immutable=true (content-addressed URL), a cache hit avoids any network request.
// Otherwise sends If-None-Match using a stored ETag and reuses the cached file on HTTP 304.
download_memory_cached :: (url: string, cache_filename: string, show_progress := false, immutable := false, prune_prefix := "") -> bool, string {
    cache_dir := default_cache_directory();
    defer free(cache_dir);
    cache_path := tprint("%/%", cache_dir, cache_filename);
    etag_path  := tprint("%.etag", cache_path);

    if immutable && file_exists(cache_path) {
        cached, read_ok := read_entire_file(cache_path, log_errors = false);
        if read_ok && cached.count > 0 return true, cached;
        free(cached);
    }

    stored_etag: string;
    defer free(stored_etag);
    headers: *curl_slist = null;
    defer if headers curl_slist_free_all(headers);

    if !immutable && file_exists(cache_path) && file_exists(etag_path) {
        raw_etag, etag_ok := read_entire_file(etag_path, log_errors = false);
        if etag_ok {
            stored_etag = raw_etag;
            trimmed := trim(stored_etag);
            if trimmed headers = curl_slist_append(headers, temp_c_string(tprint("If-None-Match: %", trimmed)));
        }
    }

    response_etag: string;
    defer free(response_etag);

    builder: String_Builder;
    state := Download_State.{builder = *builder};
    http_status_code: s64 = 0;
    if !http_get(url, *state, show_progress, headers = headers,
                 response_etag = ifx !immutable then *response_etag else null,
                 status_code_out = *http_status_code) {
        reset(*builder);
        return false, "";
    }

    if http_status_code == HTTP_NOT_MODIFIED {
        reset(*builder);
        cached, read_ok := read_entire_file(cache_path, log_errors = false);
        if read_ok && cached.count > 0 return true, cached;
        free(cached);
        ok, fresh := download_memory(url, show_progress);
        return ok, fresh;
    }

    data := builder_to_string(*builder);
    if data.count > 0 && make_directory_if_it_does_not_exist(cache_dir, recursive = true) {
        if prune_prefix prune_cache_prefix(cache_dir, prune_prefix, cache_filename);
        write_entire_file(cache_path, data);
        if !immutable && response_etag write_entire_file(etag_path, response_etag);
    }
    return true, data;
}

Parallel_Request :: struct {
    url:           string;
    range:         string;
    expected_size: s64;
    response:      string; // Populated when http_get_parallel is called without on_complete.
}

Parallel_Progress :: struct {
    done_bytes:   s64;
    total_bytes:  s64;
    last_percent: s64 = -1;
    show:         bool;
}

Parallel_Slot :: struct {
    curl:          *CURL;
    request_index: s64 = -1;
    builder:       String_Builder;
    progress:      *Parallel_Progress;
}

parallel_write_callback :: (contents: *u8, count: u64, size: u64, user_data: *void) -> u64 #c_call {
    total_size := count * size;
    slot := cast(*Parallel_Slot) user_data;
    push_context {
        append(*slot.builder, contents, cast(s64) total_size);
        progress := slot.progress;
        progress.done_bytes += cast(s64) total_size;
        if progress.show && progress.total_bytes > 0 {
            print_progress_bar(min(progress.done_bytes, progress.total_bytes), progress.total_bytes, *progress.last_percent);
        }
    }
    return total_size;
}

// Downloads multiple URLs/ranges concurrently on a single thread via curl_multi.
// When on_complete is non-null, invokes it as each transfer finishes and frees the
// buffer immediately; otherwise stores each response in requests[index].response.
http_get_parallel :: (
    requests:      [] Parallel_Request,
    on_complete:   (index: s64, data: string, user_data: *void) -> bool = null,
    user_data:     *void = null,
    show_progress  := true
) -> bool {
    if requests.count == 0 return true;
    init_http_client();

    multi := curl_multi_init();
    if !multi {
        log_error("Failed to initialize libcurl multi handle.");
        return false;
    }
    defer curl_multi_cleanup(multi);

    progress := Parallel_Progress.{show = show_progress};
    for requests progress.total_bytes += it.expected_size;
    defer if progress.show && progress.last_percent >= 0 print("\n");
    if progress.show && progress.total_bytes > 0 print_progress_bar(0, progress.total_bytes, *progress.last_percent);

    slot_count := min(HTTP_MAX_CONCURRENT, requests.count);
    slots: [HTTP_MAX_CONCURRENT] Parallel_Slot;
    defer for i: 0..slot_count-1 {
        if slots[i].curl {
            if slots[i].request_index >= 0 curl_multi_remove_handle(multi, slots[i].curl);
            curl_easy_cleanup(slots[i].curl);
        }
        reset(*slots[i].builder);
    }

    for i: 0..slot_count-1 {
        slots[i].curl = curl_easy_init();
        if !slots[i].curl {
            log_error("Failed to allocate libcurl handle for parallel download.");
            return false;
        }
        slots[i].progress = *progress;
    }

    next_index: s64 = 0;
    start_slot :: (multi: *CURLM, slot: *Parallel_Slot, requests: [] Parallel_Request, next_index: *s64) {
        idx := next_index.*;
        next_index.* += 1;
        req := requests[idx];

        slot.request_index = idx;
        reset(*slot.builder);
        curl_set_common_options(slot.curl, req.url);
        curl_easy_setopt(slot.curl, .NOBODY, 0);
        curl_easy_setopt(slot.curl, .NOPROGRESS, 1);
        curl_easy_setopt(slot.curl, .WRITEFUNCTION, parallel_write_callback);
        curl_easy_setopt(slot.curl, .WRITEDATA, slot);
        if req.range {
            curl_easy_setopt(slot.curl, .RANGE, temp_c_string(req.range));
            curl_easy_setopt(slot.curl, .ACCEPT_ENCODING, null);
        } else {
            curl_easy_setopt(slot.curl, .RANGE, null);
            curl_easy_setopt(slot.curl, .ACCEPT_ENCODING, temp_c_string(""));
        }
        curl_multi_add_handle(multi, slot.curl);
    }

    for i: 0..slot_count-1 start_slot(multi, *slots[i], requests, *next_index);

    completed: s64 = 0;
    while completed < requests.count {
        still_running: s32 = 0;
        mcode := curl_multi_perform(multi, *still_running);
        if mcode != .OK && mcode != .CALL_MULTI_PERFORM {
            log_error("Parallel download error (curl_multi_perform: %).", mcode);
            return false;
        }

        msgs_left: s32 = 0;
        while true {
            msg := curl_multi_info_read(multi, *msgs_left);
            if !msg break;
            if msg.msg != .DONE continue;

            slot: *Parallel_Slot = null;
            for i: 0..slot_count-1 if slots[i].curl == msg.easy_handle {
                slot = *slots[i];
                break;
            }
            if !slot continue;

            req_index := slot.request_index;
            req := *requests[req_index];
            result_code := msg.data.result;
            http_status_code: s64;
            curl_easy_getinfo(slot.curl, .RESPONSE_CODE, *http_status_code);

            curl_multi_remove_handle(multi, slot.curl);
            slot.request_index = -1;

            if result_code != .OK {
                if progress.show && progress.last_percent >= 0 { print("\n"); progress.last_percent = -1; }
                if !req.range log_error("Download failed (%): %", to_string(curl_easy_strerror(result_code)), req.url);
                return false;
            }
            if req.range && http_status_code != HTTP_PARTIAL_CONTENT return false;

            data := builder_to_string(*slot.builder);
            if on_complete {
                ok := on_complete(req_index, data, user_data);
                free(data);
                if !ok return false;
            } else {
                req.response = data;
            }

            completed += 1;
            if next_index < requests.count {
                start_slot(multi, slot, requests, *next_index);
                still_running += 1;
            }
        }

        if completed < requests.count && still_running > 0 {
            curl_multi_poll(multi, null, 0, 1000, null);
        }
    }

    return true;
}

fetch_remote_size :: (url: string) -> s64 {
    curl, owns_curl := acquire_curl_handle();
    if !curl return 0;
    defer if owns_curl curl_easy_cleanup(curl);

    curl_set_common_options(curl, url);
    curl_easy_setopt(curl, .RANGE, null);
    curl_easy_setopt(curl, .HTTPHEADER, null);
    curl_easy_setopt(curl, .HEADERFUNCTION, null);
    curl_easy_setopt(curl, .HEADERDATA, null);
    curl_easy_setopt(curl, .NOPROGRESS, 1);
    curl_easy_setopt(curl, .NOBODY, 1);
    if curl_easy_perform(curl) != .OK return 0;

    content_length: float64;
    curl_easy_getinfo(curl, .CONTENT_LENGTH_DOWNLOAD, *content_length);
    return ifx content_length > 0 cast(s64) content_length else 0;
}

// ============================================================================
// Bundled libarchive bindings and extraction helpers
// ============================================================================

#if OS == .WINDOWS {
    libarchive :: #library "lib/archive";
} else {
    libarchive :: #library "lib/libarchive";
}

Archive       :: struct {}
Archive_Entry :: struct {}

ARCHIVE_BUFFER_SIZE :: 65536;
ARCHIVE_EOF         :: 1;
ARCHIVE_OK          :: 0;
ARCHIVE_WARN        :: -20;

// libarchive file type masks (match POSIX S_IF* values).
AE_IFMT  :: 0xF000;
AE_IFLNK :: 0xA000;
AE_IFDIR :: 0x4000;

archive_read_new                :: () -> *Archive #foreign libarchive;
archive_read_support_filter_all :: (archive: *Archive) -> s32 #foreign libarchive;
archive_read_support_format_all :: (archive: *Archive) -> s32 #foreign libarchive;
archive_read_support_format_raw :: (archive: *Archive) -> s32 #foreign libarchive;
archive_read_open_filename      :: (archive: *Archive, filename: *u8, block_size: u64) -> s32 #foreign libarchive;
archive_read_open_filename_w    :: (archive: *Archive, filename: *u16, block_size: u64) -> s32 #foreign libarchive;
archive_read_open_memory        :: (archive: *Archive, buffer: *void, size: u64) -> s32 #foreign libarchive;
archive_read_next_header        :: (archive: *Archive, entry: **Archive_Entry) -> s32 #foreign libarchive;
archive_read_data               :: (archive: *Archive, buffer: *void, size: u64) -> s64 #foreign libarchive;
archive_read_free               :: (archive: *Archive) -> s32 #foreign libarchive;
archive_error_string            :: (archive: *Archive) -> *u8 #foreign libarchive;

archive_entry_pathname          :: (entry: *Archive_Entry) -> *u8 #foreign libarchive;
archive_entry_filetype          :: (entry: *Archive_Entry) -> u32 #foreign libarchive;
archive_entry_symlink           :: (entry: *Archive_Entry) -> *u8 #foreign libarchive;
archive_entry_perm              :: (entry: *Archive_Entry) -> u32 #foreign libarchive;

archive_open_reader :: (source: string, from_memory: bool, label: string, raw_format := false) -> *Archive {
    archive := archive_read_new();
    if !archive {
        log_error("Failed to allocate libarchive reader.");
        return null;
    }

    archive_read_support_filter_all(archive);
    if raw_format archive_read_support_format_raw(archive);
    else          archive_read_support_format_all(archive);

    status: s32;
    if from_memory {
        status = archive_read_open_memory(archive, source.data, cast(u64) source.count);
    } else {
        #if OS == .WINDOWS {
            wide_path, wide_ok := utf8_to_wide(source,, temp);
            if !wide_ok || !wide_path {
                log_error("Failed converting archive path '%' to UTF-16.", label);
                archive_read_free(archive);
                return null;
            }
            status = archive_read_open_filename_w(archive, wide_path, ARCHIVE_BUFFER_SIZE);
        } else {
            status = archive_read_open_filename(archive, temp_c_string(source), ARCHIVE_BUFFER_SIZE);
        }
    }

    if status != ARCHIVE_OK {
        log_error("Failed to open archive '%': %", label, to_string(archive_error_string(archive)));
        archive_read_free(archive);
        return null;
    }
    return archive;
}

normalize_archive_path :: (raw_path: string) -> string {
    normalized := copy_temporary_string(raw_path);
    path_overwrite_separators(normalized, "/");
    while begins_with(normalized, "./") normalized = advance(normalized, "./".count);
    while begins_with(normalized, "/")  normalized = advance(normalized, "/".count);
    return normalized;
}

archive_read_entry_to_memory :: (archive: *Archive, label: string) -> bool, string {
    builder: String_Builder;
    buffer: [ARCHIVE_BUFFER_SIZE] u8 = ---;
    while true {
        bytes_read := archive_read_data(archive, buffer.data, buffer.count);
        if bytes_read < 0 {
            log_error("Failed reading data from '%': %", label, to_string(archive_error_string(archive)));
            reset(*builder);
            return false, "";
        }
        if bytes_read == 0 break;
        append(*builder, buffer.data, bytes_read);
    }
    return true, builder_to_string(*builder);
}

archive_write_entry_to_file :: (archive: *Archive, destination: string, entry_name: string, archive_label: string, last_created_directory: *string = null) -> bool {
    ensure_parent_directory(destination, last_created_directory);
    output_file, open_ok := file_open(destination, for_writing = true);
    if !open_ok {
        log_error("Failed to create '%'.", destination);
        return false;
    }
    defer file_close(*output_file);

    buffer: [ARCHIVE_BUFFER_SIZE] u8 = ---;
    while true {
        bytes_read := archive_read_data(archive, buffer.data, buffer.count);
        if bytes_read < 0 {
            log_error("Failed reading entry '%' from '%': %", entry_name, archive_label, to_string(archive_error_string(archive)));
            return false;
        }
        if bytes_read == 0 break;
        if !file_write(*output_file, buffer.data, bytes_read) {
            log_error("Failed writing '%'.", destination);
            return false;
        }
    }
    return true;
}

archive_read_single_entry :: (archive_bytes: string, target_entry_name: string, label: string) -> bool, string {
    archive := archive_open_reader(archive_bytes, from_memory = true, label);
    if !archive return false, "";
    defer archive_read_free(archive);

    entry: *Archive_Entry;
    while true {
        status := archive_read_next_header(archive, *entry);
        if status == ARCHIVE_EOF break;
        if status < ARCHIVE_WARN {
            log_error("Archive read error in '%': %", label, to_string(archive_error_string(archive)));
            return false, "";
        }

        auto_release_temp();
        entry_name := normalize_archive_path(to_string(archive_entry_pathname(entry)));
        if entry_name == target_entry_name {
            ok, data := archive_read_entry_to_memory(archive, label);
            return ok, data;
        }
    }

    log_error("Entry '%' not found inside '%'.", target_entry_name, label);
    return false, "";
}

// Extracts an archive from a file path or in-memory buffer. When macos_sdk_name
// is non-null, locates the MacOSX*.sdk directory inside the archive and strips
// its prefix so SDK contents land directly in output_directory.
extract_archive :: (source: string, output_directory: string, from_memory := false, label := "", macos_sdk_name: *string = null) -> bool {
    archive_label := ifx label else source;
    archive := archive_open_reader(source, from_memory, archive_label);
    if !archive return false;
    defer archive_read_free(archive);

    make_directory_if_it_does_not_exist(output_directory, recursive = true);
    deferred_symlinks: [..] Deferred_Symlink;
    defer resolve_deferred_symlinks(deferred_symlinks);
    last_created_directory: string;
    defer free(last_created_directory);

    sdk_prefix: string;
    defer free(sdk_prefix);
    extracted_files := 0;

    entry: *Archive_Entry;
    while true {
        status := archive_read_next_header(archive, *entry);
        if status == ARCHIVE_EOF break;
        if status < ARCHIVE_WARN {
            log_error("Archive read error in '%': %", archive_label, to_string(archive_error_string(archive)));
            return false;
        }

        auto_release_temp();
        normalized := normalize_archive_path(to_string(archive_entry_pathname(entry)));
        if !normalized || contains(normalized, "..") continue;

        file_type := archive_entry_filetype(entry) & AE_IFMT;

        if macos_sdk_name {
            // Match the actual MacOSX*.sdk directory (skip versioned symlinks like MacOSX15.sdk).
            if !sdk_prefix && file_type == AE_IFDIR {
                for part: split(normalized, "/",, temp) {
                    if begins_with(part, "MacOSX") && ends_with(part, ".sdk") {
                        macos_sdk_name.* = copy_string(part);
                        prefix_length := (part.data - normalized.data) + part.count;
                        sdk_prefix = sprint("%/", slice(normalized, 0, prefix_length));
                        break;
                    }
                }
            }
            if !sdk_prefix || !begins_with(normalized, sdk_prefix) continue;
            normalized = advance(normalized, sdk_prefix.count);
            if !normalized continue;
        }

        destination := tprint("%/%", output_directory, normalized);
        if file_type == AE_IFDIR {
            make_directory_if_it_does_not_exist(destination, recursive = true);
        } else if file_type == AE_IFLNK {
            target := to_string(archive_entry_symlink(entry));
            if !target continue;
            write_symlink(target, destination, *deferred_symlinks, *last_created_directory);
            extracted_files += 1;
        } else {
            if !archive_write_entry_to_file(archive, destination, normalized, archive_label, *last_created_directory) return false;
            set_posix_permissions(destination, archive_entry_perm(entry));
            extracted_files += 1;
        }
    }

    if macos_sdk_name && (!macos_sdk_name.* || extracted_files == 0) {
        log_error("No MacOSX*.sdk directory found in package payload.");
        return false;
    }
    return true;
}

// ============================================================================
// Remote partial ZIP planner & parallel extractor (HTTP Range requests)
// ============================================================================

// ZIP End of Central Directory (EOCD), Central Directory, and Local File Header constants.
ZIP_EOCD_SIGNATURE                             :: 0x06054b50;
ZIP64_LOCATOR_SIGNATURE                        :: 0x07064b50;
ZIP64_EOCD_SIGNATURE                           :: 0x06064b50;
ZIP_CENTRAL_DIRECTORY_HEADER_SIGNATURE         :: 0x02014b50;
ZIP_LOCAL_HEADER_SIGNATURE                     :: 0x04034b50;

ZIP_EOCD_MIN_SIZE                              :: 22;
ZIP_MAX_COMMENT_SIZE                           :: 65535;
ZIP_MAX_TAIL_SIZE                              :: ZIP_EOCD_MIN_SIZE + ZIP_MAX_COMMENT_SIZE;
ZIP_EOCD_OFFSET_CENTRAL_DIRECTORY_SIZE         :: 12;
ZIP_EOCD_OFFSET_CENTRAL_DIRECTORY_OFFSET       :: 16;

ZIP64_LOCATOR_SIZE                             :: 20;
ZIP64_LOCATOR_OFFSET_EOCD                      :: 8;
ZIP64_EOCD_MIN_SIZE                            :: 56;
ZIP64_EOCD_OFFSET_CENTRAL_DIRECTORY_SIZE       :: 40;
ZIP64_EOCD_OFFSET_CENTRAL_DIRECTORY_OFFSET     :: 48;
ZIP64_EXTRA_TAG                                :: 0x0001;
ZIP64_SENTINEL_U32                             :: 0xFFFFFFFF;
ZIP_EXTRA_FIELD_HEADER_SIZE                    :: 4;

ZIP_CENTRAL_DIRECTORY_HEADER_SIZE              :: 46;
ZIP_CENTRAL_DIRECTORY_OFFSET_METHOD            :: 10;
ZIP_CENTRAL_DIRECTORY_OFFSET_COMPRESSED_SIZE   :: 20;
ZIP_CENTRAL_DIRECTORY_OFFSET_UNCOMPRESSED_SIZE :: 24;
ZIP_CENTRAL_DIRECTORY_OFFSET_NAME_LENGTH       :: 28;
ZIP_CENTRAL_DIRECTORY_OFFSET_EXTRA_LENGTH      :: 30;
ZIP_CENTRAL_DIRECTORY_OFFSET_COMMENT_LENGTH    :: 32;
ZIP_CENTRAL_DIRECTORY_OFFSET_EXTERNAL_ATTRIBUTES :: 38;
ZIP_CENTRAL_DIRECTORY_OFFSET_LOCAL_OFFSET      :: 42;

ZIP_LOCAL_HEADER_SIZE                          :: 30;
ZIP_LOCAL_OFFSET_NAME_LENGTH                   :: 26;
ZIP_LOCAL_OFFSET_EXTRA_LENGTH                  :: 28;
ZIP_LOCAL_EXTRA_SLACK                          :: 512;

ZIP_METHOD_STORED                              :: 0;
ZIP_METHOD_DEFLATE                             :: 8;
ZIP_UNIX_MODE_SHIFT                            :: 16;
ZIP_UNIX_MODE_MASK                             :: 0xFFFF;

ZIP_RANGE_MAX_GAP                              :: 64 * 1024;
ZIP_RANGE_MAX_BATCH                            :: 8 * 1024 * 1024;

Remote_Zip_Entry :: struct {
    output_path:         string; // Borrows directly from Remote_Zip_Plan.central_directory
    compression_method:  u16;
    compressed_size:     s64;
    uncompressed_size:   s64;
    local_header_offset: s64;
    end_offset:          s64;
    unix_mode:           u32;
}

Range_Batch :: struct {
    first_entry: s64;
    last_entry:  s64;
    byte_start:  s64;
    byte_end:    s64; // inclusive
}

Remote_Zip_Plan :: struct {
    file_size:            s64;
    total_download_bytes: s64;
    central_directory:    string;
    selected:             [..] Remote_Zip_Entry;
    batches:              [..] Range_Batch;
}

free_remote_zip_plan :: (plan: *Remote_Zip_Plan) {
    array_free(plan.batches);
    array_free(plan.selected);
    free(plan.central_directory);
    plan.* = .{};
}

// Inspects a remote ZIP's Central Directory via HTTP Range requests and selects
// only entries accepted by should_extract, coalescing nearby offsets into batches.
plan_remote_zip_partial :: (
    url:            string,
    known_size:     s64,
    label:          string,
    unwrap_root:    bool,
    should_extract: (path: string) -> (keep: bool, output_path: string),
    quiet           := false
) -> (bool, Remote_Zip_Plan) {
    plan: Remote_Zip_Plan;

    init_http_client();
    file_size := ifx known_size > 0 known_size else fetch_remote_size(url);
    if file_size < ZIP_EOCD_MIN_SIZE return false, plan;
    plan.file_size = file_size;

    fetch_range :: (start: s64, end: s64) -> bool, string #expand {
        ok, data := download_memory(`url, range = tprint("%-%", start, end));
        return ok, data;
    }

    // 1. Fetch ZIP tail to locate End of Central Directory.
    // If a manifest-supplied known_size disagrees with the server's actual Content-Length
    // (causing HTTP 416), fall back to a HEAD request to obtain the exact size.
    tail_length := min(file_size, ZIP_MAX_TAIL_SIZE);
    tail_ok, tail := fetch_range(file_size - tail_length, file_size - 1);
    if !tail_ok && known_size > 0 {
        actual_size := fetch_remote_size(url);
        if actual_size >= ZIP_EOCD_MIN_SIZE && actual_size != file_size {
            file_size = actual_size;
            plan.file_size = file_size;
            tail_length = min(file_size, ZIP_MAX_TAIL_SIZE);
            tail_ok, tail = fetch_range(file_size - tail_length, file_size - 1);
        }
    }
    if !tail_ok return false, plan;
    defer free(tail);

    eocd_position: s64 = -1;
    for < i: 0..tail.count-ZIP_EOCD_MIN_SIZE {
        if read_little_endian(u32, tail, i) == ZIP_EOCD_SIGNATURE {
            eocd_position = i;
            break;
        }
    }
    if eocd_position < 0 return false, plan;

    central_directory_size   := cast(s64) read_little_endian(u32, tail, eocd_position + ZIP_EOCD_OFFSET_CENTRAL_DIRECTORY_SIZE);
    central_directory_offset := cast(s64) read_little_endian(u32, tail, eocd_position + ZIP_EOCD_OFFSET_CENTRAL_DIRECTORY_OFFSET);

    // Handle ZIP64 EOCD if either 32-bit field is saturated.
    if central_directory_size == ZIP64_SENTINEL_U32 || central_directory_offset == ZIP64_SENTINEL_U32 {
        locator_position := eocd_position - ZIP64_LOCATOR_SIZE;
        if locator_position < 0 || read_little_endian(u32, tail, locator_position) != ZIP64_LOCATOR_SIGNATURE return false, plan;

        zip64_eocd_offset := cast(s64) read_little_endian(u64, tail, locator_position + ZIP64_LOCATOR_OFFSET_EOCD);
        zip64_ok, zip64_eocd := fetch_range(zip64_eocd_offset, zip64_eocd_offset + ZIP64_EOCD_MIN_SIZE - 1);
        defer free(zip64_eocd);
        if !zip64_ok || zip64_eocd.count < ZIP64_EOCD_MIN_SIZE || read_little_endian(u32, zip64_eocd, 0) != ZIP64_EOCD_SIGNATURE return false, plan;

        central_directory_size   = cast(s64) read_little_endian(u64, zip64_eocd, ZIP64_EOCD_OFFSET_CENTRAL_DIRECTORY_SIZE);
        central_directory_offset = cast(s64) read_little_endian(u64, zip64_eocd, ZIP64_EOCD_OFFSET_CENTRAL_DIRECTORY_OFFSET);
    }
    if central_directory_offset < 0 || central_directory_size <= 0 || central_directory_offset + central_directory_size > file_size return false, plan;

    // 2. Fetch and filter Central Directory entries (paths borrow directly from plan.central_directory).
    if !quiet print("Inspecting % archive index (%)...\n", label, format_megabytes(central_directory_size));
    directory_ok, central_directory := fetch_range(central_directory_offset, central_directory_offset + central_directory_size - 1);
    if !directory_ok return false, plan;
    plan.central_directory = central_directory;

    position: s64 = 0;
    while position + ZIP_CENTRAL_DIRECTORY_HEADER_SIZE <= central_directory.count {
        if read_little_endian(u32, central_directory, position) != ZIP_CENTRAL_DIRECTORY_HEADER_SIGNATURE break;
        compression_method  := read_little_endian(u16, central_directory, position + ZIP_CENTRAL_DIRECTORY_OFFSET_METHOD);
        compressed_size     := cast(s64) read_little_endian(u32, central_directory, position + ZIP_CENTRAL_DIRECTORY_OFFSET_COMPRESSED_SIZE);
        uncompressed_size   := cast(s64) read_little_endian(u32, central_directory, position + ZIP_CENTRAL_DIRECTORY_OFFSET_UNCOMPRESSED_SIZE);
        name_length         := cast(s64) read_little_endian(u16, central_directory, position + ZIP_CENTRAL_DIRECTORY_OFFSET_NAME_LENGTH);
        extra_length        := cast(s64) read_little_endian(u16, central_directory, position + ZIP_CENTRAL_DIRECTORY_OFFSET_EXTRA_LENGTH);
        comment_length      := cast(s64) read_little_endian(u16, central_directory, position + ZIP_CENTRAL_DIRECTORY_OFFSET_COMMENT_LENGTH);
        external_attributes := read_little_endian(u32, central_directory, position + ZIP_CENTRAL_DIRECTORY_OFFSET_EXTERNAL_ATTRIBUTES);
        local_header_offset := cast(s64) read_little_endian(u32, central_directory, position + ZIP_CENTRAL_DIRECTORY_OFFSET_LOCAL_OFFSET);

        entry_total_size := ZIP_CENTRAL_DIRECTORY_HEADER_SIZE + name_length + extra_length + comment_length;
        if position + entry_total_size > central_directory.count break;
        raw_name := slice(central_directory, position + ZIP_CENTRAL_DIRECTORY_HEADER_SIZE, name_length);
        extra    := slice(central_directory, position + ZIP_CENTRAL_DIRECTORY_HEADER_SIZE + name_length, extra_length);
        position += entry_total_size;

        // Normalize backslashes in place inside the owned central directory buffer.
        path_overwrite_separators(raw_name, "/");

        // Parse ZIP64 extra field when any 32-bit field is saturated.
        if uncompressed_size == ZIP64_SENTINEL_U32 || compressed_size == ZIP64_SENTINEL_U32 || local_header_offset == ZIP64_SENTINEL_U32 {
            extra_position: s64 = 0;
            while extra_position + ZIP_EXTRA_FIELD_HEADER_SIZE <= extra.count {
                tag                := read_little_endian(u16, extra, extra_position);
                extra_field_length := cast(s64) read_little_endian(u16, extra, extra_position + size_of(u16));
                extra_position += ZIP_EXTRA_FIELD_HEADER_SIZE;
                if extra_position + extra_field_length > extra.count break;
                if tag == ZIP64_EXTRA_TAG {
                    zip64_position := extra_position;
                    zip64_end      := extra_position + extra_field_length;
                    if uncompressed_size == ZIP64_SENTINEL_U32 && zip64_position + size_of(u64) <= zip64_end {
                        uncompressed_size = cast(s64) read_little_endian(u64, extra, zip64_position);
                        zip64_position += size_of(u64);
                    }
                    if compressed_size == ZIP64_SENTINEL_U32 && zip64_position + size_of(u64) <= zip64_end {
                        compressed_size = cast(s64) read_little_endian(u64, extra, zip64_position);
                        zip64_position += size_of(u64);
                    }
                    if local_header_offset == ZIP64_SENTINEL_U32 && zip64_position + size_of(u64) <= zip64_end {
                        local_header_offset = cast(s64) read_little_endian(u64, extra, zip64_position);
                        zip64_position += size_of(u64);
                    }
                    break;
                }
                extra_position += extra_field_length;
            }
        }

        relative_path := raw_name;
        if unwrap_root {
            has_slash, _, stripped := split_from_left(raw_name, #char "/");
            if !has_slash continue;
            relative_path = stripped;
        }
        while begins_with(relative_path, "/") relative_path = advance(relative_path, 1);
        if !relative_path || ends_with(relative_path, "/") || contains(relative_path, "..") continue;
        if compression_method != ZIP_METHOD_STORED && compression_method != ZIP_METHOD_DEFLATE continue;

        keep, output_path := should_extract(relative_path);
        if !keep || !output_path continue;

        end_offset := min(file_size - 1, local_header_offset + ZIP_LOCAL_HEADER_SIZE + name_length + extra_length + compressed_size + ZIP_LOCAL_EXTRA_SLACK);
        unix_mode  := (external_attributes >> ZIP_UNIX_MODE_SHIFT) & ZIP_UNIX_MODE_MASK;
        array_add(*plan.selected, .{output_path, compression_method, compressed_size, uncompressed_size, local_header_offset, end_offset, unix_mode});
    }
    if plan.selected.count == 0 {
        free_remote_zip_plan(*plan);
        return false, .{};
    }

    // 3. Sort by offset and coalesce nearby entries into batched HTTP Range requests.
    quick_sort(plan.selected, entry => entry.local_header_offset);

    for entry, index: plan.selected {
        if plan.batches.count > 0 {
            last := *plan.batches[plan.batches.count - 1];
            gap := entry.local_header_offset - last.byte_end - 1;
            merged_end := max(last.byte_end, entry.end_offset);
            if gap <= ZIP_RANGE_MAX_GAP && (merged_end - last.byte_start + 1) <= ZIP_RANGE_MAX_BATCH {
                last.last_entry = index;
                last.byte_end   = merged_end;
                continue;
            }
        }
        array_add(*plan.batches, .{index, index, entry.local_header_offset, entry.end_offset});
    }

    for plan.batches plan.total_download_bytes += (it.byte_end - it.byte_start + 1);
    return true, plan;
}

download_and_extract_remote_zip_partial :: (
    url:                   string,
    plan:                  *Remote_Zip_Plan,
    label:                 string,
    destination_directory: string,
    staging_tag:           string,
    lowercase_filenames    := false,
    use_staging            := true,
    extracted_count:       *int = null
) -> bool {
    print("Downloading % % files (% in % range requests, skipping %)...\n",
          plan.selected.count, label, format_megabytes(plan.total_download_bytes), plan.batches.count,
          format_megabytes(max(cast(s64) 0, plan.file_size - plan.total_download_bytes)));

    staging_directory: string;
    if use_staging {
        staging_directory = create_staging_directory(destination_directory, staging_tag);
    }
    defer if use_staging free(staging_directory);
    defer if use_staging && file_exists(staging_directory) delete_directory(staging_directory);

    target_directory := ifx use_staging staging_directory else destination_directory;
    make_directory_if_it_does_not_exist(target_directory, recursive = true);

    requests := NewArray(plan.batches.count, Parallel_Request);
    defer {
        for requests free(it.range);
        array_free(requests);
    }
    for batch, idx: plan.batches {
        requests[idx] = .{
            url           = url,
            range         = sprint("%-%", batch.byte_start, batch.byte_end),
            expected_size = batch.byte_end - batch.byte_start + 1,
        };
    }

    Extract_Context :: struct {
        plan:                   *Remote_Zip_Plan;
        label:                  string;
        target_directory:       string;
        lowercase_filenames:    bool;
        deferred_symlinks:      [..] Deferred_Symlink;
        last_created_directory: string;
        count:                  int;
    }

    ctx := Extract_Context.{
        plan                = plan,
        label               = label,
        target_directory    = target_directory,
        lowercase_filenames = lowercase_filenames,
    };
    defer free(ctx.last_created_directory);

    on_batch_complete :: (batch_index: s64, chunk: string, user_data: *void) -> bool {
        ctx := cast(*Extract_Context) user_data;
        batch := ctx.plan.batches[batch_index];

        for i: batch.first_entry..batch.last_entry {
            auto_release_temp();
            entry := ctx.plan.selected[i];
            relative_offset := entry.local_header_offset - batch.byte_start;
            if relative_offset < 0 || relative_offset + ZIP_LOCAL_HEADER_SIZE > chunk.count {
                log_error("Truncated local ZIP header for '%' in %.", entry.output_path, ctx.label);
                return false;
            }
            if read_little_endian(u32, chunk, relative_offset) != ZIP_LOCAL_HEADER_SIGNATURE {
                log_error("Invalid local ZIP header for '%' in %.", entry.output_path, ctx.label);
                return false;
            }

            local_name_length  := cast(s64) read_little_endian(u16, chunk, relative_offset + ZIP_LOCAL_OFFSET_NAME_LENGTH);
            local_extra_length := cast(s64) read_little_endian(u16, chunk, relative_offset + ZIP_LOCAL_OFFSET_EXTRA_LENGTH);
            data_offset := relative_offset + ZIP_LOCAL_HEADER_SIZE + local_name_length + local_extra_length;
            if data_offset + entry.compressed_size > chunk.count {
                log_error("Truncated ZIP payload for '%' in %.", entry.output_path, ctx.label);
                return false;
            }

            payload: string;
            allocated_payload := false;
            if entry.uncompressed_size > 0 {
                if entry.compression_method == ZIP_METHOD_STORED {
                    payload = slice(chunk, data_offset, entry.uncompressed_size);
                } else {
                    output_buffer := alloc(entry.uncompressed_size);
                    decoded := stbi_zlib_decode_noheader_buffer(
                        output_buffer,
                        cast(s32) entry.uncompressed_size,
                        chunk.data + data_offset,
                        cast(s32) entry.compressed_size,
                    );
                    if decoded != cast(s32) entry.uncompressed_size {
                        free(output_buffer);
                        log_error("Failed decompressing '%' in %.", entry.output_path, ctx.label);
                        return false;
                    }
                    payload = string.{entry.uncompressed_size, output_buffer};
                    allocated_payload = true;
                }
            }
            defer if allocated_payload free(payload);

            if ctx.lowercase_filenames {
                lowercase_name := to_lower_copy(entry.output_path,, temp);
                destination := tprint("%/%", ctx.target_directory, lowercase_name);
                ensure_parent_directory(destination, *ctx.last_created_directory);
                if !write_entire_file(destination, payload) {
                    log_error("Failed to write '%'.", destination);
                    return false;
                }
                if entry.output_path != lowercase_name {
                    create_posix_symlink(lowercase_name, tprint("%/%", ctx.target_directory, entry.output_path));
                }
            } else {
                destination := tprint("%/%", ctx.target_directory, entry.output_path);
                if (entry.unix_mode & AE_IFMT) == AE_IFLNK {
                    write_symlink(payload, destination, *ctx.deferred_symlinks, *ctx.last_created_directory);
                } else {
                    ensure_parent_directory(destination, *ctx.last_created_directory);
                    if !write_entire_file(destination, payload) {
                        log_error("Failed to write '%'.", destination);
                        return false;
                    }
                    set_posix_permissions(destination, entry.unix_mode);
                }
            }
            ctx.count += 1;
        }
        return true;
    }

    ok := http_get_parallel(requests, on_batch_complete, *ctx, show_progress = true);
    resolve_deferred_symlinks(ctx.deferred_symlinks);
    if !ok return false;

    if extracted_count extracted_count.* += ctx.count;
    if use_staging return commit_staging_directory(staging_directory, destination_directory);
    return true;
}

// ============================================================================
// macOS SDK installer (Apple Software Update catalog -> XAR -> PBZX -> CPIO)
// ============================================================================

PBZX_MAGIC                        :: "pbzx";
PBZX_HEADER_SIZE                  :: 12; // 4-byte magic + 8-byte flags
PBZX_CHUNK_HEADER_SIZE            :: 16; // 8-byte uncompressed size + 8-byte compressed size
PBZX_CHUNK_COMPRESSED_SIZE_OFFSET :: 8;
XZ_MAGIC                          :: "\xFD7zXZ\x00";
MACOS_MIN_SDK_PACKAGE_SIZE        :: 1_000_000;
MACOS_SDK_PACKAGE_FILENAME        :: "CLTools_macOSNMOS_SDK.pkg";
MACOS_PRODUCT_LOOKBACK_BYTES      :: 16 * 1024;
MACOS_POST_DATE_LOOKAHEAD_BYTES   :: 16 * 1024;
MACOS_DATE_PREFIX_LENGTH          :: 10; // "YYYY-MM-DD"

// String slices except clt_version borrow directly from catalog_xml.
MacOS_SDK_Package :: struct {
    product_id:    string;
    clt_version:   string;
    major_version: s32;
    minor_version: s32;
    post_date:     string;
    filename:      string;
    url:           string;
    size:          s64;
}

unpack_pbzx :: (payload: string) -> bool, string {
    if payload.count < PBZX_HEADER_SIZE || !begins_with(payload, PBZX_MAGIC) {
        log_error("macOS SDK Payload is not in pbzx format.");
        return false, "";
    }

    // Pre-pass: validate chunk framing and sum total uncompressed size so we allocate
    // a single exact output buffer instead of copying hundreds of MB through String_Builders.
    total_uncompressed_size: s64 = 0;
    position: s64 = PBZX_HEADER_SIZE;
    while position + PBZX_CHUNK_HEADER_SIZE <= payload.count {
        uncompressed_size := cast(s64) read_big_endian(u64, payload, position);
        compressed_size   := cast(s64) read_big_endian(u64, payload, position + PBZX_CHUNK_COMPRESSED_SIZE_OFFSET);
        position += PBZX_CHUNK_HEADER_SIZE;
        if uncompressed_size < 0 || compressed_size < 0 || position + compressed_size > payload.count {
            log_error("Truncated pbzx chunk at offset %.", position);
            return false, "";
        }
        total_uncompressed_size += uncompressed_size;
        position += compressed_size;
    }
    if total_uncompressed_size <= 0 {
        log_error("macOS SDK pbzx payload is empty.");
        return false, "";
    }

    output := string.{total_uncompressed_size, alloc(total_uncompressed_size)};
    write_offset: s64 = 0;
    position = PBZX_HEADER_SIZE;

    while position + PBZX_CHUNK_HEADER_SIZE <= payload.count {
        uncompressed_size := cast(s64) read_big_endian(u64, payload, position);
        compressed_size   := cast(s64) read_big_endian(u64, payload, position + PBZX_CHUNK_COMPRESSED_SIZE_OFFSET);
        position += PBZX_CHUNK_HEADER_SIZE;

        chunk := slice(payload, position, compressed_size);
        position += compressed_size;

        if compressed_size == uncompressed_size && !begins_with(chunk, XZ_MAGIC) {
            memcpy(output.data + write_offset, chunk.data, compressed_size);
            write_offset += compressed_size;
        } else {
            archive := archive_open_reader(chunk, from_memory = true, "pbzx chunk", raw_format = true);
            if !archive {
                free(output);
                return false, "";
            }
            defer archive_read_free(archive);

            entry: *Archive_Entry;
            if archive_read_next_header(archive, *entry) < ARCHIVE_WARN {
                log_error("Failed reading pbzx chunk header: %", to_string(archive_error_string(archive)));
                free(output);
                return false, "";
            }

            remaining := uncompressed_size;
            while remaining > 0 {
                bytes_read := archive_read_data(archive, output.data + write_offset, cast(u64) remaining);
                if bytes_read < 0 {
                    log_error("Failed decompressing pbzx chunk: %", to_string(archive_error_string(archive)));
                    free(output);
                    return false, "";
                }
                if bytes_read == 0 break;
                write_offset += bytes_read;
                remaining    -= bytes_read;
            }
        }
    }

    output.count = write_offset;
    return true, output;
}

macos_package_is_newer :: (a: MacOS_SDK_Package, b: MacOS_SDK_Package) -> bool {
    if a.major_version != b.major_version return a.major_version > b.major_version;
    if a.minor_version != b.minor_version return a.minor_version > b.minor_version;
    return compare(a.post_date, b.post_date) > 0;
}

macos_package_matches_version :: (package: MacOS_SDK_Package, version: string) -> bool {
    if !version return true;
    if package.clt_version || package.product_id {
        if package.clt_version && (package.clt_version == version || begins_with(package.clt_version, tprint("%.", version))) return true;
        if package.product_id && contains_nocase(package.product_id, version) return true;
        return false;
    }
    return contains_nocase(package.url, version);
}

find_macos_sdk_packages :: (catalog_xml: string) -> [..] MacOS_SDK_Package {
    Candidate :: struct {
        package:             MacOS_SDK_Package;
        server_metadata_url: string;
        is_beta:             bool;
    }

    candidates: [..] Candidate;
    defer array_free(candidates);

    position: s64 = 0;
    while position < catalog_xml.count {
        url_position := find_substring(catalog_xml, MACOS_SDK_PACKAGE_FILENAME, position);
        if url_position < 0 break;

        lookback_start   := max(cast(s64) 0, url_position - MACOS_PRODUCT_LOOKBACK_BYTES);
        lookback_slice   := slice(catalog_xml, lookback_start, url_position - lookback_start);
        lookahead_length := min(catalog_xml.count - url_position, MACOS_POST_DATE_LOOKAHEAD_BYTES);
        lookahead_slice  := slice(catalog_xml, url_position, lookahead_length);

        relative_start_tag := find_index_from_right(lookback_slice, "<string>");
        relative_end_tag   := find_substring(lookahead_slice, "</string>");
        if relative_start_tag < 0 || relative_end_tag < 0 {
            position = url_position + MACOS_SDK_PACKAGE_FILENAME.count;
            continue;
        }
        position = url_position + relative_end_tag + "</string>".count;

        url_start := lookback_start + relative_start_tag + "<string>".count;
        url := slice(catalog_xml, url_start, (url_position - url_start) + relative_end_tag);
        filename := path_filename(url);
        if filename != MACOS_SDK_PACKAGE_FILENAME continue;

        relative_dict_start := find_index_from_right(lookback_slice, "<dict>");
        relative_dict_end   := find_substring(lookahead_slice, "</dict>");
        if relative_dict_start < 0 || relative_dict_end < 0 continue;

        dict_start := lookback_start + relative_dict_start;
        dict_slice := slice(catalog_xml, dict_start, (url_position - dict_start) + relative_dict_end);
        has_size_key, after_size_key := contains(dict_slice, "<key>Size</key>");
        if !has_size_key continue;
        has_size_int, size_text := xml_extract_tag(after_size_key, "integer");
        size := ifx has_size_int string_to_int(size_text) else 0;
        if size < MACOS_MIN_SDK_PACKAGE_SIZE continue;

        candidate := Candidate.{package = .{filename = filename, url = url, size = size}};

        // Extract product ID, PostDate, and ServerMetadataURL (.smd) from the enclosing product entry.
        relative_smd_key := find_index_from_right(lookback_slice, "<key>ServerMetadataURL</key>");
        if relative_smd_key >= 0 {
            _, candidate.server_metadata_url = xml_extract_tag(advance(lookback_slice, relative_smd_key), "string");
            before_smd_key := slice(lookback_slice, 0, relative_smd_key);
            key_close := find_index_from_right(before_smd_key, "</key>");
            if key_close >= 0 {
                key_open := find_index_from_right(slice(before_smd_key, 0, key_close), "<key>");
                if key_open >= 0 {
                    candidate.package.product_id = slice(before_smd_key, key_open + "<key>".count, key_close - (key_open + "<key>".count));
                }
            }
        }

        relative_post_key := find_substring(lookahead_slice, "<key>PostDate</key>");
        if relative_post_key >= 0 {
            has_date, raw_date := xml_extract_tag(advance(lookahead_slice, relative_post_key), "date");
            if has_date candidate.package.post_date = slice(raw_date, 0, min(raw_date.count, MACOS_DATE_PREFIX_LENGTH));
        }

        array_add(*candidates, candidate);
    }

    // Fetch all tiny (~1.4 KB) .smd metadata files concurrently to get CLT versions and skip betas.
    smd_requests: [..] Parallel_Request;
    smd_indices:  [..] s64;
    defer {
        for smd_requests free(it.response);
        array_free(smd_requests);
        array_free(smd_indices);
    }
    for candidates if it.server_metadata_url {
        array_add(*smd_requests, .{url = it.server_metadata_url});
        array_add(*smd_indices, it_index);
    }

    if http_get_parallel(smd_requests, show_progress = false) {
        for smd_requests {
            auto_release_temp();
            candidate := *candidates[smd_indices[it_index]];
            smd_xml := it.response;
            has_title_key, after_title := contains(smd_xml, "<key>title</key>");
            if has_title_key {
                has_title, title := xml_extract_tag(after_title, "string");
                if has_title && contains_nocase(title, "beta") {
                    candidate.is_beta = true;
                    continue;
                }
            }
            has_version_key, after_version := contains(smd_xml, "<key>CFBundleShortVersionString</key>");
            if has_version_key {
                has_version, clt_version := xml_extract_tag(after_version, "string");
                if has_version {
                    candidate.package.clt_version = copy_string(clt_version);
                    major, major_ok, after_major := string_to_int(clt_version);
                    if major_ok candidate.package.major_version = cast(s32) major;
                    if begins_with(after_major, ".") {
                        minor, minor_ok := string_to_int(advance(after_major, 1));
                        if minor_ok candidate.package.minor_version = cast(s32) minor;
                    }
                }
            }
        }
    }

    // Keep only the newest non-beta release per CLT major version so the list stays concise.
    packages: [..] MacOS_SDK_Package;
    for candidate: candidates {
        if candidate.is_beta continue;
        package := candidate.package;
        replaced := false;
        for * existing: packages {
            same_major := package.major_version > 0 && existing.major_version == package.major_version;
            if existing.url == package.url || same_major {
                if macos_package_is_newer(package, existing.*) existing.* = package;
                replaced = true;
                break;
            }
        }
        if !replaced array_add(*packages, package);
    }

    quick_sort(packages, (a, b) => ifx macos_package_is_newer(a, b) then -1 else ifx macos_package_is_newer(b, a) then 1 else 0);
    return packages;
}

install_macos_sdk :: (output_directory: string, list_only: bool, version: string) -> bool {
    print("Querying Apple Software Update catalog...\n");
    catalog_ok, catalog_xml := download_memory_cached(APPLE_SUCATALOG_URL, "apple_sucatalog.plist");
    if !catalog_ok return false;
    defer free(catalog_xml);

    packages := find_macos_sdk_packages(catalog_xml);
    if packages.count == 0 {
        log_error("No macOS SDK packages found in Apple's catalog.");
        return false;
    }

    selected: MacOS_SDK_Package;
    for packages if macos_package_matches_version(it, version) {
        selected = it;
        break;
    }
    if !selected.url {
        log_error("No macOS SDK package matching -version '%' found in Apple's catalog.", version);
        return false;
    }

    label :: (package: MacOS_SDK_Package) -> string {
        if package.clt_version return tprint("CLT %", package.clt_version);
        return ifx package.product_id else package.filename;
    }

    if list_only {
        print("Available macOS SDKs (Apple Command Line Tools):\n");
        for packages {
            if version && !macos_package_matches_version(it, version) continue;
            tag := ifx it.url == selected.url && !version " [default]" else "";
            print("  %  (%, %, %)%\n",
                  label(it),
                  ifx it.product_id else it.filename,
                  ifx it.post_date else "unknown date",
                  format_megabytes(it.size),
                  tag);
        }
        print("Selected macOS SDK: % (%)\n", label(selected), format_megabytes(selected.size));
        return true;
    }

    print("Downloading macOS SDK % (%, %)...\n", label(selected), selected.filename, format_megabytes(selected.size));
    package_ok, package_bytes := download_memory(selected.url, show_progress = true);
    if !package_ok return false;

    print("Extracting macOS SDK to %...\n", output_directory);
    payload_ok, payload := archive_read_single_entry(package_bytes, "Payload", selected.filename);
    free(package_bytes);
    if !payload_ok return false;

    pbzx_ok, cpio := unpack_pbzx(payload);
    free(payload);
    if !pbzx_ok return false;
    defer free(cpio);

    staging_directory := create_staging_directory(output_directory, "macos");
    defer free(staging_directory);
    defer if file_exists(staging_directory) delete_directory(staging_directory);

    sdk_name: string;
    if !extract_archive(cpio, staging_directory, from_memory = true, label = selected.filename, macos_sdk_name = *sdk_name) return false;

    if !file_exists(tprint("%/usr/lib/libSystem.tbd", staging_directory)) {
        log_error("Extracted macOS SDK is missing usr/lib/libSystem.tbd.");
        return false;
    }
    if !commit_staging_directory(staging_directory, output_directory) return false;

    print("Installed % to %\n", sdk_name, output_directory);
    return true;
}

// ============================================================================
// Pure-Jai CFBF / MSI / CAB readers for Windows SDK
// ============================================================================

CFBF_MAGIC                           :: "\xD0\xCF\x11\xE0\xA1\xB1\x1A\xE1";
CFBF_MIN_HEADER_SIZE                 :: 512;
CFBF_MIN_SECTOR_SHIFT                :: 9;
CFBF_MAX_SECTOR_SHIFT                :: 16;
CFBF_MAX_MINI_SECTOR_SHIFT           :: 12;
CFBF_V4_MAJOR_VERSION                :: 4;
CFBF_OFFSET_MAJOR_VERSION            :: 26;
CFBF_OFFSET_SECTOR_SHIFT             :: 30;
CFBF_OFFSET_MINI_SECTOR_SHIFT        :: 32;
CFBF_OFFSET_FIRST_DIRECTORY_SECTOR   :: 48;
CFBF_OFFSET_MINI_CUTOFF              :: 56;
CFBF_OFFSET_FIRST_MINIFAT_SECTOR     :: 60;
CFBF_OFFSET_FIRST_DIFAT_SECTOR       :: 68;
CFBF_OFFSET_DIFAT_COUNT              :: 72;
CFBF_OFFSET_HEADER_DIFAT             :: 76;
CFBF_HEADER_DIFAT_COUNT              :: 109;
CFBF_DIRECTORY_ENTRY_SIZE            :: 128;
CFBF_DIRECTORY_MAX_NAME_BYTES        :: 64;
CFBF_DIRECTORY_OFFSET_NAME_LENGTH    :: 64;
CFBF_DIRECTORY_OFFSET_OBJECT_TYPE    :: 66;
CFBF_DIRECTORY_OFFSET_START_SECTOR   :: 116;
CFBF_DIRECTORY_OFFSET_STREAM_SIZE    :: 120;
CFBF_DIRECTORY_OFFSET_STREAM_SIZE_HIGH :: 124;
CFBF_OBJECT_STREAM                   :: 2;
CFBF_MAX_REGULAR_SECTOR              :: 0xFFFFFFFC;
CFBF_END_OF_CHAIN                    :: 0xFFFFFFFE;

MSI_BASE64                           :: "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz._";
MSI_NAME_DOUBLE_CHAR_BASE            :: 0x3800;
MSI_NAME_SINGLE_CHAR_BASE            :: 0x4800;
MSI_NAME_TABLE_PREFIX                :: 0x4840;
MSI_BASE64_MASK                      :: 0x3F;
MSI_BASE64_BITS                      :: 6;
MSI_ASCII_LIMIT                      :: 128;

MSI_STRING_POOL_HEADER_SIZE          :: 4;
MSI_STRING_POOL_ENTRY_SIZE           :: 4;
MSI_STRING_POOL_FLAGS_OFFSET         :: 2;
MSI_STRING_POOL_3BYTE_FLAG           :: 0x8000;
MSI_STRING_ID_SHORT_SIZE             :: 2;
MSI_STRING_ID_LONG_SIZE              :: 3;
MSI_STRING_ID_HIGH_BYTE_SHIFT        :: 16;
MSI_INT16_BIAS                       :: 0x8000;
MSI_INT32_BIAS                       :: 0x80000000;
MSI_COLUMN_STRING_FLAG               :: 0x0800;
MSI_COLUMN_BINARY_FLAG               :: 0x0100;
MSI_COLUMN_SIZE_MASK                 :: 0xFF;
MSI_MAX_DIRECTORY_DEPTH              :: 32;

cfbf_decode_msi_name :: (utf16_bytes: string) -> string {
    // MSI OLE directory entries pack table names into UTF-16 code units in [0x3800..0x4840].
    builder: String_Builder;
    code_unit_count := utf16_bytes.count / size_of(u16);
    for i: 0..code_unit_count-1 {
        code_unit := read_little_endian(u16, utf16_bytes, i * size_of(u16));
        if code_unit == 0 break;
        if code_unit == MSI_NAME_TABLE_PREFIX {
            append(*builder, "!");
        } else if code_unit >= MSI_NAME_DOUBLE_CHAR_BASE && code_unit < MSI_NAME_SINGLE_CHAR_BASE {
            packed := code_unit - MSI_NAME_DOUBLE_CHAR_BASE;
            append(*builder, MSI_BASE64[packed & MSI_BASE64_MASK]);
            append(*builder, MSI_BASE64[(packed >> MSI_BASE64_BITS) & MSI_BASE64_MASK]);
        } else if code_unit >= MSI_NAME_SINGLE_CHAR_BASE && code_unit < MSI_NAME_TABLE_PREFIX {
            append(*builder, MSI_BASE64[code_unit - MSI_NAME_SINGLE_CHAR_BASE]);
        } else if code_unit < MSI_ASCII_LIMIT {
            append(*builder, cast(u8) code_unit);
        }
    }
    return builder_to_string(*builder);
}

cfbf_read_chain :: (backing: string, fat: [] u32, start_sector: u32, stride: s64, total_length: s64 = -1) -> string {
    builder: String_Builder;
    sector := start_sector;
    remaining := total_length;
    guard := 0;
    while sector < cast(u32) fat.count && sector < CFBF_MAX_REGULAR_SECTOR && guard < fat.count {
        guard += 1;
        offset := cast(s64) sector * stride;
        if offset + stride > backing.count break;
        to_copy := ifx total_length >= 0 min(remaining, stride) else stride;
        append(*builder, backing.data + offset, to_copy);
        if total_length >= 0 {
            remaining -= to_copy;
            if remaining <= 0 break;
        }
        sector = fat[sector];
    }
    return builder_to_string(*builder);
}

// Extract all named streams from a CFBF (.msi) file into a map: decoded_name -> bytes.
// Allocates in context.allocator (caller uses temp storage for bulk cleanup).
cfbf_read_streams :: (msi_bytes: string) -> bool, Table(string, string) {
    streams: Table(string, string);
    if msi_bytes.count < CFBF_MIN_HEADER_SIZE || !begins_with(msi_bytes, CFBF_MAGIC) {
        log_error("File is not a valid OLE Compound File (.msi).");
        return false, streams;
    }

    major_version     := read_little_endian(u16, msi_bytes, CFBF_OFFSET_MAJOR_VERSION);
    sector_shift      := read_little_endian(u16, msi_bytes, CFBF_OFFSET_SECTOR_SHIFT);
    mini_sector_shift := read_little_endian(u16, msi_bytes, CFBF_OFFSET_MINI_SECTOR_SHIFT);
    if sector_shift < CFBF_MIN_SECTOR_SHIFT || sector_shift > CFBF_MAX_SECTOR_SHIFT || mini_sector_shift > CFBF_MAX_MINI_SECTOR_SHIFT {
        return false, streams;
    }

    sector_size            := (cast(s64) 1) << sector_shift;
    mini_sector_size       := (cast(s64) 1) << mini_sector_shift;
    first_directory_sector := read_little_endian(u32, msi_bytes, CFBF_OFFSET_FIRST_DIRECTORY_SECTOR);
    mini_cutoff            := cast(s64) read_little_endian(u32, msi_bytes, CFBF_OFFSET_MINI_CUTOFF);
    first_minifat_sector   := read_little_endian(u32, msi_bytes, CFBF_OFFSET_FIRST_MINIFAT_SECTOR);
    first_difat_sector     := read_little_endian(u32, msi_bytes, CFBF_OFFSET_FIRST_DIFAT_SECTOR);
    difat_count            := cast(s64) read_little_endian(u32, msi_bytes, CFBF_OFFSET_DIFAT_COUNT);
    if msi_bytes.count < sector_size return false, streams;

    // Sector 0 begins immediately after the header sector.
    sector_data := advance(msi_bytes, sector_size);
    entries_per_sector := sector_size / size_of(u32);

    // 1. Collect FAT sector indices from header DIFAT entries + chained DIFAT sectors.
    fat_sectors: [..] u32;
    for i: 0..CFBF_HEADER_DIFAT_COUNT-1 {
        sector := read_little_endian(u32, msi_bytes, CFBF_OFFSET_HEADER_DIFAT + i * size_of(u32));
        if sector < CFBF_END_OF_CHAIN array_add(*fat_sectors, sector);
    }
    difat_sector := first_difat_sector;
    for _: 0..difat_count-1 {
        if difat_sector >= CFBF_MAX_REGULAR_SECTOR break;
        offset := cast(s64) difat_sector * sector_size;
        if offset + sector_size > sector_data.count break;
        for i: 0..entries_per_sector-2 {
            sector := read_little_endian(u32, sector_data, offset + i * size_of(u32));
            if sector < CFBF_END_OF_CHAIN array_add(*fat_sectors, sector);
        }
        difat_sector = read_little_endian(u32, sector_data, offset + (entries_per_sector - 1) * size_of(u32));
    }

    // 2. Build FAT and Mini-FAT tables.
    fat: [..] u32;
    array_reserve(*fat, fat_sectors.count * entries_per_sector);
    for fat_sector: fat_sectors {
        offset := cast(s64) fat_sector * sector_size;
        if offset + sector_size > sector_data.count break;
        for i: 0..entries_per_sector-1 {
            array_add(*fat, read_little_endian(u32, sector_data, offset + i * size_of(u32)));
        }
    }

    minifat: [..] u32;
    if first_minifat_sector < CFBF_MAX_REGULAR_SECTOR {
        minifat_raw := cfbf_read_chain(sector_data, fat, first_minifat_sector, sector_size);
        for i: 0..(minifat_raw.count / size_of(u32))-1 {
            array_add(*minifat, read_little_endian(u32, minifat_raw, i * size_of(u32)));
        }
    }

    // 3. Read directory stream (128 bytes/entry); entry 0 is Root owning the Mini-stream.
    directory_raw := cfbf_read_chain(sector_data, fat, first_directory_sector, sector_size);
    if directory_raw.count < CFBF_DIRECTORY_ENTRY_SIZE return false, streams;

    root_start := read_little_endian(u32, directory_raw, CFBF_DIRECTORY_OFFSET_START_SECTOR);
    root_size  := cast(s64) read_little_endian(u32, directory_raw, CFBF_DIRECTORY_OFFSET_STREAM_SIZE);
    mini_stream := ifx root_start < CFBF_MAX_REGULAR_SECTOR && root_size > 0
        cfbf_read_chain(sector_data, fat, root_start, sector_size, root_size)
        else "";

    entry_count := directory_raw.count / CFBF_DIRECTORY_ENTRY_SIZE;
    for index: 1..entry_count-1 {
        base := index * CFBF_DIRECTORY_ENTRY_SIZE;
        if directory_raw[base + CFBF_DIRECTORY_OFFSET_OBJECT_TYPE] != CFBF_OBJECT_STREAM continue;

        name_bytes_length := cast(s64) read_little_endian(u16, directory_raw, base + CFBF_DIRECTORY_OFFSET_NAME_LENGTH);
        if name_bytes_length < size_of(u16) || name_bytes_length > CFBF_DIRECTORY_MAX_NAME_BYTES continue;
        name := cfbf_decode_msi_name(slice(directory_raw, base, name_bytes_length));

        start_sector := read_little_endian(u32, directory_raw, base + CFBF_DIRECTORY_OFFSET_START_SECTOR);
        stream_size  := cast(s64) read_little_endian(u32, directory_raw, base + CFBF_DIRECTORY_OFFSET_STREAM_SIZE);
        if major_version >= CFBF_V4_MAJOR_VERSION {
            high_size := cast(s64) read_little_endian(u32, directory_raw, base + CFBF_DIRECTORY_OFFSET_STREAM_SIZE_HIGH);
            stream_size |= high_size << 32;
        }

        stream_data: string;
        if stream_size > 0 {
            if stream_size < mini_cutoff && mini_stream.count > 0 {
                stream_data = cfbf_read_chain(mini_stream, minifat, start_sector, mini_sector_size, stream_size);
            } else {
                stream_data = cfbf_read_chain(sector_data, fat, start_sector, sector_size, stream_size);
            }
        }
        table_set(*streams, name, stream_data);
    }

    return true, streams;
}

MSI_Column :: struct {
    number: s32;
    name:   string;
    size:   s32;
    offset: s64;
}

MSI_Database :: struct {
    streams:        Table(string, string);
    strings:        [..] string; // 1-indexed (strings[0] == "")
    string_id_size: s32;
}

MSI_Table :: struct {
    raw:       string;
    columns:   [..] MSI_Column;
    row_count: s64;
}

msi_open_database :: (msi_bytes: string) -> bool, MSI_Database {
    database: MSI_Database;
    cfbf_ok, streams := cfbf_read_streams(msi_bytes);
    if !cfbf_ok return false, database;
    database.streams = streams;

    pool_ok, pool := table_find(*database.streams, "!_StringPool");
    data_ok, data := table_find(*database.streams, "!_StringData");
    if !pool_ok || !data_ok || pool.count < MSI_STRING_POOL_HEADER_SIZE {
        log_error("MSI is missing !_StringPool or !_StringData.");
        return false, database;
    }

    flags := read_little_endian(u16, pool, MSI_STRING_POOL_FLAGS_OFFSET);
    database.string_id_size = ifx (flags & MSI_STRING_POOL_3BYTE_FLAG) != 0 cast(s32) MSI_STRING_ID_LONG_SIZE else cast(s32) MSI_STRING_ID_SHORT_SIZE;
    array_add(*database.strings, "");

    pool_offset := MSI_STRING_POOL_HEADER_SIZE;
    data_offset := 0;
    while pool_offset + MSI_STRING_POOL_ENTRY_SIZE <= pool.count {
        length   := cast(s64) read_little_endian(u16, pool, pool_offset);
        refcount := read_little_endian(u16, pool, pool_offset + size_of(u16));
        pool_offset += MSI_STRING_POOL_ENTRY_SIZE;
        if length == 0 && refcount > 0 {
            if pool_offset + size_of(u32) > pool.count break;
            length = cast(s64) read_little_endian(u32, pool, pool_offset);
            pool_offset += size_of(u32);
        }
        if length == 0 && refcount == 0 {
            array_add(*database.strings, "");
        } else {
            if data_offset + length > data.count break;
            array_add(*database.strings, slice(data, data_offset, length));
            data_offset += length;
        }
    }
    return true, database;
}

msi_read_string :: (database: *MSI_Database, buffer: string, offset: s64, id_size: s32) -> string {
    string_id := cast(s64) read_little_endian(u16, buffer, offset);
    if id_size == MSI_STRING_ID_LONG_SIZE {
        string_id |= (cast(s64) buffer[offset + size_of(u16)]) << MSI_STRING_ID_HIGH_BYTE_SHIFT;
    }
    return ifx string_id > 0 && string_id < database.strings.count database.strings[string_id] else "";
}

msi_open_table :: (database: *MSI_Database, table_name: string) -> bool, MSI_Table {
    table: MSI_Table;
    has_columns, columns_raw := table_find(*database.streams, "!_Columns");
    if !has_columns return false, table;

    // Each !_Columns row has 4 columnar fields: Table (string), Number (u16), Name (string), Type (u16).
    id_size := database.string_id_size;
    column_row_size := id_size + size_of(u16) + id_size + size_of(u16);
    if columns_raw.count == 0 || (columns_raw.count % column_row_size) != 0 return false, table;
    column_row_count := columns_raw.count / column_row_size;

    offset_number := column_row_count * id_size;
    offset_name   := offset_number + column_row_count * size_of(u16);
    offset_type   := offset_name   + column_row_count * id_size;

    for row: 0..column_row_count-1 {
        if msi_read_string(database, columns_raw, row * id_size, id_size) != table_name continue;
        column_number := cast(s32) (read_little_endian(u16, columns_raw, offset_number + row * size_of(u16)) - MSI_INT16_BIAS);
        column_name   := msi_read_string(database, columns_raw, offset_name + row * id_size, id_size);
        column_type   := read_little_endian(u16, columns_raw, offset_type + row * size_of(u16)) - MSI_INT16_BIAS;

        column_size: s32;
        is_string := (column_type & MSI_COLUMN_STRING_FLAG) != 0 && (column_type & MSI_COLUMN_BINARY_FLAG) == 0;
        is_binary := (column_type & (MSI_COLUMN_STRING_FLAG | MSI_COLUMN_BINARY_FLAG)) == (MSI_COLUMN_STRING_FLAG | MSI_COLUMN_BINARY_FLAG);
        if      is_string  column_size = id_size;
        else if is_binary  column_size = size_of(u16);
        else               column_size = cast(s32) (column_type & MSI_COLUMN_SIZE_MASK);

        array_add(*table.columns, .{number = column_number, name = column_name, size = column_size});
    }
    if table.columns.count == 0 return false, table;

    quick_sort(table.columns, column => column.number);

    has_raw, raw := table_find(*database.streams, tprint("!%", table_name));
    if !has_raw return false, table;
    table.raw = raw;

    row_size: s64 = 0;
    for table.columns row_size += it.size;
    if row_size == 0 || (raw.count % row_size) != 0 return false, table;

    table.row_count = raw.count / row_size;
    offset: s64 = 0;
    for * table.columns {
        it.offset = offset;
        offset += table.row_count * it.size;
    }
    return true, table;
}

msi_cell_string :: (database: *MSI_Database, table: *MSI_Table, row: s64, column_name: string) -> string {
    for column: table.columns if column.name == column_name {
        return msi_read_string(database, table.raw, column.offset + row * column.size, column.size);
    }
    return "";
}

msi_cell_int :: (table: *MSI_Table, row: s64, column_name: string) -> s64 {
    for column: table.columns if column.name == column_name {
        offset := column.offset + row * column.size;
        if column.size == size_of(u16) {
            value := read_little_endian(u16, table.raw, offset);
            return ifx value != 0 cast(s64) value - MSI_INT16_BIAS else 0;
        }
        if column.size == size_of(u32) {
            value := read_little_endian(u32, table.raw, offset);
            return ifx value != 0 cast(s64) value - MSI_INT32_BIAS else 0;
        }
    }
    return 0;
}

msi_long_name :: (raw: string) -> string {
    has_colon, before_colon := split_from_left(raw, #char ":");
    name := ifx has_colon before_colon else raw;
    has_pipe, _, after_pipe := split_from_left(name, #char "|");
    return ifx has_pipe after_pipe else name;
}

// Windows SDK CABs can deduplicate identical files by pointing multiple CFFILE
// entries at the same (folder, offset) out of folder order, which libarchive
// rejects with "Invalid CAB header". Normalize the CFFILE table in memory and
// copy duplicate aliases after extraction.
CAB_MAGIC                       :: "MSCF";
CAB_HEADER_SIZE                 :: 36;
CAB_OFFSET_COFF_FILES           :: 16;
CAB_OFFSET_FILE_COUNT           :: 28;
CAB_CFFILE_FIXED_SIZE           :: 16;
CFFILE_OFFSET_UNCOMPRESSED_SIZE :: 0;
CFFILE_OFFSET_FOLDER_OFFSET     :: 4;
CFFILE_OFFSET_FOLDER_INDEX      :: 8;

Windows_Cab_Target :: struct {
    cabinet_key:           string;
    filename:              string;
    destination_directory: string;
}

// Normalizes a Windows SDK CAB in memory (deduplicating/sorting CFFILE entries so
// libarchive sees monotonic order) and extracts only the requested cabinet keys
// directly to their destination directories without writing unneeded files to disk.
extract_cab_memory_filtered :: (data: string, label: string, targets: [] Windows_Cab_Target, extracted_count: *int) -> bool {
    auto_release_temp();

    Cab_Entry :: struct {
        folder:            u16;
        folder_offset:     u32;
        uncompressed_size: u32;
        name:              string;
        raw_offset:        s64;
        raw_length:        s64;
    }
    Cab_Alias :: struct {
        canonical: string;
        alias:     string;
    }

    aliases: [..] Cab_Alias;
    aliases.allocator = temp;

    if data.count >= CAB_HEADER_SIZE && begins_with(data, CAB_MAGIC) {
        coff_files := cast(s64) read_little_endian(u32, data, CAB_OFFSET_COFF_FILES);
        file_count := cast(s64) read_little_endian(u16, data, CAB_OFFSET_FILE_COUNT);
        if coff_files >= CAB_HEADER_SIZE && coff_files < data.count && file_count > 0 {
            kept: [..] Cab_Entry;
            kept.allocator = temp;

            position := coff_files;
            parsed_ok := true;
            for _: 0..file_count-1 {
                if position + CAB_CFFILE_FIXED_SIZE > data.count {
                    parsed_ok = false;
                    break;
                }
                entry_start       := position;
                uncompressed_size := read_little_endian(u32, data, position + CFFILE_OFFSET_UNCOMPRESSED_SIZE);
                folder_offset     := read_little_endian(u32, data, position + CFFILE_OFFSET_FOLDER_OFFSET);
                folder            := read_little_endian(u16, data, position + CFFILE_OFFSET_FOLDER_INDEX);
                position += CAB_CFFILE_FIXED_SIZE;

                name_start := position;
                while position < data.count && data[position] != 0 position += 1;
                if position >= data.count {
                    parsed_ok = false;
                    break;
                }
                name := normalize_archive_path(slice(data, name_start, position - name_start));
                position += 1; // NUL terminator

                duplicate_of: string;
                for kept {
                    if it.folder == folder && it.folder_offset == folder_offset && it.uncompressed_size == uncompressed_size {
                        duplicate_of = it.name;
                        break;
                    }
                }

                if duplicate_of {
                    array_add(*aliases, .{duplicate_of, name});
                } else {
                    array_add(*kept, .{folder, folder_offset, uncompressed_size, name, entry_start - coff_files, position - entry_start});
                }
            }

            if parsed_ok {
                // Sort unique CFFILE entries by (folder, folder_offset) so libarchive sees monotonic order.
                quick_sort(kept, entry => ((cast(u64) entry.folder) << 32) | cast(u64) entry.folder_offset);

                original_table := copy_temporary_string(slice(data, coff_files, position - coff_files));
                write_little_endian(data, CAB_OFFSET_FILE_COUNT, cast(u16) kept.count);
                write_position := coff_files;
                for kept {
                    memcpy(data.data + write_position, original_table.data + it.raw_offset, it.raw_length);
                    write_position += it.raw_length;
                }
            }
        }
    }

    // Map each canonical CAB entry name to all wanted output targets (resolving aliases).
    Target_List :: struct {
        items: [..] Windows_Cab_Target;
    }
    targets_by_canonical: Table(string, Target_List);
    targets_by_canonical.allocator = temp;

    for target: targets {
        canonical_key := target.cabinet_key;
        for aliases if it.alias == canonical_key {
            canonical_key = it.canonical;
            break;
        }
        list := table_find_pointer(*targets_by_canonical, canonical_key);
        if !list {
            new_list: Target_List;
            new_list.items.allocator = temp;
            list = table_add(*targets_by_canonical, canonical_key, new_list);
        }
        array_add(*list.items, target);
    }

    archive := archive_open_reader(data, from_memory = true, label);
    if !archive return false;
    defer archive_read_free(archive);

    last_created_directory: string;
    defer free(last_created_directory);

    entry: *Archive_Entry;
    while true {
        status := archive_read_next_header(archive, *entry);
        if status == ARCHIVE_EOF break;
        if status < ARCHIVE_WARN {
            log_error("Archive read error in '%': %", label, to_string(archive_error_string(archive)));
            return false;
        }

        entry_name := normalize_archive_path(to_string(archive_entry_pathname(entry)));
        list := table_find_pointer(*targets_by_canonical, entry_name);
        if !list continue;

        read_ok, payload := archive_read_entry_to_memory(archive, label);
        if !read_ok return false;
        defer free(payload);

        for target: list.items {
            lowercase_name := to_lower_copy(target.filename,, temp);
            destination_path := tprint("%/%", target.destination_directory, lowercase_name);
            ensure_parent_directory(destination_path, *last_created_directory);
            if !write_entire_file(destination_path, payload) {
                log_error("Failed to write '%'.", destination_path);
                return false;
            }
            if target.filename != lowercase_name {
                create_posix_symlink(lowercase_name, tprint("%/%", target.destination_directory, target.filename));
            }
            extracted_count.* += 1;
        }
    }
    return true;
}

// ============================================================================
// Windows CRT + SDK x64 installer (Microsoft VS manifest -> VSIX + MSI/CAB)
// ============================================================================

VS_Payload :: struct {
    filename: string;
    url:      string;
    size:     s64;
}

VS_Package :: struct {
    id:           string; // Borrows directly from VisualStudio.vsman
    build_number: s64;
    object_slice: string; // Borrows directly from VisualStudio.vsman
    payloads:     [..] VS_Payload;
    total_size:   s64;
}

find_payload :: (payloads: [] VS_Payload, suffix: string) -> (bool, VS_Payload) {
    for payloads if ends_with(it.filename, suffix) return true, it;
    return false, .{};
}

sum_payload_sizes :: (payloads: [] VS_Payload, extension := "") -> s64 {
    total: s64 = 0;
    for payloads if !extension || ends_with(it.filename, extension) total += it.size;
    return total;
}

vs_extract_payloads :: (package_json: string) -> [..] VS_Payload {
    payloads: [..] VS_Payload;
    payloads_index := find_substring(package_json, "\"payloads\":");
    if payloads_index < 0 return payloads;
    after_key := advance(package_json, payloads_index + "\"payloads\":".count);
    if !begins_with(after_key, "[") return payloads;

    array_end := json_find_matching(after_key, 0, #char "[", #char "]");
    if array_end < 0 return payloads;

    array_slice := slice(after_key, 1, array_end - 1);
    position: s64 = 0;
    while position < array_slice.count {
        object_start := find_index_from_left(array_slice, #char "{", position);
        if object_start < 0 break;
        object_end := json_find_matching(array_slice, object_start, #char "{", #char "}");
        if object_end < 0 break;
        position = object_end + 1;

        object_slice := slice(array_slice, object_start, object_end - object_start + 1);
        has_filename, filename := json_find_string(object_slice, "fileName");
        has_url,      url      := json_find_string(object_slice, "url");
        _,            size     := json_find_int(object_slice, "size");
        if has_filename && has_url {
            normalized := copy_string(filename);
            path_overwrite_separators(normalized, "/");
            array_add(*payloads, .{normalized, copy_string(url), size});
        }
    }
    return payloads;
}

// Matches Windows SDK packages such as "Win10SDK_10.0.19041" and "Win11SDK_10.0.26100",
// excluding auxiliary tools like IpOverUsb or WindowsPerformanceToolkit.
parse_windows_sdk_build_number :: (package_id: string) -> (bool, s64) {
    if !begins_with(package_id, "Win") return false, 0;
    cursor: s64 = "Win".count;
    while cursor < package_id.count && is_digit(package_id[cursor]) cursor += 1;
    if cursor == "Win".count return false, 0;

    SDK_VERSION_MARKER :: "SDK_10.0.";
    remaining := advance(package_id, cursor);
    if !begins_with(remaining, SDK_VERSION_MARKER) return false, 0;

    build_text := advance(remaining, SDK_VERSION_MARKER.count);
    if !is_all_digits(build_text) return false, 0;
    build_number, parsed_ok := string_to_int(build_text);
    return parsed_ok, build_number;
}

// Scans VisualStudio.vsman in a single pass to collect the latest x64 CRT packages
// and all Windows 10/11 SDK packages.
vs_collect_packages :: (manifest: string) -> (crt_desktop: VS_Package, crt_store: VS_Package, sdks: [..] VS_Package) {
    CRT_PREFIX         :: "Microsoft.VC.";
    CRT_DESKTOP_SUFFIX :: ".CRT.x64.Desktop.base";
    CRT_STORE_SUFFIX   :: ".CRT.x64.Store.base";
    PACKAGE_ID_MARKER  :: "{\"id\":\"";

    crt_desktop, crt_store: VS_Package;
    sdks: [..] VS_Package;

    position: s64 = 0;
    while position < manifest.count {
        object_start := find_substring(manifest, PACKAGE_ID_MARKER, position);
        if object_start < 0 break;
        id_start := object_start + PACKAGE_ID_MARKER.count;
        position = id_start;

        id_end := find_index_from_left(manifest, #char "\"", id_start);
        if id_end < 0 break;
        package_id := slice(manifest, id_start, id_end - id_start);

        is_crt_desktop := begins_with(package_id, CRT_PREFIX) && ends_with(package_id, CRT_DESKTOP_SUFFIX);
        is_crt_store   := !is_crt_desktop && begins_with(package_id, CRT_PREFIX) && ends_with(package_id, CRT_STORE_SUFFIX);
        is_sdk := false;
        build_number: s64 = 0;
        if !is_crt_desktop && !is_crt_store {
            is_sdk, build_number = parse_windows_sdk_build_number(package_id);
        }
        if !is_crt_desktop && !is_crt_store && !is_sdk continue;

        object_end := json_find_matching(manifest, object_start, #char "{", #char "}");
        if object_end < 0 continue;
        object_slice := slice(manifest, object_start, object_end - object_start + 1);
        if find_substring(object_slice, "\"payloads\":[") < 0 continue;

        if is_crt_desktop {
            if !crt_desktop.id || compare(package_id, crt_desktop.id) > 0 {
                crt_desktop.id           = package_id;
                crt_desktop.object_slice = object_slice;
            }
        } else if is_crt_store {
            if !crt_store.id || compare(package_id, crt_store.id) > 0 {
                crt_store.id           = package_id;
                crt_store.object_slice = object_slice;
            }
        } else {
            updated := false;
            for * sdks if it.id == package_id {
                it.object_slice = object_slice;
                updated = true;
                break;
            }
            if !updated array_add(*sdks, .{id = package_id, build_number = build_number, object_slice = object_slice});
        }
    }

    if crt_desktop.id {
        crt_desktop.payloads   = vs_extract_payloads(crt_desktop.object_slice);
        crt_desktop.total_size = sum_payload_sizes(crt_desktop.payloads);
    }
    if crt_store.id {
        crt_store.payloads   = vs_extract_payloads(crt_store.object_slice);
        crt_store.total_size = sum_payload_sizes(crt_store.payloads);
    }
    quick_sort(sdks, (a, b) => ifx a.build_number > b.build_number then -1 else ifx a.build_number < b.build_number then 1 else 0);
    for * sdks {
        it.payloads   = vs_extract_payloads(it.object_slice);
        it.total_size = sum_payload_sizes(it.payloads);
    }
    return crt_desktop, crt_store, sdks;
}

Windows_MSI_Spec :: struct {
    msi_payload_name:    string;
    path_filter:         string;
    destination_subpath: string;
    tag:                 string;
}

Windows_MSI_Wanted_File :: struct {
    cabinet_key: string;
    filename:    string;
    sequence:    s64;
}

Windows_MSI_Plan :: struct {
    spec:            Windows_MSI_Spec;
    msi_size:        s64;
    wanted_files:    [..] Windows_MSI_Wanted_File;
    needed_cabinets: [..] string;
}

WINDOWS_SDK_MSI_SPECS :: Windows_MSI_Spec.[
    .{"Windows SDK Desktop Libs x64-x86_en-us.msi",               "/um/x64",   "sdk/lib/um/x86_64",   "um_desktop"},
    .{"Windows SDK for Windows Store Apps Libs-x86_en-us.msi",    "/um/x64",   "sdk/lib/um/x86_64",   "um_store"},
    .{"Universal CRT Headers Libraries and Sources-x86_en-us.msi", "/ucrt/x64", "sdk/lib/ucrt/x86_64", "ucrt"},
];

// Parses one Windows SDK MSI buffer to determine the exact .lib files and CAB
// archives required for x64 cross-compilation.
parse_windows_msi_libs :: (
    spec:      Windows_MSI_Spec,
    msi_bytes: string,
    msi_size:  s64
) -> (bool, Windows_MSI_Plan) {
    auto_release_temp();

    plan := Windows_MSI_Plan.{spec = spec, msi_size = msi_size};

    // Parse MSI metadata in temp storage and copy only the matched file/cabinet names out.
    caller_allocator := context.allocator;
    {
        push_allocator(temp);

        database_ok, database := msi_open_database(msi_bytes);
        if !database_ok return false, plan;

        directory_ok, directory_table := msi_open_table(*database, "Directory");
        component_ok, component_table := msi_open_table(*database, "Component");
        file_ok,      file_table      := msi_open_table(*database, "File");
        media_ok,     media_table     := msi_open_table(*database, "Media");
        if !directory_ok || !component_ok || !file_ok || !media_ok {
            log_error("Failed to parse MSI tables in %.", spec.msi_payload_name);
            return false, plan;
        }

        Directory_Info :: struct {
            parent: string;
            name:   string;
        }
        directory_map: Table(string, Directory_Info);
        for row: 0..directory_table.row_count-1 {
            table_set(*directory_map, msi_cell_string(*database, *directory_table, row, "Directory"), .{
                parent = msi_cell_string(*database, *directory_table, row, "Directory_Parent"),
                name   = msi_long_name(msi_cell_string(*database, *directory_table, row, "DefaultDir")),
            });
        }

        component_directory_map: Table(string, string);
        for row: 0..component_table.row_count-1 {
            table_set(*component_directory_map,
                      msi_cell_string(*database, *component_table, row, "Component"),
                      msi_cell_string(*database, *component_table, row, "Directory_"));
        }

        temp_wanted: [..] Windows_MSI_Wanted_File;
        for row: 0..file_table.row_count-1 {
            filename := msi_long_name(msi_cell_string(*database, *file_table, row, "FileName"));
            if !ends_with_nocase(filename, ".lib") continue;

            found, directory_id := table_find(*component_directory_map, msi_cell_string(*database, *file_table, row, "Component_"));
            if !found continue;

            // Walk Directory -> Directory_Parent chain to build the install path.
            directory_path := "";
            current_directory_id := directory_id;
            for _: 0..MSI_MAX_DIRECTORY_DEPTH-1 {
                if !current_directory_id break;
                found_directory, info := table_find(*directory_map, current_directory_id);
                if !found_directory break;
                if info.name && info.name != "." && info.name != "SourceDir" {
                    directory_path = tprint("/%%", info.name, directory_path);
                }
                current_directory_id = info.parent;
            }
            if !contains_nocase(directory_path, spec.path_filter) continue;

            array_add(*temp_wanted, .{
                cabinet_key = msi_cell_string(*database, *file_table, row, "File"),
                filename    = filename,
                sequence    = msi_cell_int(*file_table, row, "Sequence"),
            });
        }

        if temp_wanted.count == 0 {
            log_error("No libraries matching '%' found in %.", spec.path_filter, spec.msi_payload_name);
            return false, plan;
        }

        Media_Entry :: struct {
            last_sequence: s64;
            cabinet:       string;
        }
        media_entries: [..] Media_Entry;
        for row: 0..media_table.row_count-1 {
            cabinet := msi_cell_string(*database, *media_table, row, "Cabinet");
            if !cabinet continue;
            if begins_with(cabinet, "#") cabinet = advance(cabinet, "#".count);
            array_add(*media_entries, .{msi_cell_int(*media_table, row, "LastSequence"), cabinet});
        }
        quick_sort(media_entries, entry => entry.last_sequence);

        temp_cabinets: [..] string;
        for wanted: temp_wanted {
            for media_entry: media_entries if wanted.sequence <= media_entry.last_sequence {
                array_add_if_unique(*temp_cabinets, media_entry.cabinet);
                break;
            }
        }

        push_allocator(caller_allocator);
        for temp_wanted array_add(*plan.wanted_files, .{copy_string(it.cabinet_key), copy_string(it.filename), it.sequence});
        for temp_cabinets array_add(*plan.needed_cabinets, copy_string(it));
    }

    return true, plan;
}

windows_crt_vsix_should_extract :: (relative_path: string) -> (bool, string) {
    found, filename := contains(relative_path, "/lib/x64/");
    if !found || !filename || contains(filename, #char "/") return false, "";
    if !ends_with_nocase(filename, ".lib") && !ends_with_nocase(filename, ".obj") return false, "";
    return true, filename;
}

install_windows_sdk :: (output_directory: string, list_only: bool, version: string) -> bool {
    print("Fetching Visual Studio release channel...\n");
    channel_ok, channel := download_memory(VS_CHANNEL_URL);
    if !channel_ok return false;
    defer free(channel);

    _, after_vs := contains(channel, "\"Microsoft.VisualStudio.Manifests.VisualStudio\"");
    has_manifest_url, manifest_url := json_find_string(after_vs, "url");
    if !has_manifest_url {
        log_error("Could not extract VisualStudio.vsman URL from channel JSON.");
        return false;
    }

    manifest_cache_name := tprint("vsman_%.json", formatInt(fnv1a_64(manifest_url), base = 16));
    print("Loading VisualStudio.vsman...\n");
    manifest_ok, manifest := download_memory_cached(manifest_url, manifest_cache_name, show_progress = true, immutable = true, prune_prefix = "vsman_");
    if !manifest_ok return false;
    defer free(manifest);

    crt_desktop, crt_store, sdks := vs_collect_packages(manifest);
    if !crt_desktop.id || !crt_store.id || sdks.count == 0 {
        log_error("Could not locate CRT Desktop (% ok), CRT Store (% ok), or Windows SDK (% found) in VisualStudio.vsman.",
                  crt_desktop.id.count > 0, crt_store.id.count > 0, sdks.count);
        return false;
    }

    selected_sdk: *VS_Package = null;
    for * sdks {
        if !version || contains_nocase(it.id, version) {
            selected_sdk = it;
            break;
        }
    }
    if !selected_sdk {
        log_error("Could not find Windows SDK matching -version '%' in VisualStudio.vsman.", version);
        return false;
    }

    if list_only {
        print("Available Windows SDKs:\n");
        for sdks {
            if version && !contains_nocase(it.id, version) continue;
            tag := ifx it.id == selected_sdk.id && !version " [default]" else "";
            print("  % (% full)%\n", it.id, format_megabytes(it.total_size), tag);
        }
    }

    // Download the 3 small MSIs concurrently and parse their tables up front.
    print("Inspecting % MSI tables for x64 libraries...\n", selected_sdk.id);
    msi_plans: [WINDOWS_SDK_MSI_SPECS.count] Windows_MSI_Plan;
    msi_requests: [WINDOWS_SDK_MSI_SPECS.count] Parallel_Request;

    for spec, spec_index: WINDOWS_SDK_MSI_SPECS {
        msi_found, msi_payload := find_payload(selected_sdk.payloads, spec.msi_payload_name);
        if !msi_found {
            log_error("Could not find MSI payload '%' in %.", spec.msi_payload_name, selected_sdk.id);
            return false;
        }
        msi_requests[spec_index] = .{url = msi_payload.url, expected_size = msi_payload.size};
    }

    defer for msi_requests free(it.response);
    if !http_get_parallel(msi_requests, show_progress = false) return false;
    for spec, spec_index: WINDOWS_SDK_MSI_SPECS {
        plan_ok, plan := parse_windows_msi_libs(spec, msi_requests[spec_index].response, msi_requests[spec_index].expected_size);
        msi_plans[spec_index] = plan;
        if !plan_ok return false;
    }

    sdk_partial_bytes: s64 = 0;
    counted_cabinets: [..] string;
    defer array_free(counted_cabinets);

    for plan: msi_plans {
        sdk_partial_bytes += plan.msi_size;
        for cabinet: plan.needed_cabinets {
            if array_add_if_unique(*counted_cabinets, cabinet) {
                cabinet_found, cabinet_payload := find_payload(selected_sdk.payloads, cabinet);
                if cabinet_found sdk_partial_bytes += cabinet_payload.size;
            }
        }
    }

    // Plan partial HTTP-Range extraction for both CRT .vsix archives (skips /spectre, /onecore, .pdb, etc.).
    CRT_Component :: struct {
        label:    string;
        tag:      string;
        package:  VS_Package;
        vsix:     VS_Payload;
        plan_ok:  bool;
        plan:     Remote_Zip_Plan;
    }

    crt_components := CRT_Component.[
        .{label = "Selected CRT Desktop:", tag = "crt_desktop", package = crt_desktop},
        .{label = "Selected CRT Store:  ", tag = "crt_store",   package = crt_store},
    ];
    defer for * crt_components free_remote_zip_plan(*it.plan);

    total_bytes := sdk_partial_bytes;
    for * crt_components {
        vsix_found, vsix_payload := find_payload(it.package.payloads, ".vsix");
        if !vsix_found {
            log_error("No .vsix payload found in %.", it.package.id);
            return false;
        }
        it.vsix = vsix_payload;
        // Pass known_size=0 because VS manifest sizes can drift slightly from CDN Content-Length.
        it.plan_ok, it.plan = plan_remote_zip_partial(vsix_payload.url, 0, it.package.id, unwrap_root = false, windows_crt_vsix_should_extract, quiet = true);
        component_bytes := ifx it.plan_ok it.plan.total_download_bytes else vsix_payload.size;
        total_bytes += component_bytes;

        if it.plan_ok {
            print("% % (% partial of % full)\n", it.label, it.package.id, format_megabytes(component_bytes), format_megabytes(vsix_payload.size));
        } else {
            print("% % (%)\n", it.label, it.package.id, format_megabytes(component_bytes));
        }
    }

    print("Selected SDK:         % (% partial of % full)\n",
          selected_sdk.id, format_megabytes(sdk_partial_bytes), format_megabytes(selected_sdk.total_size));
    print("Total download size:  %\n", format_megabytes(total_bytes));
    if list_only return true;

    staging_directory := create_staging_directory(output_directory, "windows");
    defer free(staging_directory);
    defer if file_exists(staging_directory) delete_directory(staging_directory);

    // 1. MSVC CRT x64 libs (Desktop + Store .vsix packages), partial via HTTP Range with full fallback.
    crt_destination := tprint("%/crt/lib/x86_64", staging_directory);
    make_directory_if_it_does_not_exist(crt_destination, recursive = true);

    crt_count := 0;
    for * crt_components {
        partial_ok := it.plan_ok && download_and_extract_remote_zip_partial(
            it.vsix.url, *it.plan, it.package.id, crt_destination, it.tag,
            lowercase_filenames = true, use_staging = false, extracted_count = *crt_count);
        if partial_ok continue;

        print("Downloading % (%)...\n", it.package.id, format_megabytes(it.vsix.size));
        download_ok, vsix_bytes := download_memory(it.vsix.url, show_progress = true);
        if !download_ok return false;
        defer free(vsix_bytes);

        archive := archive_open_reader(vsix_bytes, from_memory = true, it.package.id);
        if !archive return false;
        defer archive_read_free(archive);

        last_created_directory: string;
        defer free(last_created_directory);

        entry: *Archive_Entry;
        while true {
            status := archive_read_next_header(archive, *entry);
            if status == ARCHIVE_EOF break;
            if status < ARCHIVE_WARN return false;

            auto_release_temp();
            file_type := archive_entry_filetype(entry) & AE_IFMT;
            if file_type == AE_IFDIR || file_type == AE_IFLNK continue;

            entry_path := tprint("/%", to_string(archive_entry_pathname(entry)));
            path_overwrite_separators(entry_path, "/");
            keep, filename := windows_crt_vsix_should_extract(entry_path);
            if !keep continue;

            lowercase_name := to_lower_copy(filename,, temp);
            destination := tprint("%/%", crt_destination, lowercase_name);
            if !archive_write_entry_to_file(archive, destination, filename, it.package.id, *last_created_directory) return false;
            if filename != lowercase_name create_posix_symlink(lowercase_name, tprint("%/%", crt_destination, filename));
            crt_count += 1;
        }
    }

    if crt_count == 0 {
        log_error("No CRT x64 libraries found.");
        return false;
    }
    print("Installed % CRT files into %\n", crt_count, crt_destination);

    // 2. Download all needed Windows SDK CABs concurrently and extract wanted .lib files directly.
    all_targets: [..] Windows_Cab_Target;
    defer array_free(all_targets);

    unique_cabinets: [..] VS_Payload;
    defer array_free(unique_cabinets);
    seen_cabinets: [..] string;
    defer array_free(seen_cabinets);

    for plan: msi_plans {
        destination := tprint("%/%", staging_directory, plan.spec.destination_subpath);
        make_directory_if_it_does_not_exist(destination, recursive = true);
        for wanted: plan.wanted_files {
            array_add(*all_targets, .{wanted.cabinet_key, wanted.filename, destination});
        }
        for cabinet: plan.needed_cabinets {
            if array_add_if_unique(*seen_cabinets, cabinet) {
                cabinet_found, cabinet_payload := find_payload(selected_sdk.payloads, cabinet);
                if !cabinet_found {
                    log_error("Could not find CAB '%' in % payloads.", cabinet, selected_sdk.id);
                    return false;
                }
                array_add(*unique_cabinets, cabinet_payload);
            }
        }
    }

    cab_requests := NewArray(unique_cabinets.count, Parallel_Request);
    defer array_free(cab_requests);
    cab_total_bytes: s64 = 0;
    for unique_cabinets {
        cab_requests[it_index] = .{url = it.url, expected_size = it.size};
        cab_total_bytes += it.size;
    }

    print("Downloading % Windows SDK CAB archives (%)...\n", unique_cabinets.count, format_megabytes(cab_total_bytes));

    Cab_Extract_Context :: struct {
        cabinets:        [] VS_Payload;
        targets:         [] Windows_Cab_Target;
        extracted_count: int;
    }
    cab_ctx := Cab_Extract_Context.{cabinets = unique_cabinets, targets = all_targets};

    on_cab_complete :: (index: s64, cab_bytes: string, user_data: *void) -> bool {
        ctx := cast(*Cab_Extract_Context) user_data;
        label := path_filename(ctx.cabinets[index].filename);
        return extract_cab_memory_filtered(cab_bytes, label, ctx.targets, *ctx.extracted_count);
    }

    if !http_get_parallel(cab_requests, on_cab_complete, *cab_ctx, show_progress = true) return false;
    if cab_ctx.extracted_count == 0 {
        log_error("No Windows SDK libraries were extracted.");
        return false;
    }
    print("Installed % Windows SDK libraries\n", cab_ctx.extracted_count);

    if !commit_staging_directory(staging_directory, output_directory) return false;
    print("Windows CRT + SDK x64 libraries installed to %\n", output_directory);
    return true;
}

// ============================================================================
// Linux x86_64 sysroot installer (Chromium Debian amd64 sysroot)
// ============================================================================

install_linux_sysroot :: (output_directory: string, list_only: bool, version: string) -> bool {
    print("Fetching Chromium Linux sysroots manifest...\n");
    download_ok, encoded_manifest := download_memory(LINUX_SYSROOTS_URL);
    if !download_ok return false;
    manifest := base64_decode(encoded_manifest);
    free(encoded_manifest);
    defer free(manifest);

    Sysroot_Entry :: struct {
        name:    string;
        tarball: string;
        url:     string;
    }
    entries: [..] Sysroot_Entry;

    KEY_SUFFIX :: "_amd64\"";
    position: s64 = 0;
    while position < manifest.count {
        suffix_index := find_substring(manifest, KEY_SUFFIX, position);
        if suffix_index < 0 break;
        key_quote := find_index_from_right(slice(manifest, 0, suffix_index), "\"");
        if key_quote < 0 {
            position = suffix_index + KEY_SUFFIX.count;
            continue;
        }
        key_name := slice(manifest, key_quote + 1, (suffix_index - (key_quote + 1)) + "_amd64".count);

        brace_index := find_index_from_left(manifest, #char "{", suffix_index + KEY_SUFFIX.count);
        if brace_index < 0 break;
        object_end := json_find_matching(manifest, brace_index, #char "{", #char "}");
        if object_end < 0 break;
        position = object_end + 1;

        object_slice := slice(manifest, brace_index, object_end - brace_index + 1);
        has_url,     base_url := json_find_string(object_slice, "URL");
        has_sha256,  sha256   := json_find_string(object_slice, "Sha256Sum");
        has_tarball, tarball  := json_find_string(object_slice, "Tarball");
        if has_url && has_sha256 && has_tarball {
            array_add(*entries, .{key_name, copy_string(tarball), sprint("%/%", base_url, sha256)});
        }
    }
    if entries.count == 0 {
        log_error("Could not find any *_amd64 entries in Chromium sysroots.json.");
        return false;
    }

    matches_version :: (entry: Sysroot_Entry, version: string) -> bool {
        return !version || contains_nocase(entry.name, version) || contains_nocase(entry.tarball, version);
    }

    selected: Sysroot_Entry;
    for entries if matches_version(it, version) {
        selected = it;
        break;
    }
    if !selected.url {
        log_error("Could not find a Linux amd64 sysroot matching -version '%' in Chromium sysroots.json.", version);
        return false;
    }

    if list_only {
        print("Available Linux x86_64 sysroots (Chromium):\n");
        selected_size: s64 = 0;
        for entries {
            if !matches_version(it, version) continue;
            size := fetch_remote_size(it.url);
            if it.url == selected.url selected_size = size;
            tag := ifx it.url == selected.url && !version " [default]" else "";
            if size > 0 print("  %  (%, %)%\n", it.name, it.tarball, format_megabytes(size), tag);
            else        print("  %  (%)%\n", it.name, it.tarball, tag);
        }
        if selected_size > 0 print("Selected Linux sysroot: % (%)\n", selected.tarball, format_megabytes(selected_size));
        else                 print("Selected Linux sysroot: %\n", selected.tarball);
        return true;
    }

    print("Selected Linux sysroot: %\n  %\n", selected.tarball, selected.url);
    print("Downloading %...\n", selected.tarball);
    tarball_ok, tarball_bytes := download_memory(selected.url, show_progress = true);
    if !tarball_ok return false;
    defer free(tarball_bytes);

    print("Extracting Linux sysroot to %...\n", output_directory);
    staging_directory := create_staging_directory(output_directory, "linux");
    defer free(staging_directory);
    defer if file_exists(staging_directory) delete_directory(staging_directory);

    if !extract_archive(tarball_bytes, staging_directory, from_memory = true, label = selected.tarball) return false;

    if !file_exists(tprint("%/usr/lib/x86_64-linux-gnu/crt1.o", staging_directory)) {
        log_error("Extracted Linux sysroot is missing usr/lib/x86_64-linux-gnu/crt1.o.");
        return false;
    }
    if !commit_staging_directory(staging_directory, output_directory) return false;

    print("Installed Linux x86_64 sysroot to %\n", output_directory);
    return true;
}

// ============================================================================
// Android SDK + NDK installer (Google repository2-3.xml -> no sdkmanager/Java)
// ============================================================================

ANDROID_MIN_LISTED_API :: 21; // Modern NDK baseline (Android 5.0+)

Android_Package :: struct {
    path:  string;
    major: s32;
    minor: s32;
    micro: s32;
    url:   string;
    size:  s64;
}

android_version_greater :: (a: Android_Package, b: Android_Package) -> bool {
    if a.major != b.major return a.major > b.major;
    if a.minor != b.minor return a.minor > b.minor;
    return a.micro > b.micro;
}

android_parse_packages :: (repository_xml: string) -> [..] Android_Package {
    #if OS == .WINDOWS  HOST_OS_NAME :: "windows";
    #if OS == .MACOS    HOST_OS_NAME :: "macosx";
    #if OS == .LINUX    HOST_OS_NAME :: "linux";

    packages: [..] Android_Package;
    position: s64 = 0;

    while position < repository_xml.count {
        open_index := find_substring(repository_xml, "<remotePackage ", position);
        if open_index < 0 break;
        body_start := open_index + "<remotePackage ".count;
        close_index := find_substring(repository_xml, "</remotePackage>", body_start);
        if close_index < 0 break;
        position = close_index + "</remotePackage>".count;

        block := slice(repository_xml, body_start, close_index - body_start);
        if find_substring(block, "<channelRef ref=\"channel-0\"/>") < 0 || find_substring(block, "<preview>") >= 0 continue;

        path_index := find_substring(block, "path=\"");
        if path_index < 0 continue;
        path_start := path_index + "path=\"".count;
        path_end := find_index_from_left(block, #char "\"", path_start);
        if path_end < 0 continue;
        package_path := slice(block, path_start, path_end - path_start);
        if !package_path continue;

        interesting := package_path == "platform-tools"
            || begins_with(package_path, "ndk;")
            || begins_with(package_path, "build-tools;")
            || begins_with(package_path, "platforms;android-");
        if !interesting continue;

        _, revision_block := xml_extract_tag(block, "revision");
        major := xml_extract_s32(revision_block, "major");
        minor := xml_extract_s32(revision_block, "minor");
        micro := xml_extract_s32(revision_block, "micro");

        // For platforms;android-<api>, require a pure integer API level (skip beta/extension variants).
        if begins_with(package_path, "platforms;android-") {
            api_text := advance(package_path, "platforms;android-".count);
            if !is_all_digits(api_text) continue;
            minor = major;
            major = cast(s32) string_to_int(api_text);
        }

        archive_remaining := block;
        while true {
            found_archive, after_archive := contains(archive_remaining, "<archive>");
            if !found_archive break;
            closed_archive, archive_block, next_archive := split_from_left(after_archive, "</archive>");
            if !closed_archive break;
            archive_remaining = next_archive;

            has_host, archive_host := xml_extract_tag(archive_block, "host-os");
            if has_host && archive_host != HOST_OS_NAME continue;

            has_url,  relative_url := xml_extract_tag(archive_block, "url");
            has_size, size_text    := xml_extract_tag(archive_block, "size");
            if !has_url continue;

            full_url := ifx begins_with(relative_url, "http") copy_string(relative_url) else sprint("%%", ANDROID_REPOSITORY_BASE, relative_url);
            size := ifx has_size string_to_int(size_text) else 0;
            array_add(*packages, .{copy_string(package_path), major, minor, micro, full_url, size});
            break;
        }
    }
    return packages;
}

extract_zip_unwrapping_root :: (zip_path: string, destination_directory: string, tag: string) -> bool {
    staging := create_staging_directory(destination_directory, tag);
    defer free(staging);
    defer if file_exists(staging) delete_directory(staging);

    if !extract_archive(zip_path, staging) return false;

    Top_Level :: struct {
        count:              int;
        first_entry:        string;
        first_is_directory: bool;
    }
    top_level: Top_Level;
    visit_top_level :: (info: *File_Visit_Info, top_level: *Top_Level) {
        top_level.count += 1;
        if top_level.count == 1 {
            top_level.first_entry        = copy_string(info.full_name);
            top_level.first_is_directory = info.is_directory;
        }
    }
    visit_files(staging, false, *top_level, visit_top_level, visit_directories = true);
    defer free(top_level.first_entry);

    source_directory := ifx top_level.count == 1 && top_level.first_is_directory top_level.first_entry else staging;
    return commit_staging_directory(source_directory, destination_directory);
}

android_ndk_should_extract :: (relative_path: string) -> (bool, string) {
    if relative_path == "source.properties" || begins_with(relative_path, "meta/") return true, relative_path;

    #if OS == .WINDOWS  HOST_TAG :: "windows-x86_64";
    #if OS == .MACOS    HOST_TAG :: "darwin-x86_64";
    #if OS == .LINUX    HOST_TAG :: "linux-x86_64";

    TOOLCHAIN_PREFIX :: #run sprint("toolchains/llvm/prebuilt/%/", HOST_TAG);
    if !begins_with(relative_path, TOOLCHAIN_PREFIX) return false, "";
    subpath := advance(relative_path, TOOLCHAIN_PREFIX.count);

    if begins_with(subpath, "sysroot/usr/lib/aarch64-linux-android/") return true, relative_path;
    if begins_with(subpath, "sysroot/usr/lib/x86_64-linux-android/")  return true, relative_path;
    if begins_with(subpath, "bin/") && ends_with(subpath, ".dll")     return true, relative_path;
    if begins_with(subpath, "lib/libxml2")                            return true, relative_path;
    if (begins_with(subpath, "lib/libc++") || begins_with(subpath, "lib/libunwind")) && ends_with(subpath, ".dylib") return true, relative_path;
    if begins_with(subpath, "lib/clang/")
       && (ends_with(subpath, "libclang_rt.builtins-aarch64-android.a")
        || ends_with(subpath, "libclang_rt.builtins-x86_64-android.a")) return true, relative_path;

    for string.["bin/lld", "bin/lld.exe", "bin/ld.lld", "bin/ld.lld.exe", "bin/llvm-symbolizer", "bin/llvm-symbolizer.exe"] {
        if subpath == it return true, relative_path;
    }
    return false, "";
}

android_platform_should_extract :: (relative_path: string) -> (bool, string) {
    if begins_with(relative_path, "optional/") return true, relative_path;
    for string.["android.jar", "build.prop", "source.properties", "sdk.properties", "package.xml", "framework.aidl", "core-for-system-modules.jar", "uiautomator.jar"] {
        if relative_path == it return true, relative_path;
    }
    return false, "";
}

android_build_tools_should_extract :: (relative_path: string) -> (bool, string) {
    if begins_with(relative_path, "lib64/libc++") || begins_with(relative_path, "lib/libc++") return true, relative_path;
    if ends_with_nocase(relative_path, ".dll") && !contains(relative_path, "renderscript") && !contains(relative_path, "lld-bin") return true, relative_path;
    for string.[
        "aapt", "aapt.exe",
        "aapt2", "aapt2.exe",
        "zipalign", "zipalign.exe",
        "apksigner", "apksigner.bat", "lib/apksigner.jar",
        "d8", "d8.bat", "lib/d8.jar",
        "source.properties", "runtime.properties", "package.xml", "NOTICE.txt",
    ] {
        if relative_path == it return true, relative_path;
    }
    return false, "";
}

install_android_sdk :: (output_directory: string, list_only: bool, version: string) -> (bool, string) {
    requested_api: s32 = 0;
    if version {
        api_text := ifx begins_with(version, "android-") advance(version, "android-".count) else version;
        parsed, parsed_ok, remainder := string_to_int(api_text);
        if !parsed_ok || remainder.count > 0 || parsed <= 0 {
            log_error("Invalid Android -version '%'. Expected an API level such as '34' or 'android-34'.", version);
            return false, "";
        }
        requested_api = cast(s32) parsed;
    }

    print("Fetching Android SDK repository manifest...\n");
    download_ok, repository_xml := download_memory_cached(ANDROID_REPOSITORY_URL, "android_repository2-3.xml");
    if !download_ok return false, "";
    defer free(repository_xml);

    packages := android_parse_packages(repository_xml);

    pick_newest :: (best: *Android_Package, candidate: Android_Package) {
        if !best.url || android_version_greater(candidate, best.*) best.* = candidate;
    }

    ndk, platform_tools, platform, build_tools: Android_Package;
    platforms_by_api: [..] Android_Package;
    defer array_free(platforms_by_api);

    for packages {
        if begins_with(it.path, "ndk;") {
            pick_newest(*ndk, it);
        } else if it.path == "platform-tools" {
            pick_newest(*platform_tools, it);
        } else if begins_with(it.path, "platforms;android-") {
            if requested_api == 0 || it.major == requested_api pick_newest(*platform, it);

            // Deduplicate platforms by API level, keeping the newest revision for each API.
            found_api := false;
            for * existing: platforms_by_api if existing.major == it.major {
                if android_version_greater(it, existing.*) existing.* = it;
                found_api = true;
                break;
            }
            if !found_api array_add(*platforms_by_api, it);
        }
    }

    if !ndk.url || !platform_tools.url || !platform.url {
        log_error("Could not find required Android packages (ndk=% ok, platform-tools=% ok, platform=% ok).",
                  ndk.url.count > 0, platform_tools.url.count > 0, platform.url.count > 0);
        return false, "";
    }

    quick_sort(platforms_by_api, (a, b) => ifx a.major > b.major then -1 else ifx a.major < b.major then 1 else 0);

    target_api := platform.major;
    for packages if begins_with(it.path, "build-tools;") && it.major == target_api pick_newest(*build_tools, it);
    if !build_tools.url {
        for packages if begins_with(it.path, "build-tools;") pick_newest(*build_tools, it);
    }

    if list_only {
        if requested_api != 0 print("Available Android Platforms:\n");
        else                  print("Available Android Platforms (API %+):\n", ANDROID_MIN_LISTED_API);
        for platforms_by_api {
            if requested_api != 0 {
                if it.major != requested_api continue;
            } else if it.major < ANDROID_MIN_LISTED_API {
                continue;
            }
            tag := ifx it.major == platform.major && requested_api == 0 " [default]" else "";
            print("  android-%  (%)%\n", it.major, format_megabytes(it.size), tag);
        }
    }

    // Resolve partial HTTP-Range plans up front for NDK, Platform, and Build-Tools so
    // exact partial download sizes are shown in both -list and install modes.
    Android_Partial_Component :: struct {
        select_label:   string;
        short_label:    string;
        staging_tag:    string;
        destination:    string;
        package:        Android_Package;
        should_extract: (path: string) -> (bool, string);
        quiet_plan:     bool;
        plan_ok:        bool;
        plan:           Remote_Zip_Plan;
    }

    ndk_destination := sprint("%/ndk/%", output_directory, advance(ndk.path, "ndk;".count));
    build_tools_destination := ifx build_tools.url
        tprint("%/build-tools/%", output_directory, advance(build_tools.path, "build-tools;".count))
        else "";

    partial_components := Android_Partial_Component.[
        .{"Selected Android NDK:           ", "NDK",         "ndk_partial",         ndk_destination,                                           ndk,         android_ndk_should_extract,         false, false, .{}},
        .{"Selected Android Platform:      ", platform.path, "platform_partial",    tprint("%/platforms/android-%", output_directory, target_api), platform,    android_platform_should_extract,    true,  false, .{}},
        .{"Selected Android Build-Tools:   ", build_tools.path, "build_tools_partial", build_tools_destination,                                build_tools, android_build_tools_should_extract, true,  false, .{}},
    ];
    defer for * partial_components free_remote_zip_plan(*it.plan);

    total_download_bytes := platform_tools.size;
    for * partial_components {
        if !it.package.url continue;
        it.plan_ok, it.plan = plan_remote_zip_partial(it.package.url, it.package.size, it.short_label, unwrap_root = true, it.should_extract, quiet = it.quiet_plan);
        component_bytes := ifx it.plan_ok it.plan.total_download_bytes else it.package.size;
        total_download_bytes += component_bytes;

        if it.plan_ok {
            print("% % (% partial of % full)\n", it.select_label, it.package.path, format_megabytes(component_bytes), format_megabytes(it.package.size));
        } else {
            print("% % (%)\n", it.select_label, it.package.path, format_megabytes(it.package.size));
        }
        if it_index == 0 {
            print("Selected Android Platform-Tools: % (%)\n", platform_tools.path, format_megabytes(platform_tools.size));
        }
    }
    print("Total download size:             %\n", format_megabytes(total_download_bytes));
    if list_only {
        free(ndk_destination);
        return true, "";
    }

    temp_directory := create_temp_directory("android");
    defer free(temp_directory);
    defer delete_directory(temp_directory);
    make_directory_if_it_does_not_exist(output_directory, recursive = true);

    install_component_full :: (package: Android_Package, destination: string, temp_directory: string, tag: string) -> bool {
        zip_path := tprint("%/%.zip", temp_directory, tag);
        print("Downloading % (%)...\n", package.path, format_megabytes(package.size));
        if !download_file(package.url, zip_path) return false;
        print("Extracting % -> %...\n", package.path, destination);
        ok := extract_zip_unwrapping_root(zip_path, destination, tag);
        file_delete(zip_path);
        return ok;
    }

    for * partial_components {
        if !it.package.url continue;
        installed := it.plan_ok && download_and_extract_remote_zip_partial(it.package.url, *it.plan, it.short_label, it.destination, it.staging_tag);
        if !installed {
            if !install_component_full(it.package, it.destination, temp_directory, it.staging_tag) {
                free(ndk_destination);
                return false, "";
            }
        }
        if it_index == 0 {
            if !install_component_full(platform_tools, tprint("%/platform-tools", output_directory), temp_directory, "platform_tools") {
                free(ndk_destination);
                return false, "";
            }
        }
    }

    print("Installed Android SDK + NDK to %\n", output_directory);
    return true, ndk_destination;
}

// ============================================================================
// Environment variable persistence (-register)
// ============================================================================

Environment_Variable :: struct {
    name:  string;
    value: string;
}

resolve_absolute_path :: (path: string) -> string {
    absolute, ok := get_absolute_path(path);
    result := strip_trailing_separators(ifx ok absolute else copy_temporary_string(path));
    return copy_string(result);
}

#if OS == .WINDOWS {
    save_environment_variables :: (variables: [] Environment_Variable) -> bool {
        advapi32 :: #library,system "advapi32";
        user32   :: #library,system "user32";

        HWND_BROADCAST       :: cast(HWND) 0xFFFF;
        SMTO_ABORTIFHUNG     :: 0x0002;
        BROADCAST_TIMEOUT_MS :: 5000;

        // Not yet bound in Jai's Windows_Registry / Windows modules.
        RegSetValueExW      :: (hKey: HKEY, lpValueName: *u16, Reserved: DWORD, dwType: DWORD, lpData: *u8, cbData: DWORD) -> LSTATUS #foreign advapi32;
        SendMessageTimeoutW :: (hWnd: HWND, Msg: u32, wParam: WPARAM, lParam: *u16, fuFlags: u32, uTimeout: u32, lpdwResult: *u64) -> LRESULT #foreign user32;

        wide_subkey, subkey_ok := utf8_to_wide("Environment",, temp);
        if !subkey_ok || !wide_subkey return false;

        key: HKEY;
        open_status := RegOpenKeyExW(HKEY_CURRENT_USER, wide_subkey, 0, KEY_SET_VALUE, *key);
        if open_status != 0 {
            log_error("Failed to open HKCU\\Environment (error %).", open_status);
            return false;
        }
        defer RegCloseKey(key);

        print("Saved environment variables to HKCU\\Environment:\n");
        for variables {
            windows_value := copy_temporary_string(it.value);
            path_overwrite_separators(windows_value, "\\");

            wide_name,  name_ok  := utf8_to_wide(it.name,, temp);
            wide_value, value_ok, value_bytes := utf8_to_wide(windows_value,, temp);
            if !name_ok || !wide_name || !value_ok || !wide_value {
                log_error("Failed converting environment variable '%' to UTF-16.", it.name);
                return false;
            }

            data_size := cast(DWORD) (value_bytes + size_of(u16)); // Include UTF-16 NUL terminator.
            status := RegSetValueExW(key, wide_name, 0, REG_SZ, cast(*u8) wide_value, data_size);
            if status != 0 {
                log_error("Failed to set HKCU\\Environment\\% (error %).", it.name, status);
                return false;
            }
            print("  %=%\n", it.name, windows_value);
        }

        result: u64;
        SendMessageTimeoutW(HWND_BROADCAST, WM_SETTINGCHANGE, 0, wide_subkey, SMTO_ABORTIFHUNG, BROADCAST_TIMEOUT_MS, *result);
        print("Open a new terminal for changes to take effect.\n");
        return true;
    }
} else {
    ENV_BLOCK_BEGIN     :: "# >>> jai-sdk >>>";
    ENV_BLOCK_END       :: "# <<< jai-sdk <<<";
    FISH_SET_PREFIX     :: "set -gx ";
    POSIX_EXPORT_PREFIX :: "export ";

    format_environment_line :: (variable: Environment_Variable, is_fish: bool) -> string {
        if is_fish {
            escaped := replace(replace(variable.value, "\\", "\\\\",, temp), "'", "\\'",, temp);
            return tprint("set -gx % '%'", variable.name, escaped);
        }
        escaped := replace(variable.value, "'", "'\\''",, temp);
        return tprint("export %='%'", variable.name, escaped);
    }

    parse_environment_line_name :: (line: string, is_fish: bool) -> string {
        if is_fish {
            if !begins_with(line, FISH_SET_PREFIX) return "";
            found, name := split_from_left(trim_left(advance(line, FISH_SET_PREFIX.count)), #char " ");
            return ifx found name else "";
        }
        if !begins_with(line, POSIX_EXPORT_PREFIX) return "";
        found, name := split_from_left(trim_left(advance(line, POSIX_EXPORT_PREFIX.count)), #char "=");
        return ifx found name else "";
    }

    resolve_shell_profile_path :: () -> (path: string, is_fish: bool) {
        shell := path_filename(get_environment_variable("SHELL"));
        home  := get_home_directory();
        if shell == "fish" return tprint("%/.config/fish/conf.d/jai-sdk.fish", home), true;
        if shell == "zsh"  return tprint("%/.zshrc", home), false;
        if shell == "bash" {
            #if OS == .MACOS  return tprint("%/.bash_profile", home), false;
            else              return tprint("%/.bashrc", home), false;
        }
        return tprint("%/.profile", home), false;
    }

    save_environment_variables :: (variables: [] Environment_Variable) -> bool {
        profile_path, is_fish := resolve_shell_profile_path();
        return update_shell_profile_file(profile_path, is_fish, variables);
    }

    update_shell_profile_file :: (profile_path: string, is_fish: bool, variables: [] Environment_Variable) -> bool {
        ensure_parent_directory(profile_path);

        existing: string;
        if file_exists(profile_path) {
            data, read_ok := read_entire_file(profile_path);
            if !read_ok {
                log_error("Failed to read '%'.", profile_path);
                return false;
            }
            existing = data;
        }
        defer free(existing);

        has_begin, before_block, after_begin := split_from_left(existing, ENV_BLOCK_BEGIN);
        has_end,   old_body,     after_end   := split_from_left(after_begin, ENV_BLOCK_END);
        has_block := has_begin && has_end;

        emitted := NewArray(variables.count, bool,, temp);
        block_builder: String_Builder;
        block_builder.allocator = temp;
        print_to_builder(*block_builder, "%\n", ENV_BLOCK_BEGIN);

        // Preserve existing entries in place, replacing updated ones without unquoting/re-quoting.
        if has_block {
            for raw_line: split(old_body, "\n",, temp) {
                line := trim(raw_line);
                name := parse_environment_line_name(line, is_fish);
                if !name continue;

                matched := false;
                for variables {
                    if it.name == name {
                        if !emitted[it_index] {
                            print_to_builder(*block_builder, "%\n", format_environment_line(it, is_fish));
                            emitted[it_index] = true;
                        }
                        matched = true;
                        break;
                    }
                }
                if !matched print_to_builder(*block_builder, "%\n", line);
            }
        }
        for variables if !emitted[it_index] print_to_builder(*block_builder, "%\n", format_environment_line(it, is_fish));
        print_to_builder(*block_builder, "%\n", ENV_BLOCK_END);
        new_block := builder_to_string(*block_builder,, temp);

        output: String_Builder;
        if has_block {
            append(*output, before_block);
            append(*output, new_block);
            if begins_with(after_end, "\r\n")    advance(*after_end, "\r\n".count);
            else if begins_with(after_end, "\n") advance(*after_end, "\n".count);
            append(*output, after_end);
        } else {
            append(*output, existing);
            if existing && existing[existing.count - 1] != #char "\n" append(*output, "\n");
            append(*output, new_block);
        }

        if !write_entire_file(profile_path, *output) {
            log_error("Failed to write '%'.", profile_path);
            return false;
        }

        #if OS == .MACOS {
            for variables run_command("launchctl", "setenv", it.name, it.value);
        }

        print("Saved environment variables to %:\n", profile_path);
        for variables print("  %=%\n", it.name, it.value);
        print("Restart your shell (or run 'source %') for changes to take effect.\n", profile_path);
        return true;
    }
}

#import "Basic";
#import "Base64";
#import "Bit_Operations";
#import "Curl"()(LINUX_USE_SYSTEM_LIBRARY = true);
#import "Command_Line";
#import "String";
#import "Sort";
#import "File";
#import "File_Utilities";
#import "System";
#import "Hash_Table";
#import "stb_image";
#if OS == .WINDOWS {
    #import "Windows";
    #import "Windows_Registry";
    #import "Windows_Utf8";
} else {
    #import "POSIX";
}
#if OS == .MACOS {
    #import "Process";
}
