// Cross-compilation build example for sdk.jai.
// Builds example/main.jai for Windows, Linux, macOS, and Android using
// the SDKs installed by ../sdk.jai and Jai's bundled lld.
//
// Usage:
//   jai example/build.jai                         # Build for host OS/CPU
//   jai example/build.jai - -target WINDOWS       # Cross-compile for Windows x64
//   jai example/build.jai - -target LINUX         # Cross-compile for Linux x64
//   jai example/build.jai - -target MACOS         # Cross-compile for macOS arm64
//   jai example/build.jai - -target MACOS -cpu X64
//   jai example/build.jai - -target ANDROID       # Cross-compile for Android arm64 (APK)
//   jai example/build.jai - -all                  # Cross-compile for all OSes

Command_Line_Arguments :: struct {
    all:       bool;                  @"?Cross-compile for all supported OS targets."
    target:    Operating_System_Tag;  @"?Target OS: WINDOWS, LINUX, MACOS, ANDROID (default: host OS)."
    cpu:       CPU_Tag;               @"?Target CPU: X64, ARM64 (default depends on target OS)."
    optimized: bool;                  @"?Compile with LLVM optimizations enabled."
    verbose:   bool;                  @"?Print linker command lines."
}

Target_Spec :: struct {
    os:  Operating_System_Tag;
    cpu: CPU_Tag;
}

ALL_TARGETS :: Target_Spec.[
    .{.WINDOWS, .X64},
    .{.LINUX,   .X64},
    .{.MACOS,   .ARM64},
    .{.MACOS,   .X64},
    .{.ANDROID, .ARM64},
];

MACOS_MIN_VERSION :: Build_Options.Os_Version.{12, 0};

#run build();

build :: () {
    set_working_directory(#filepath);
    set_build_options_dc(.{do_output = false});

    base_options := get_build_options();
    success, args := parse_arguments(Command_Line_Arguments, .ALIGN_HELP, args = base_options.compile_time_command_line);
    if !success exit(1);

    targets: [..] Target_Spec;
    defer array_free(targets);

    if args.all {
        for ALL_TARGETS array_add(*targets, it);
    } else {
        target_os := ifx args.target != .NONE args.target else OS;
        target_cpu := args.cpu;
        if target_cpu == .UNINITIALIZED {
            if target_os == OS {
                target_cpu = CPU;
            } else if target_os == .MACOS || target_os == .ANDROID {
                target_cpu = .ARM64;
            } else {
                target_cpu = .X64;
            }
        }
        array_add(*targets, .{target_os, target_cpu});
    }

    for targets {
        build_target(it, args);
    }
}

build_target :: (spec: Target_Spec, args: Command_Line_Arguments) {
    os_name  := to_lower_copy(tprint("%", spec.os),, temp);
    cpu_name := to_lower_copy(tprint("%", spec.cpu),, temp);
    output_dir := tprint("build/%_%/", os_name, cpu_name);
    make_directory_if_it_does_not_exist(output_dir, recursive = true);

    log("Building for % (%) -> %", spec.os, spec.cpu, output_dir);

    w := compiler_create_workspace(tprint("%_%", os_name, cpu_name));
    options := get_build_options(w);

    options.os_target              = spec.os;
    options.cpu_target             = spec.cpu;
    options.output_path            = output_dir;
    options.output_executable_name = "hello";
    options.output_type            = .EXECUTABLE;
    options.intermediate_path      = tprint(".build/%_%", os_name, cpu_name);
    make_directory_if_it_does_not_exist(options.intermediate_path, recursive = true);

    if !args.verbose {
        options.text_output_flags = .OUTPUT_TIMING_INFO;
    } else {
        options.text_output_flags |= .OUTPUT_LINK_LINE;
    }

    if spec.os == .MACOS {
        options.minimum_os_version = MACOS_MIN_VERSION;
    }

    if spec.os == .ANDROID {
        options.output_type = .DYNAMIC_LIBRARY;
        _, triple_with_sdk := get_android_target_triple(spec.cpu);
        options.llvm_options.target_system_triple = triple_with_sdk;
        if spec.cpu == .ARM64 {
            options.llvm_options.target_system_features = "+lse";
        }
    }

    if args.optimized {
        options.backend = .LLVM;
        set_optimization(*options, .OPTIMIZED, false);
    } else if spec.os != OS || spec.cpu != CPU {
        // Cross-compilation uses the LLVM backend.
        options.backend = .LLVM;
    }

    options.use_custom_link_command = true;

    set_build_options(options, w);

    compiler_begin_intercept(w);
    add_build_file("main.jai", w);

    while true {
        message := compiler_wait_for_message();
        if message.workspace != w continue;

        if message.kind == {
        case .PHASE;
            mp := cast(*Message_Phase) message;
            if mp.phase == .READY_FOR_CUSTOM_LINK_COMMAND {
                if options.os_target == {
                case .WINDOWS; run_windows_link(mp, options);
                case .LINUX;   run_linux_link(mp, options);
                case .MACOS;   run_macos_link(mp, options);
                case .ANDROID; run_android_link(mp, options);
                case;          compiler_report(tprint("Unsupported target OS: %", options.os_target));
                }
            }
        case .COMPLETE;
            break;
        }
    }

    compiler_end_intercept(w);
}

// ============================================================================
// Environment & SDK discovery helpers
// ============================================================================

get_lld_path :: () -> string {
    #if OS == .WINDOWS  lld :: "lld.exe";
    #if OS == .MACOS    lld :: "lld-macos";
    #if OS == .LINUX    lld :: "lld-linux";
    return tprint("%/bin/%", compiler_get_base_path(), lld);
}

get_environment_variable :: (name: string) -> string {
    #if OS == .WINDOWS {
        kernel32 :: #library,system "kernel32";
        GetEnvironmentVariableA :: (lpName: *u8, lpBuffer: *u8, nSize: u32) -> u32 #foreign kernel32;

        c_name := temp_c_string(name);
        needed := GetEnvironmentVariableA(c_name, null, 0);
        if needed == 0 return "";

        buffer := alloc(needed,, temp);
        written := GetEnvironmentVariableA(c_name, buffer, needed);
        if written == 0 || written >= needed return "";
        return string.{written, buffer};
    } else {
        #import "POSIX";
        return to_string(getenv(temp_c_string(name)));
    }
}

set_environment_variable :: (name: string, value: string) {
    #if OS == .WINDOWS {
        kernel32 :: #library,system "kernel32";
        SetEnvironmentVariableA :: (lpName: *u8, lpValue: *u8) -> s32 #foreign kernel32;
        SetEnvironmentVariableA(temp_c_string(name), temp_c_string(value));
    } else {
        #import "POSIX";
        setenv(temp_c_string(name), temp_c_string(value), 0);
    }
}

default_sdk_dir :: (sub: string) -> string {
    #if OS == .WINDOWS {
        base := get_environment_variable("LOCALAPPDATA");
        if !base base = tprint("%/AppData/Local", get_home_directory());
        return tprint("%/%", base, sub);
    } else #if OS == .MACOS {
        return tprint("%/Library/Application Support/%", get_home_directory(), sub);
    } else {
        base := get_environment_variable("XDG_DATA_HOME");
        if !base base = tprint("%/.local/share", get_home_directory());
        return tprint("%/%", base, sub);
    }
}

// ============================================================================
// Per-OS custom linkers
// ============================================================================

run_windows_link :: (mp: *Message_Phase, options: Build_Options) {
    windows_sdk_path := get_environment_variable("WINDOWS_SDK_PATH");
    if !windows_sdk_path {
        windows_sdk_path = default_sdk_dir("windows-sdk");
    }

    #if OS != .WINDOWS {
        if !file_exists(windows_sdk_path) {
            compiler_report("Windows SDK not found. Set WINDOWS_SDK_PATH or run 'jai sdk.jai - -windows'.");
        }
    }

    target_path := tprint("%1%2.exe", options.output_path, options.output_executable_name);

    arguments: [..] string;
    defer array_free(arguments);

    array_add(*arguments,
        get_lld_path(), "-flavor", "link", "/nologo",
        tprint("/OUT:%", target_path),
        "/MACHINE:AMD64",
        "/INCREMENTAL:NO",
        "/SUBSYSTEM:CONSOLE",
        // Jai passes libcmt.lib alongside vcruntime.lib and ucrt.lib; suppress
        // libcmt's embedded defaultlib directives for the static variants so
        // lld-link does not see duplicate CRT symbols.
        "/NODEFAULTLIB:libvcruntime.lib",
        "/NODEFAULTLIB:libucrt.lib",
    );

    for mp.compiler_generated_object_files array_add(*arguments, it);

    if file_exists(windows_sdk_path) {
        array_add(*arguments,
            tprint("/libpath:%/crt/lib/x86_64", windows_sdk_path),
            tprint("/libpath:%/sdk/lib/um/x86_64", windows_sdk_path),
            tprint("/libpath:%/sdk/lib/ucrt/x86_64", windows_sdk_path),
        );
    } else {
        #if OS == .WINDOWS {
            vs_library_path := find_visual_studio_in_a_ridiculous_garbage_way();
            kit_root, kit_version := find_windows_kit_root();
            if !vs_library_path || !kit_root {
                compiler_report("Windows SDK not found. Install Visual Studio / Windows SDK, set WINDOWS_SDK_PATH, or run 'jai sdk.jai - -windows'.");
            }
            array_add(*arguments,
                tprint("/libpath:%", vs_library_path),
                tprint("/libpath:%/um/x64", kit_root),
            );
            if kit_version >= 10 {
                array_add(*arguments, tprint("/libpath:%/ucrt/x64", kit_root));
            }
        }
    }

    for mp.user_libraries array_add(*arguments, it);
    // sdk.jai extracts Windows SDK .lib files as lowercase; lowercase system
    // library names so lld-link finds them on case-sensitive filesystems (Linux).
    for mp.system_libraries array_add(*arguments, to_lower_copy(it,, temp));

    if options.text_output_flags & .OUTPUT_LINK_LINE {
        print("Running linker: %\n", get_quoted_command_string(arguments));
    }

    result, output, error := run_command(..arguments, capture_and_return_output = true);
    if result.exit_code != 0 {
        compiler_report(tprint("Windows link failed:\n%\n%", output, error));
    }

    compiler_custom_link_command_is_complete(mp.workspace);
}

run_linux_link :: (mp: *Message_Phase, options: Build_Options) {
    sysroot := get_environment_variable("LINUX_SYSROOT");
    if !sysroot {
        candidate := default_sdk_dir("linux-sysroot");
        if file_exists(candidate) sysroot = candidate;
    }

    #if OS != .LINUX {
        if !sysroot || !file_exists(sysroot) {
            compiler_report("Linux sysroot not found. Set LINUX_SYSROOT or run 'jai sdk.jai - -linux'.");
        }
    }

    use_sysroot := sysroot && file_exists(sysroot);
    target_path := tprint("%1%2", options.output_path, options.output_executable_name);

    arguments: [..] string;
    defer array_free(arguments);

    array_add(*arguments,
        get_lld_path(), "-flavor", "gnu",
        "--eh-frame-hdr", "-export-dynamic",
        "--dynamic-linker", "/lib64/ld-linux-x86-64.so.2",
        "-rpath=$ORIGIN",
    );

    if use_sysroot {
        array_add(*arguments, tprint("--sysroot=%", sysroot));
    }

    array_add(*arguments, "-o", target_path, "-L", options.output_path);

    search_dirs :: string.[
        "/usr/local/lib",
        "/usr/local/lib/x86_64-linux-gnu",
        "/usr/lib/x86_64-linux-gnu",
        "/lib/x86_64-linux-gnu",
        "/lib64",
        "/lib",
        "/usr/lib64",
        "/usr/lib",
    ];

    prefix := ifx use_sysroot sysroot else "";
    for search_dirs {
        array_add(*arguments, "-L", tprint("%1%2", prefix, it));
    }

    for mp.compiler_generated_object_files array_add(*arguments, it);

    if use_sysroot {
        array_add(*arguments,
            tprint("%/usr/lib/x86_64-linux-gnu/crt1.o", sysroot),
            tprint("%/usr/lib/x86_64-linux-gnu/crti.o", sysroot),
            tprint("%/usr/lib/x86_64-linux-gnu/crtn.o", sysroot),
        );
    } else {
        for mp.support_object_files array_add(*arguments, it);
    }

    array_add(*arguments, "--start-group");
    for mp.user_libraries array_add(*arguments, it);
    for mp.system_libraries {
        if use_sysroot {
            if begins_with(it, "-l") {
                if !begins_with(it, "-l:") && contains(it, ".so.") {
                    lib_spec := advance(it, 2);
                    if begins_with(lib_spec, "lib") {
                        array_add(*arguments, tprint("-l:%", lib_spec));
                    } else {
                        array_add(*arguments, tprint("-l:lib%", lib_spec));
                    }
                    continue;
                }
            } else if !begins_with(it, "-") {
                filename := path_filename(it);
                if ends_with(filename, ".so") && begins_with(filename, "lib") {
                    lib_name := path_strip_extension(advance(filename, 3));
                    array_add(*arguments, tprint("-l%", lib_name));
                    continue;
                }
                if contains(filename, ".so.") {
                    array_add(*arguments, tprint("-l:%", filename));
                    continue;
                }
            }
        }
        array_add(*arguments, it);
    }
    array_add(*arguments, "--end-group");

    if options.text_output_flags & .OUTPUT_LINK_LINE {
        print("Running linker: %\n", get_quoted_command_string(arguments));
    }

    result, output, error := run_command(..arguments, capture_and_return_output = true);
    if result.exit_code != 0 {
        compiler_report(tprint("Linux link failed:\n%\n%", output, error));
    }

    compiler_custom_link_command_is_complete(mp.workspace);
}

read_macos_sdk_version :: (sdk_path: string, fallback: string) -> string {
    contents, ok := read_entire_file(tprint("%/SDKSettings.json", sdk_path), log_errors = false);
    if !ok return fallback;
    defer free(contents);

    key :: "\"Version\"";
    key_index := find_index_from_left(contents, key);
    if key_index < 0 return fallback;

    rest := advance(contents, key_index + key.count);
    colon_index := find_index_from_left(rest, ":");
    if colon_index < 0 return fallback;

    rest = advance(rest, colon_index + 1);
    quote_start := find_index_from_left(rest, "\"");
    if quote_start < 0 return fallback;

    rest = advance(rest, quote_start + 1);
    quote_end := find_index_from_left(rest, "\"");
    if quote_end <= 0 return fallback;

    return copy_temporary_string(slice(rest, 0, quote_end));
}

run_macos_link :: (mp: *Message_Phase, options: Build_Options) {
    sdk_path := get_environment_variable("MACOS_SDK_PATH");
    if !sdk_path sdk_path = get_environment_variable("SDKROOT");
    if !sdk_path {
        sdk_path = default_sdk_dir("macos-sdk");
        #if OS == .MACOS {
            if !file_exists(sdk_path) {
                sdk_path = "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk";
            }
            if !file_exists(sdk_path) {
                sdk_path = "/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk";
            }
        }
    }

    if !sdk_path || !file_exists(tprint("%/usr/lib/libSystem.tbd", sdk_path)) {
        compiler_report("macOS SDK not found. Set MACOS_SDK_PATH or run 'jai sdk.jai - -macos'.");
    }

    arch: string;
    if options.cpu_target == {
    case .ARM64; arch = "arm64";
    case .X64;   arch = "x86_64";
    case;        compiler_report(tprint("Unsupported macOS CPU target: %", options.cpu_target));
    }

    min_ver := ifx options.minimum_os_version.major > 0 options.minimum_os_version else MACOS_MIN_VERSION;
    min_version := tprint("%.%.0", min_ver.major, min_ver.minor);
    sdk_version := read_macos_sdk_version(sdk_path, min_version);

    target_path := tprint("%1%2", options.output_path, options.output_executable_name);

    arguments: [..] string;
    defer array_free(arguments);

    array_add(*arguments,
        get_lld_path(), "-flavor", "darwin",
        "-arch", arch,
        "-platform_version", "macos", min_version, sdk_version,
        "-syslibroot", sdk_path,
        "-o", target_path,
        "-rpath", "@executable_path",
        "-L", options.output_path,
        "-L", tprint("%/usr/lib", sdk_path),
        "-F", tprint("%/System/Library/Frameworks", sdk_path),
    );

    for mp.compiler_generated_object_files array_add(*arguments, it);
    for mp.user_libraries array_add(*arguments, it);

    has_system := false;
    for mp.system_libraries {
        if it == "-lSystem" has_system = true;

        if begins_with(it, "-l") {
            name := advance(it, 2);
            if file_exists(tprint("%/System/Library/Frameworks/%.framework", sdk_path, name)) {
                array_add(*arguments, "-framework", name);
                continue;
            }
        } else if ends_with(it, ".framework") {
            base := path_strip_extension(path_filename(it));
            array_add(*arguments, "-framework", base);
            continue;
        }

        array_add(*arguments, it);
    }

    if !has_system array_add(*arguments, "-lSystem");

    if options.text_output_flags & .OUTPUT_LINK_LINE {
        print("Running linker: %\n", get_quoted_command_string(arguments));
    }

    result, output, error := run_command(..arguments, capture_and_return_output = true);
    if result.exit_code != 0 {
        compiler_report(tprint("macOS link failed:\n%\n%", output, error));
    }

    compiler_custom_link_command_is_complete(mp.workspace);
}

run_android_link :: (mp: *Message_Phase, options: Build_Options) {
    if !get_environment_variable("ANDROID_HOME") {
        candidate := default_sdk_dir("android-sdk");
        if file_exists(candidate) {
            set_environment_variable("ANDROID_HOME", candidate);
        }
    }

    ndk_ok := android_find_ndk_path();
    if !ndk_ok {
        compiler_report("Android SDK/NDK not found. Set ANDROID_HOME or run 'jai sdk.jai - -android'.");
    }

    android_intermediate := tprint("%/android", options.intermediate_path);
    lib_dir := tprint("%/lib/%", android_intermediate, get_android_project_jni_architecture_name(options.cpu_target));
    make_directory_if_it_does_not_exist(lib_dir, recursive = true);

    link_options := options;
    link_options.output_path = lib_dir;

    // run_android_link_command calls compiler_custom_link_command_is_complete.
    run_android_link_command(mp, link_options);

    apk_output_path := options.output_path;
    if ends_with(apk_output_path, "/") apk_output_path.count -= 1;

    project_config: Android_Project_Config;
    project_config.app_name = "SDK Jai Example";
    project_config.app_id   = "com.example.sdkjai";
    project_config.lib_name = options.output_executable_name;

    android_options: Android_Build_Options;
    android_options.mode                = .ILL_WRITE_IT_AND_WELL_DO_IT_LIVE_FUCKING_THING_SUCKS;
    android_options.cpu_target          = options.cpu_target;
    android_options.intermediate_path   = android_intermediate;
    android_options.output_path         = apk_output_path;
    android_options.output_apk_name     = options.output_executable_name;
    android_options.shared_library_path = lib_dir;

    apk_ok, apk_path := android_generate_apk(android_options, project_config);
    if !apk_ok {
        compiler_report("Failed to generate Android APK.");
    }
    log("Generated Android APK: %", apk_path);
}

#import "Android/Toolchain"()(SDK_LEVEL = 33);
#import "Basic";
#import "Command_Line";
#import "Compiler";
#import "File";
#import "File_Utilities";
#import "Process";
#import "String";
#import "System";
#if OS == .WINDOWS {
    #import "Windows_Resources";
}
