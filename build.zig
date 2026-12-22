const std = @import("std");
const builtin = @import("builtin");
const android_libc = @import("packages-zig/android-libc.zig");
const apple_sdk = @import("packages-zig/apple-sdk.zig");
const translate_target = @import("packages-zig/translate-target.zig");
const ziggy_build = @import("ziggy");

//
// A Zig package in this directory: its module is the `src/index.zig` of the directory of the same name.
//
const IPackage = struct {
    // The name of the package, which is the name of its directory and of its module.
    name: []const u8,

    // The names of the packages whose modules this package's module imports. Each is listed before this package in
    // `packages`, so that its module exists by the time it is imported.
    dependencies: []const []const u8,

    // Whether the module links libc.
    link_libc: bool,
};

//
// Every Zig package in this directory, each after the packages it depends on.
//
const packages = [_]IPackage{
    .{
        .name = "utils-zig",
        .dependencies = &.{},
        .link_libc = false,
    },
    .{
        .name = "fuzzy-match-zig",
        .dependencies = &.{},
        .link_libc = false,
    },
    .{
        .name = "lan-share-core-zig",
        .dependencies = &.{},
        .link_libc = false,
    },
    .{
        .name = "node-utils-zig",
        .dependencies = &.{"utils-zig"},
        .link_libc = true,
    },
    .{
        .name = "encryption-zig",
        .dependencies = &.{ "utils-zig", "node-utils-zig" },
        .link_libc = false,
    },
    .{
        .name = "serialization-zig",
        .dependencies = &.{"utils-zig"},
        .link_libc = false,
    },
    .{
        .name = "tools-zig",
        .dependencies = &.{ "utils-zig", "node-utils-zig", "serialization-zig" },
        .link_libc = false,
    },
    .{
        .name = "vault-zig",
        .dependencies = &.{ "utils-zig", "node-utils-zig" },
        .link_libc = false,
    },
    .{
        .name = "storage-zig",
        .dependencies = &.{ "utils-zig", "node-utils-zig", "encryption-zig" },
        .link_libc = false,
    },
    .{
        .name = "merkle-tree-zig",
        .dependencies = &.{ "utils-zig", "serialization-zig", "storage-zig" },
        .link_libc = false,
    },
    .{
        .name = "bdb-zig",
        .dependencies = &.{ "utils-zig", "serialization-zig", "storage-zig", "merkle-tree-zig" },
        .link_libc = false,
    },
    .{
        .name = "lan-share-network-zig",
        .dependencies = &.{ "utils-zig", "node-utils-zig", "encryption-zig" },
        .link_libc = true,
    },
    .{
        .name = "mcp-zig",
        .dependencies = &.{ "utils-zig", "node-utils-zig", "serialization-zig", "bdb-zig" },
        .link_libc = false,
    },
    .{
        .name = "api-zig",
        .dependencies = &.{ "utils-zig", "storage-zig", "serialization-zig", "vault-zig", "lan-share-core-zig", "node-utils-zig", "encryption-zig", "bdb-zig" },
        .link_libc = false,
    },
    .{
        .name = "media-tools-zig",
        .dependencies = &.{ "utils-zig", "node-utils-zig" },
        .link_libc = true,
    },
    .{
        .name = "node-api-zig",
        .dependencies = &.{ "curl", "lan-share-network-zig", "utils-zig", "node-utils-zig", "encryption-zig", "serialization-zig", "storage-zig", "merkle-tree-zig", "bdb-zig", "api-zig", "vault-zig", "tools-zig", "media-tools-zig" },
        .link_libc = true,
    },
    .{
        .name = "rest-api-zig",
        .dependencies = &.{ "utils-zig", "node-utils-zig", "node-api-zig" },
        .link_libc = true,
    },
    .{
        .name = "config-zig",
        .dependencies = &.{},
        .link_libc = false,
    },
    .{
        .name = "telemetry",
        .dependencies = &.{ "curl" },
        .link_libc = true,
    },
    .{
        .name = "worker-zig",
        .dependencies = &.{ "utils-zig", "api-zig", "node-api-zig", "node-utils-zig" },
        .link_libc = true,
    },
    .{
        .name = "photosphere-core",
        .dependencies = &.{ "telemetry", "utils-zig", "node-utils-zig", "config-zig", "worker-zig", "tools-zig", "media-tools-zig", "encryption-zig", "storage-zig", "vault-zig", "serialization-zig", "merkle-tree-zig", "bdb-zig", "mcp-zig", "api-zig", "node-api-zig" },
        .link_libc = true,
    },
};

//
// The libcrypto headers encryption-zig's node-crypto.zig uses, translated to Zig as the "openssl" module of that package.
//
const encryption_openssl_header =
    \\#include <openssl/bio.h>
    \\#include <openssl/bn.h>
    \\#include <openssl/cipher.h>
    \\#include <openssl/err.h>
    \\#include <openssl/evp.h>
    \\#include <openssl/mem.h>
    \\#include <openssl/pem.h>
    \\#include <openssl/rand.h>
    \\#include <openssl/rsa.h>
    \\#include <openssl/x509.h>
    \\
;

//
// The libssl and libcrypto headers lan-share-network-zig's HTTPS server and client use, translated to Zig as the "openssl"
// module of that package.
//
const lan_share_openssl_header =
    \\#include <openssl/bio.h>
    \\#include <openssl/err.h>
    \\#include <openssl/evp.h>
    \\#include <openssl/pem.h>
    \\#include <openssl/ssl.h>
    \\#include <openssl/x509.h>
    \\
;

//
// The names the stand-in tool (vault-zig/src/test/stand-in/stand-in.zig) is installed under for the tests: the tools the Linux
// and Windows keychain vaults run, and a plain program for the tests of runCommand.
//
const stand_in_names = [_][]const u8{ "which", "secret-tool", "powershell", "photosphere-stand-in-output" };

//
// The stand-in tools the test programs run in place of the real ones: the directory of the build cache they are copied to.
//
const IStandIns = struct {
    // The directory the stand-ins are copied to, put first on the PATH of the test programs.
    directory: std.Build.LazyPath,
};

//
// Builds every Zig package here and registers `test`, which runs the unit tests of all of them in one test program. Every
// package's test files are compiled into that one program, so the packages' dependencies are built and linked once. The
// tests that need a process of their own (they start from a fresh process, or run a child) are separate programs, run by the
// same step.
//
// The tests read their fixtures with paths relative to this directory, which the test programs run in.
//
pub fn build(b: *std.Build) !void {
    try loadEnvLocal(b);
    // The commit and date of a local development build, read from git at configure time. A CI build
    // stamped by scripts/set-build-config.sh uses its stamped values instead, which config-zig and
    // the CLI keep when the commit is set.
    const build_metadata_options = b.addOptions();
    build_metadata_options.addOption([]const u8, "dev_commit_hash", readGitValue(b, &.{"rev-parse", "HEAD"}, "dev"));
    build_metadata_options.addOption([]const u8, "dev_build_date", readGitValue(b, &.{ "show", "-s", "--format=%cd", "--date=format:%d %b %Y %H:%M:%S %z", "HEAD" }, "development"));
    // The baseline CPU of the machine's architecture, never the building machine's own CPU: a build made for that CPU crashes with
    // "Illegal instruction" on a machine without it. A build for another target, given with -Dtarget, already gets that target's
    // baseline CPU.
    const target = b.standardTargetOptions(.{ .default_target = .{ .cpu_model = .baseline } });
    // Whether the Windows native apps are compiled without linking WebView2's loader, to check them on a machine that cannot link.
    const compile_only = b.option(bool, "compile-only", "Compile the Windows shell without linking the WebView2 loader, to check it on a machine that cannot link") orelse false;
    // Whether the desktop executables leave out their debug information. Only the release packages do: a dev or test build keeps it, so
    // a panic there prints where it happened.
    const strip = b.option(bool, "strip", "Leave the debug information out of the desktop executables (for a release)") orelse false;
    // Debug by default: development, debugging and test builds need the debug information that names the site in a panic and in a
    // leak report. Release builds pass -Doptimize=ReleaseSafe.
    const optimize = b.option(std.builtin.OptimizeMode, "optimize", "Prioritize performance, safety, or binary size (default: Debug)") orelse .Debug;
    // The packages, the CLI and their tests are built for the machine running the build only (Windows, iOS and Android are cross builds of Photosphere's core only, below): the AWS SDK for C builds for Linux,
    // Windows, iOS and macOS (iOS with the SDK of Xcode, macOS natively), and zlib-ng for x86_64 and aarch64 on Windows. For any other
    // target the steps of Photosphere say why they cannot be built. The steps of the packages and the tests are not registered, so asking
    // for one fails with an unknown step instead of building a partial set.
    const host = b.graph.host.result;
    const is_host_platform = target.result.os.tag == host.os.tag and target.result.cpu.arch == host.cpu.arch and target.result.abi == host.abi;
    const packages_supported = is_host_platform and switch (target.result.os.tag) {
        .linux, .windows => true,
        .macos => target.query.isNativeOs() and target.query.isNativeAbi(),
        else => false,
    };
    // iOS, and macOS for a target that is not the native one (the Photosphere App's core is built for the macOS 11.0 its Xcode project
    // targets), need the Apple SDK, which a machine without Xcode lacks: there the Photosphere steps say why they cannot be built.
    const is_cross_core_target = ((target.result.os.tag == .ios or target.result.os.tag == .macos) and apple_sdk.findSdk(b, target) != null) or (target.result.os.tag == .windows and (target.result.cpu.arch == .x86_64 or target.result.cpu.arch == .aarch64));
    if (!target.result.abi.isAndroid() and !packages_supported and !is_cross_core_target) {
        try addPhotosphereUnavailable(b, target);
        return;
    }
    // Zig ships no C library for iOS, so an iOS build, and a macOS build for a version other than the machine's, compiles against the
    // SDK's: the translated C headers and the C code of the packages need it.
    try apple_sdk.useSdk(b, target, "Photosphere's core");
    // Ziggy, from the dependency named "ziggy" in build.zig.zon. The packages, the
    // CLI and the app all use this one.
    const ziggy = ziggy_build.dependency(b, target, optimize);
    // Null means a lazy dependency is being fetched first: the build runs again once it has been, and this run registers nothing.
    const modules = (try addPackageModules(b, target, optimize, ziggy.module, build_metadata_options)) orelse return;
    if (!packages_supported) {
        // An Android, iOS or Windows build here is a cross build of Photosphere's core only: the packages are made for the target, but
        // their tests and the CLI are not, since none can run on the build machine.
        try addPhotosphere(b, target, optimize, compile_only, strip, ziggy, modules, null);
        return;
    }

    const test_step = b.step("test", "Run every Zig test: the unit tests of the packages and the tests of the CLI");
    // Compiles every Zig source file and test set without running anything.
    const compile_step = b.step("compile", "Compile every Zig source file and test set without running anything");
    // The directory to write kcov line-coverage reports of the unit tests and the CLI's tests to (see docs/zig-test-coverage.md).
    // The tests are then compiled with the LLVM backend, whose debug info kcov reads, and run under kcov.
    const coverage_dir = b.option([]const u8, "coverage", "Write kcov line-coverage reports of the unit tests and the CLI's tests to this directory");
    const test_packages_step = internalStep(b, "unit tests of the packages");
    const test_cli_step = internalStep(b, "tests of the CLI");
    test_step.dependOn(test_packages_step);
    test_step.dependOn(test_cli_step);
    const stand_ins = addStandIns(b, target, optimize);
    try addUnitTests(b, test_packages_step, compile_step, modules, target, optimize, stand_ins, coverage_dir);
    // The tests inside the build helper files (they are compiled by the build itself, so they are not under a package's src/test).
    const apple_sdk_tests = b.addTest(.{
        .name = "apple-sdk",
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages-zig/apple-sdk.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_packages_step.dependOn(&b.addRunArtifact(apple_sdk_tests).step);
    compile_step.dependOn(&apple_sdk_tests.step);
    const translate_target_tests = b.addTest(.{
        .name = "translate-target",
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages-zig/translate-target.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_packages_step.dependOn(&b.addRunArtifact(translate_target_tests).step);
    compile_step.dependOn(&translate_target_tests.step);
    try addOwnProcessTests(b, test_packages_step, compile_step, modules, target, optimize, stand_ins);
    try addStorageIntegrationTests(b, compile_step, modules, target, optimize, coverage_dir);
    try addCli(b, test_cli_step, compile_step, modules, target, optimize, coverage_dir, build_metadata_options);
    try addPhotosphere(b, target, optimize, compile_only, strip, ziggy, modules, compile_step);

    // Prints the time the build took after the tests: Zig's summary gives the time of each step and no total.
    const elapsed = b.allocator.create(ElapsedStep) catch @panic("out of memory");
    elapsed.* = .{
        .step = std.Build.Step.init(.{
            .id = .custom,
            .name = "print the total time",
            .owner = b,
            .makeFn = ElapsedStep.make,
        }),
        .started_ms = std.Io.Clock.real.now(b.graph.io).toMilliseconds(),
    };
    // Stands for the unit tests, so the total time step lists this one step under itself in Zig's summary instead of each of them.
    const tests_done = b.allocator.create(std.Build.Step) catch @panic("out of memory");
    tests_done.* = std.Build.Step.init(.{
        .id = .custom,
        .name = "unit tests",
        .owner = b,
    });
    for (test_step.dependencies.items) |dependency_step| {
        tests_done.dependOn(dependency_step);
    }
    elapsed.step.dependOn(tests_done);
    test_step.dependOn(&elapsed.step);
}

//
// Reads a value from git for the development build metadata. Returns the fallback when git cannot run or prints nothing, so a
// build from a source archive still works.
//
fn readGitValue(b: *std.Build, args: []const []const u8, fallback: []const u8) []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(b.allocator);
    argv.appendSlice(b.allocator, &.{ "git", "-C", b.pathFromRoot(".") }) catch @panic("out of memory");
    argv.appendSlice(b.allocator, args) catch @panic("out of memory");
    var exit_code: u8 = undefined;
    const output = b.runAllowFail(argv.items, &exit_code, .ignore) catch {
        std.debug.print("git is unavailable for the build metadata; using {s}.\n", .{fallback});
        return fallback;
    };
    const value = std.mem.trim(u8, output, " \t\r\n");
    if (value.len == 0) {
        return fallback;
    }
    return b.allocator.dupe(u8, value) catch @panic("out of memory");
}

//
// Creates the module of every package over the Ziggy core given, with the libraries the packages need, and returns them by name, with
// Ziggy's core as "ziggy". Returns null while a lazy dependency is being fetched.
//
fn addPackageModules(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    ziggy_core: *std.Build.Module,
    build_metadata_options: *std.Build.Step.Options,
) !?std.StringHashMap(*std.Build.Module) {
    var modules = std.StringHashMap(*std.Build.Module).init(b.allocator);
    try modules.put("ziggy", ziggy_core);
    // The third-party libraries, each built for the target beforehand by its own build under third-party.
    const aws = try findThirdPartyLibraries(b, target, "aws");
    const zlib = try findThirdPartyLibraries(b, target, "zlib-ng");
    const imagemagick = try findThirdPartyLibraries(b, target, "imagemagick");
    const ffmpeg = try findThirdPartyLibraries(b, target, "ffmpeg");
    // libcurl, which sends the telemetry and, in Debug, fetches the update and news feeds: Zig's own HTTP client connects
    // to every address a host name resolves to at once, and a Debug build panics on the error one of those connections can
    // return. Its C (libcurl, mbedtls and zlib) is built with sanitize_c off in Debug only, because a Debug build instruments
    // C with UBSan and Xcode's linker has no UBSan runtime. A release build is built as it was.
    const curl_dependency = b.dependency("curl", .{
        .target = target,
        .optimize = optimize,
        .sanitize_c = if (optimize == .Debug) std.zig.SanitizeC.off else null,
    });
    const curl = curl_dependency.module("curl");
    // zig-curl translates libcurl's headers in its own build, which has no C library for an Android target to read them
    // against. Its import is replaced with one translated here, the way the AWS headers are, so its own translation, which
    // fails for Android, is never built.
    const curl_headers = b.addTranslateC(.{
        .root_source_file = curl_dependency.path("src/c.h"),
        .target = translate_target.translateTarget(b, target),
        .optimize = .Debug,
    });
    curl_headers.addIncludePath((curl_dependency.builder.lazyDependency("curl", .{}) orelse return null).path("include"));
    try android_libc.addLibcIncludes(b, curl_headers, target);
    curl.addImport("c", curl_headers.createModule());
    makePositionIndependent(curl);
    // Only on Apple's systems, where the zlib compile failed without it. Linux and Android build it without, and MSVC has
    // no <unistd.h>.
    if (target.result.os.tag.isDarwin()) {
        defineHaveUnistdForZlib(curl);
    }
    try modules.put("curl", curl);
    for (packages) |package| {
        const module = b.addModule(package.name, .{
            .root_source_file = b.path(b.fmt("packages-zig/{s}/src/index.zig", .{package.name})),
            .target = target,
            .optimize = optimize,
            .link_libc = if (package.link_libc) true else null,
        });
        for (package.dependencies) |dependency_name| {
            module.addImport(dependency_name, modules.get(dependency_name).?);
        }
        // Ziggy's core, whose task queue the packages queue and run their tasks with. Every module of a program must import the same
        // one, or a registry in it would be two.
        module.addImport("ziggy", ziggy_core);
        // The local development build metadata read from git, added to the package that carries the version and build metadata.
        if (std.mem.eql(u8, package.name, "config-zig")) {
            module.addOptions("build_options", build_metadata_options);
        }
        try modules.put(package.name, module);

        if (std.mem.eql(u8, package.name, "encryption-zig")) {
            // aws-lc's libcrypto, whose functions node-crypto.zig calls, with libssl over it for lan-share-network-zig and the AWS SDK
            // for C's libraries, which link the same libcrypto: every library third-party/aws built.
            for (aws.archives) |archive| {
                module.addObjectFile(archive);
            }
            // The system libraries and frameworks those libraries link, which a prebuilt archive does not record: the ones aws-lc,
            // aws-c-common, aws-c-cal and aws-c-io link in third-party/aws. Without them the macOS CLI failed to link with
            // CoreFoundation's symbols undefined. Linux and Android need none beyond the C library.
            if (target.result.os.tag == .windows) {
                for ([_][]const u8{ "bcrypt", "kernel32", "ws2_32", "shlwapi", "psapi", "secur32", "crypt32", "ncrypt" }) |system_library| {
                    module.linkSystemLibrary(system_library, .{});
                }
            }
            if (target.result.os.tag == .macos or target.result.os.tag == .ios) {
                for ([_][]const u8{ "CoreFoundation", "Security", "Network" }) |framework| {
                    module.linkFramework(framework, .{});
                }
                apple_sdk.addSdkFrameworks(b, module, target);
            }
            module.addImport("openssl", try translateHeader(b, target, aws.include_directory, encryption_openssl_header));
        }
        if (std.mem.eql(u8, package.name, "tools-zig")) {
            // The sRGB ICC profile ImageMagick ships (the same bytes it builds in as its own sRGB profile), which Image.resize converts
            // a picture into before it strips the picture's profiles. Embedded so the program reads it from no path on the machine.
            module.addAnonymousImport("srgb-icc-profile", .{
                .root_source_file = b.path("third-party/imagemagick/vendor/imagemagick/config/sRGB.icm"),
            });
        }
        if (std.mem.eql(u8, package.name, "serialization-zig")) {
            // zlib-ng, which gzip compression and decompression bind to, and which ImageMagick and FFmpeg are built over: the program
            // has one copy of it.
            for (zlib.archives) |archive| {
                module.addObjectFile(archive);
            }
            module.addImport("zlib", b.createModule(.{
                .root_source_file = zlib.zig_directory.path(b, "zlib.zig"),
                .target = target,
                .optimize = optimize,
            }));
        }
        if (std.mem.eql(u8, package.name, "media-tools-zig")) {
            // ImageMagick and FFmpeg, built over serialization-zig's zlib-ng.
            for (imagemagick.archives) |archive| {
                module.addObjectFile(archive);
            }
            for (ffmpeg.archives) |archive| {
                module.addObjectFile(archive);
            }
            // The system libraries those libraries link, which a prebuilt archive does not record: urlmon, which ImageMagick reads URLs
            // with on Windows, and oldnames, which maps the POSIX names FFmpeg calls to Microsoft's C library.
            if (target.result.os.tag == .windows) {
                module.linkSystemLibrary("urlmon", .{});
                if (target.result.abi == .msvc) {
                    module.linkSystemLibrary("oldnames", .{});
                }
            }
            module.addImport("magick", b.createModule(.{
                .root_source_file = imagemagick.zig_directory.path(b, "magick.zig"),
                .target = target,
                .optimize = optimize,
            }));
        }
        if (std.mem.eql(u8, package.name, "telemetry")) {
            // The token telemetry is sent with and the URL it is sent to are built into the code, from the environment or else from
            // .env.local. A build without either sends no telemetry.
            const telemetry_options = b.addOptions();
            telemetry_options.addOption(?[]const u8, "source_token", b.graph.environ_map.get("BETTERSTACK_SOURCE_TOKEN"));
            telemetry_options.addOption(?[]const u8, "source_url", b.graph.environ_map.get("BETTERSTACK_SOURCE_URL"));
            module.addOptions("telemetry_options", telemetry_options);
        }
        if (std.mem.eql(u8, package.name, "storage-zig")) {
            // The AWS SDK for C's headers translated to Zig, which the S3 client binds to. Its libraries are linked by encryption-zig.
            const aws_c = b.createModule(.{
                .root_source_file = aws.zig_directory.path(b, "aws-c.zig"),
                .target = target,
                .optimize = optimize,
            });
            apple_sdk.addSdkFrameworks(b, aws_c, target);
            module.addImport("aws-c", aws_c);
        }
        if (std.mem.eql(u8, package.name, "lan-share-network-zig")) {
            if (target.result.os.tag == .windows) {
                module.linkSystemLibrary("ws2_32", .{});
            }
            module.addImport("openssl", try translateHeader(b, target, aws.include_directory, lan_share_openssl_header));
        }
    }

    // Each desktop platform's native-call code lives in that platform's native app project, wired here as a module the core imports
    // on that platform alone. Windows and macOS have no native-call callback into their native apps, so the core makes these calls
    // itself; Linux and the mobiles answer through the callback and keep their code in their native apps directly.
    const macos_native_calls = b.addModule("macos-native-calls", .{
        .root_source_file = b.path("apps/photosphere/native/macos/src/native_calls.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    macos_native_calls.addImport("ziggy", ziggy_core);
    macos_native_calls.addImport("api-zig", modules.get("api-zig").?);
    macos_native_calls.addImport("utils-zig", modules.get("utils-zig").?);
    if (target.result.os.tag == .macos) {
        // IOKit, whose power assertion this code takes to hold the computer awake, which a static library does not record.
        macos_native_calls.linkFramework("IOKit", .{});
    }
    try modules.put("macos-native-calls", macos_native_calls);

    const windows_native_calls = b.addModule("windows-native-calls", .{
        .root_source_file = b.path("apps/photosphere/native/windows/src/native_calls.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    windows_native_calls.addImport("ziggy", ziggy_core);
    windows_native_calls.addImport("api-zig", modules.get("api-zig").?);
    windows_native_calls.addImport("utils-zig", modules.get("utils-zig").?);
    if (target.result.os.tag == .windows) {
        // iphlpapi, whose GetBestInterface and GetAdaptersAddresses read the default route's adapter. This module declares
        // those two functions itself rather than translating iphlpapi.h, so its library is linked here.
        windows_native_calls.linkSystemLibrary("iphlpapi", .{});
    }
    try modules.put("windows-native-calls", windows_native_calls);

    modules.get("photosphere-core").?.addImport("macos-native-calls", macos_native_calls);
    modules.get("photosphere-core").?.addImport("windows-native-calls", windows_native_calls);

    return modules;
}

//
// Makes the static libraries a module links, and the ones they link, position-independent. The Android app is one shared library, which
// cannot hold code that is not.
//
fn makePositionIndependent(module: *std.Build.Module) void {
    for (module.link_objects.items) |link_object| {
        switch (link_object) {
            .other_step => |library| {
                library.root_module.pic = true;
                makePositionIndependent(library.root_module);
            },
            else => {},
        }
    }
}

//
// Defines HAVE_UNISTD_H for the zlib that zig-curl builds for libcurl, found by its name, "z", among the libraries the module links
// and the ones they link.
//
// Without it the Test iOS workflow failed in "Build the app for the iOS simulator", at "compile lib z ReleaseSafe
// aarch64-ios.14.0-simulator", with ten errors such as "gzlib.c:242:9: error: implicit declaration of function 'lseek'", also for
// read, write and close, in gzlib.c, gzread.c and gzwrite.c. zig-curl compiles zlib with -std=c89 and does not define HAVE_UNISTD_H,
// and zlib's zconf.h includes <unistd.h> only when it is defined, so those files call the four functions undeclared.
//
fn defineHaveUnistdForZlib(module: *std.Build.Module) void {
    for (module.link_objects.items) |link_object| {
        switch (link_object) {
            .other_step => |library| {
                if (std.mem.eql(u8, library.name, "z")) {
                    library.root_module.addCMacro("HAVE_UNISTD_H", "1");
                }
                defineHaveUnistdForZlib(library.root_module);
            },
            else => {},
        }
    }
}

//
// Adds the variables of the git-ignored .env.local to the build's environment, so that no build has to have the file loaded into
// its shell, and the steps the build runs see them too. A variable the environment sets already, as GitHub Actions sets them from
// its secrets, is kept. The file is looked for in the build root and then in each directory above it, nearest first, so a worktree
// under the main checkout uses the main checkout's file and nothing is copied into a worktree. The file has one NAME=value line
// per variable, read as a shell's `source` reads it: blank lines and # comments are skipped, and one pair of quotes around a value
// is removed.
//
fn loadEnvLocal(b: *std.Build) !void {
    const io = b.graph.io;
    var directory: ?[]const u8 = try b.build_root.handle.realPathFileAlloc(io, ".", b.allocator);
    const contents = while (directory) |directory_path| : (directory = std.fs.path.dirname(directory_path)) {
        const env_file_path = try std.fs.path.join(b.allocator, &.{ directory_path, ".env.local" });
        break std.Io.Dir.cwd().readFileAlloc(io, env_file_path, b.allocator, .limited(64 * 1024)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
    }
    else {
        return;
    };
    var lines = std.mem.splitScalar(u8, contents, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') {
            continue;
        }
        const equals_index = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const name = std.mem.trim(u8, line[0..equals_index], " \t");
        if (b.graph.environ_map.contains(name)) {
            continue;
        }
        var value = std.mem.trim(u8, line[equals_index + 1 ..], " \t");
        if (value.len >= 2 and (value[0] == '"' or value[0] == '\'') and value[value.len - 1] == value[0]) {
            value = value[1 .. value.len - 1];
        }
        try b.graph.environ_map.put(name, value);
    }
}

//
// Translates C headers that include libcrypto's to a Zig module. Translated without optimization: in the optimized modes the
// MinGW headers define fortified inline wrappers of memset and friends, which translate-c turns into Zig that does not
// compile. The declarations are the same.
//
fn translateHeader(b: *std.Build, target: std.Build.ResolvedTarget, include_directory: std.Build.LazyPath, header: []const u8) !*std.Build.Module {
    const translate_c = b.addTranslateC(.{
        .root_source_file = b.addWriteFiles().add("openssl.h", header),
        .target = translate_target.translateTarget(b, target),
        .optimize = .Debug,
    });
    translate_c.addIncludePath(include_directory);
    try android_libc.addLibcIncludes(b, translate_c, target);
    return translate_c.createModule();
}

//
// One third-party library for one target, built beforehand by its own build in third-party/<name>.
//
const IThirdPartyLibraries = struct {
    // Every static library, one path each.
    archives: []const std.Build.LazyPath,

    // The directory of their headers.
    include_directory: std.Build.LazyPath,

    // The directory of the Zig modules translated from their headers.
    zig_directory: std.Build.LazyPath,
};

//
// Finds what the build in third-party/<name> installed for the target, under its zig-out/<arch>-<os>-<abi>, running that build first
// when what it installed may not match the library's files:
//
//   * Its build-complete file is missing: a new checkout, or a build that was killed part way through. That build installs
//     build-complete after everything else.
//   * The hash of the library's files this build wrote beside build-complete, inputs-hash, differs from their hash now: the
//     library's sources or configuration changed since it was built, as when FFmpeg's decoder list changed and the old library
//     was still linked.
//
// When build-complete is there and inputs-hash is not, the library was not built by this build: either a build ran directly in
// third-party/<name>, as a developer does and as CI does in a job of its own, or its output was restored from a CI artifact, which
// holds zig-out and nothing else. The two are told apart by that build's own .zig-cache, which a direct build leaves in that
// directory and an artifact does not carry: with a cache there, this build runs that build, which is a cache check unless the
// library is stale (a library built before its files last changed has no inputs-hash, so this is the path that rebuilds it).
// Without one, the library was restored, and its artifact key in CI covers the same files, so it is taken as it is: running that
// build on every build instead rebuilt FFmpeg from scratch in every CI job that restores only the library, and the Windows CLI smoke
// test job was killed doing it.
//
fn findThirdPartyLibraries(b: *std.Build, target: std.Build.ResolvedTarget, name: []const u8) !IThirdPartyLibraries {
    const directory = b.fmt("third-party/{s}/zig-out/{s}-{s}-{s}", .{ name, @tagName(target.result.cpu.arch), @tagName(target.result.os.tag), @tagName(target.result.abi) });
    const io = b.graph.io;
    const hashPath = b.fmt("{s}/inputs-hash", .{directory});
    const currentHash = try thirdPartyInputsHash(b, name);
    var needsBuild = false;
    if (b.build_root.handle.access(io, b.fmt("{s}/build-complete", .{directory}), .{})) |_| {
        const builtHash = b.build_root.handle.readFileAlloc(io, hashPath, b.allocator, .limited(64)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (builtHash) |hash| {
            needsBuild = !std.mem.eql(u8, hash, currentHash);
        }
        else {
            needsBuild = if (b.build_root.handle.access(io, b.fmt("third-party/{s}/.zig-cache", .{name}), .{})) |_| true else |err| switch (err) {
                error.FileNotFound => false,
                else => return err,
            };
        }
    }
    else |err| switch (err) {
        error.FileNotFound => {
            needsBuild = true;
        },
        else => {
            return err;
        },
    }
    if (needsBuild) {
        try buildThirdPartyLibraries(b, target, name);
    }
    try b.build_root.handle.writeFile(io, .{
        .sub_path = hashPath,
        .data = currentHash,
    });
    var library_directory = try b.build_root.handle.openDir(io, b.fmt("{s}/lib", .{directory}), .{ .iterate = true });
    defer library_directory.close(io);
    var archives: std.ArrayList(std.Build.LazyPath) = .empty;
    var iterator = library_directory.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .file) {
            continue;
        }
        try archives.append(b.allocator, b.path(b.fmt("{s}/lib/{s}", .{ directory, entry.name })));
    }
    return .{
        .archives = archives.items,
        .include_directory = b.path(b.fmt("{s}/include", .{directory})),
        .zig_directory = b.path(b.fmt("{s}/zig", .{directory})),
    };
}

//
// A hash of every file the build in third-party/<name> builds from, as hex: the files under that directory other than what a build
// puts there (zig-out, zig-pkg and .zig-cache), and for FFmpeg and ImageMagick those of zlib-ng too, which they build with. The same
// files CI keys its cache of the libraries on. Each file's hash covers its path and its contents, and the hashes are added, so the
// order the directories are read in does not matter.
//
fn thirdPartyInputsHash(b: *std.Build, name: []const u8) ![]const u8 {
    var hash: u64 = 0;
    hash +%= try directoryInputsHash(b, name);
    if (std.mem.eql(u8, name, "ffmpeg") or std.mem.eql(u8, name, "imagemagick")) {
        hash +%= try directoryInputsHash(b, "zlib-ng");
    }
    return b.fmt("{x:0>16}", .{hash});
}

//
// The sum of the hashes of the files a build in third-party/<name> builds from, for thirdPartyInputsHash.
//
fn directoryInputsHash(b: *std.Build, name: []const u8) !u64 {
    const io = b.graph.io;
    const root = b.fmt("third-party/{s}", .{name});
    var directory = try b.build_root.handle.openDir(io, root, .{
        .iterate = true,
    });
    defer directory.close(io);
    var walker = try directory.walk(b.allocator);
    defer walker.deinit();
    var hash: u64 = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) {
            continue;
        }
        if (std.mem.startsWith(u8, entry.path, "zig-out") or std.mem.startsWith(u8, entry.path, "zig-pkg") or std.mem.startsWith(u8, entry.path, ".zig-cache")) {
            continue;
        }
        const contents = try b.build_root.handle.readFileAlloc(io, b.fmt("{s}/{s}", .{ root, entry.path }), b.allocator, .unlimited);
        defer b.allocator.free(contents);
        var file_hash = std.hash.Wyhash.init(0);
        file_hash.update(name);
        file_hash.update(entry.path);
        file_hash.update(contents);
        hash +%= file_hash.final();
    }
    return hash;
}

//
// Runs `zig build` in third-party/<name> with this build's target, CPU and libc file, the build a person would otherwise run there
// themselves, and stops this build when it fails. It runs while this build is configured, because the libraries are listed then.
//
fn buildThirdPartyLibraries(b: *std.Build, target: std.Build.ResolvedTarget, name: []const u8) !void {
    const io = b.graph.io;
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(b.allocator, &.{
        b.graph.zig_exe,
        "build",
        b.fmt("-Dtarget={s}", .{try target.query.zigTriple(b.allocator)}),
        b.fmt("-Dcpu={s}", .{try target.query.serializeCpuAlloc(b.allocator)}),
    });
    // Resolved here because that build runs in its own directory.
    if (b.libc_file) |libc_file| {
        try argv.appendSlice(b.allocator, &.{
            "--libc",
            try std.Io.Dir.cwd().realPathFileAlloc(io, libc_file, b.allocator),
        });
    }
    std.debug.print("third-party/{s} is not built for this target, or its files changed since it was. Building it: {s}\n", .{ name, try std.mem.join(b.allocator, " ", argv.items) });
    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .cwd = .{
            .path = b.pathFromRoot(b.fmt("third-party/{s}", .{name})),
        },
    });
    const term = try child.wait(io);
    switch (term) {
        .exited => |code| {
            if (code == 0) {
                return;
            }
        },
        else => {},
    }
    std.log.err("Building third-party/{s} failed ({any}). Its output is above.", .{ name, term });
    std.process.exit(1);
}

//
// Compiles the test files of every package into one test program and runs it from the packages-zig directory with the vault stand-ins
// first on its PATH.
//
fn addUnitTests(
    b: *std.Build,
    test_step: *std.Build.Step,
    compile_step: *std.Build.Step,
    modules: std.StringHashMap(*std.Build.Module),
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    stand_ins: IStandIns,
    coverage_dir: ?[]const u8,
) !void {
    // The src directory of each package is copied next to the generated root, under the package's name, so that the imports and
    // embedded files of its tests resolve as they do in src/test.
    const test_files = b.addWriteFiles();
    const only_files = b.option([]const []const u8, "test-file", "Only run the tests of this file (for example bdb-zig/merkle-tree.test.zig); pass it more than once for several files");
    var test_root_source: std.ArrayList(u8) = .empty;
    try test_root_source.appendSlice(b.allocator, "test {\n");
    for (packages) |package| {
        _ = test_files.addCopyDirectory(b.path(b.fmt("packages-zig/{s}/src", .{package.name})), b.fmt("{s}/src", .{package.name}), .{});
        // A test file is any *.test.zig under the package's src, in src/test or beside the code it tests. Its name for the filter and for
        // isOwnProcessTest is its path under src/test when it is in there, and its path under src otherwise.
        var test_dir = try b.build_root.handle.openDir(b.graph.io, b.fmt("packages-zig/{s}/src", .{package.name}), .{
            .iterate = true,
        });
        defer test_dir.close(b.graph.io);
        var walker = try test_dir.walk(b.allocator);
        defer walker.deinit();
        while (try walker.next(b.graph.io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".test.zig")) {
                continue;
            }
            const in_test_dir = std.mem.startsWith(u8, entry.path, "test" ++ std.fs.path.sep_str);
            const test_path = if (in_test_dir) entry.path["test".len + 1 ..] else entry.path;
            if (isOwnProcessTest(package.name, test_path)) {
                continue;
            }
            if (only_files) |wanted_files| {
                const package_path = b.fmt("{s}/{s}", .{ package.name, test_path });
                var is_wanted = false;
                for (wanted_files) |wanted_file| {
                    if (std.mem.eql(u8, wanted_file, package_path)) {
                        is_wanted = true;
                    }
                }
                if (!is_wanted) {
                    continue;
                }
            }
            // The walker gives the path with the system's separator, and a Windows backslash in a Zig string starts an escape, so the
            // import is written with the forward slashes an import path takes on every system.
            const import_path = try b.allocator.dupe(u8, entry.path);
            std.mem.replaceScalar(u8, import_path, std.fs.path.sep, '/');
            try test_root_source.appendSlice(b.allocator, b.fmt("    _ = @import(\"{s}/src/{s}\");\n", .{ package.name, import_path }));
        }
    }
    // The native-call tests live with each desktop platform's native app project, under a module name rather than a package.
    for ([_][]const u8{ "linux", "macos", "windows" }) |platform| {
        const module_name = b.fmt("{s}-native-calls", .{platform});
        _ = test_files.addCopyDirectory(b.path(b.fmt("apps/photosphere/native/{s}/src", .{platform})), b.fmt("{s}/src", .{module_name}), .{});
        var test_dir = try b.build_root.handle.openDir(b.graph.io, b.fmt("apps/photosphere/native/{s}/src/test", .{platform}), .{ .iterate = true });
        defer test_dir.close(b.graph.io);
        var walker = try test_dir.walk(b.allocator);
        defer walker.deinit();
        while (try walker.next(b.graph.io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".test.zig")) {
                continue;
            }
            const import_path = try b.allocator.dupe(u8, entry.path);
            std.mem.replaceScalar(u8, import_path, std.fs.path.sep, '/');
            try test_root_source.appendSlice(b.allocator, b.fmt("    _ = @import(\"{s}/src/test/{s}\");\n", .{ module_name, import_path }));
        }
    }
    try test_root_source.appendSlice(b.allocator, "}\n");

    const tests = b.createModule(.{
        .root_source_file = test_files.add("all-tests.zig", test_root_source.items),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    // The telemetry package's tests compile its source into this module, and post to a server of their own, which needs a token to
    // receive but not a real one. So they always get a fixed one, whatever the environment holds. They get a fixed URL too, on the
    // .invalid domain, which never resolves, so nothing a test sends there leaves the machine.
    const telemetry_test_options = b.addOptions();
    telemetry_test_options.addOption(?[]const u8, "source_token", "test-token");
    telemetry_test_options.addOption(?[]const u8, "source_url", "https://telemetry.invalid");
    tests.addOptions("telemetry_options", telemetry_test_options);
    var module_iterator = modules.iterator();
    while (module_iterator.next()) |entry| {
        tests.addImport(entry.key_ptr.*, entry.value_ptr.*);
    }
    // The whole Photosphere App, as its backend source file declares it, for the tests of photosphere-core that run the app's core.
    // The tests need no page, so it embeds none.
    const no_page_files = b.addWriteFiles();
    const no_page = b.createModule(.{
        .root_source_file = no_page_files.add("ui-files.zig", "const ziggy = @import(\"ziggy\");\n\npub const files = [_]ziggy.UiFile{};\n"),
    });
    no_page.addImport("ziggy", modules.get("ziggy").?);
    const photosphere_app = b.createModule(.{
        .root_source_file = b.path("apps/photosphere/core/src/app.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    photosphere_app.addImport("ziggy", modules.get("ziggy").?);
    photosphere_app.addImport("photosphere-core", modules.get("photosphere-core").?);
    photosphere_app.addImport("ui-files", no_page);
    tests.addImport("photosphere-app", photosphere_app);
    // The modules the tests of encryption-zig and storage-zig import that are not packages: the C headers each of them translates.
    const encryption = modules.get("encryption-zig").?;
    tests.addImport("openssl", encryption.import_table.get("openssl").?);
    const storage = modules.get("storage-zig").?;
    tests.addImport("aws-c", storage.import_table.get("aws-c").?);

    // The tests are compiled with the LLVM backend, whose debug info kcov reads, and run under kcov.
    const unit_test = b.addTest(.{
        .name = "unit-tests",
        .root_module = tests,
        .use_llvm = if (coverage_dir != null) true else null,
    });
    compile_step.dependOn(&unit_test.step);
    addPrintArtifactPathStep(b, "print-unit-tests-binary", "Print the path of the packages' unit test program", unit_test.getEmittedBin());
    // The images and videos the format tests read, which are made on the machine rather than committed (see
    // scripts/make-format-test-images.sh, which keeps any that are already there). Steps run before the tests, so a test never fails
    // for want of one.
    const make_format_test_images = b.addSystemCommand(&.{
        "bash",
        "scripts/make-format-test-images.sh",
    });
    make_format_test_images.has_side_effects = true;
    const run_test = if (coverage_dir) |directory| try addCoverageRun(b, unit_test, directory) else b.addRunArtifact(unit_test);
    run_test.step.dependOn(&make_format_test_images.step);
    run_test.setCwd(b.path("packages-zig"));
    addStandInsToPath(b, run_test, target, stand_ins);
    test_step.dependOn(&run_test.step);
}

//
// Whether a test file needs a process of its own: the termination tests send signals to a child they start, and the tests of the
// keychain vaults must start from the state of a fresh process (a tool check not yet made, for one).
//
fn isOwnProcessTest(package_name: []const u8, path: []const u8) bool {
    if (std.mem.eql(u8, package_name, "node-utils-zig") and std.mem.eql(u8, path, "termination.test.zig")) {
        return true;
    }
    return std.mem.endsWith(u8, path, ".own-process.test.zig");
}

//
// Adds the tests that are a program of their own: the termination tests of node-utils-zig, the program of utils-zig that writes
// to the real stdout (the build checks what it printed) and the own-process tests of vault-zig.
//
fn addOwnProcessTests(
    b: *std.Build,
    test_step: *std.Build.Step,
    compile_step: *std.Build.Step,
    modules: std.StringHashMap(*std.Build.Module),
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    stand_ins: IStandIns,
) !void {
    // The termination tests: they start a child process, whose path is handed to them as an option, and send it signals.
    const termination_child = b.createModule(.{
        .root_source_file = b.path("packages-zig/node-utils-zig/src/test/fixtures/termination-child.zig"),
        .target = target,
        .optimize = optimize,
    });
    termination_child.addImport("node-utils-zig", modules.get("node-utils-zig").?);
    termination_child.addImport("utils-zig", modules.get("utils-zig").?);
    termination_child.addImport("ziggy", modules.get("ziggy").?);
    const termination_options = b.addOptions();
    const termination_child_exe = b.addExecutable(.{
        .name = "termination-child",
        .root_module = termination_child,
    });
    compile_step.dependOn(&termination_child_exe.step);
    termination_options.addOptionPath("termination_child_path", termination_child_exe.getEmittedBin());
    const termination = b.createModule(.{
        .root_source_file = b.path("packages-zig/node-utils-zig/src/test/termination.test.zig"),
        .target = target,
        .optimize = optimize,
    });
    termination.addImport("node-utils-zig", modules.get("node-utils-zig").?);
    termination.addImport("utils-zig", modules.get("utils-zig").?);
    termination.addImport("ziggy", modules.get("ziggy").?);
    termination.addOptions("test-options", termination_options);
    const termination_test = b.addTest(.{
        .name = "termination-test",
        .root_module = termination,
    });
    test_step.dependOn(&b.addRunArtifact(termination_test).step);
    compile_step.dependOn(&termination_test.step);

    // The console writing to the real stdout, which a unit test cannot see: a program writes through it and the build checks what it
    // printed.
    const console_stdout = b.createModule(.{
        .root_source_file = b.path("packages-zig/utils-zig/src/test/fixtures/console-stdout.zig"),
        .target = target,
        .optimize = optimize,
    });
    console_stdout.addImport("utils-zig", modules.get("utils-zig").?);
    const console_stdout_exe = b.addExecutable(.{
        .name = "console-stdout",
        .root_module = console_stdout,
    });
    compile_step.dependOn(&console_stdout_exe.step);
    const run_console_stdout = b.addRunArtifact(console_stdout_exe);
    run_console_stdout.expectStdOutEqual("logged to stdout\ndebugged to stdout\n");
    test_step.dependOn(&run_console_stdout.step);

    // The tests of the keychain vaults, each a program of its own.
    var vault_test_dir = try b.build_root.handle.openDir(b.graph.io, "packages-zig/vault-zig/src/test", .{
        .iterate = true,
    });
    defer vault_test_dir.close(b.graph.io);
    var walker = try vault_test_dir.walk(b.allocator);
    defer walker.deinit();
    while (try walker.next(b.graph.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".own-process.test.zig")) {
            continue;
        }
        const own_process = b.createModule(.{
            .root_source_file = b.path(b.fmt("packages-zig/vault-zig/src/test/{s}", .{entry.path})),
            .target = target,
            .optimize = optimize,
        });
        own_process.addImport("vault-zig", modules.get("vault-zig").?);
        own_process.addImport("utils-zig", modules.get("utils-zig").?);
        own_process.addImport("node-utils-zig", modules.get("node-utils-zig").?);
        const own_process_test = b.addTest(.{
            .root_module = own_process,
        });
        compile_step.dependOn(&own_process_test.step);
        const run_own_process_test = b.addRunArtifact(own_process_test);
        run_own_process_test.setCwd(b.path("packages-zig"));
        addStandInsToPath(b, run_own_process_test, target, stand_ins);
        test_step.dependOn(&run_own_process_test.step);
    }
}

//
// Adds the storage package's integration tests, which run against the real S3 server the environment names. They are not part of
// the unit tests: they always run when asked for, because what they test is the server, which the build cannot see change.
//
fn addStorageIntegrationTests(
    b: *std.Build,
    compile_step: *std.Build.Step,
    modules: std.StringHashMap(*std.Build.Module),
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    coverage_dir: ?[]const u8,
) !void {
    const integration_test_step = b.step("test-integration", "Run the storage integration tests against the S3 server the environment names");
    const integration_tests = b.createModule(.{
        .root_source_file = b.path("packages-zig/storage-zig/integration-tests/cloud-storage.test.zig"),
        .target = target,
        .optimize = optimize,
    });
    // Ziggy for the message queues and thread allocators of the threads the tests start.
    for ([_][]const u8{ "storage-zig", "utils-zig", "node-utils-zig", "encryption-zig", "ziggy" }) |module_name| {
        integration_tests.addImport(module_name, modules.get(module_name).?);
    }
    const integration_test = b.addTest(.{
        .name = "integration-test",
        .root_module = integration_tests,
        // In Debug, LLVM: the self-hosted backend cannot link compiler_rt on Windows, and writes a malformed
        // thread-local section for x86_64 macOS. In a release build the choice is as it was. kcov also reads the
        // DWARF that LLVM writes.
        .use_llvm = if (optimize == .Debug) true else coverage_dir != null,
    });
    compile_step.dependOn(&integration_test.step);
    if (coverage_dir) |directory| {
        // The integration tests run against a real S3 server, and are the only tests that reach the
        // client's HTTP request building, so their lines are part of the coverage when a report is
        // being written.
        const run_with_coverage = b.addSystemCommand(&.{
            "kcov",
            // The same root as the unit tests' report, so a line has the same name in both and
            // the reports merge.
            b.fmt("--include-path={s}", .{b.pathFromRoot("packages-zig")}),
            b.fmt("--exclude-path={s}", .{b.pathFromRoot("packages-zig/storage-zig/src/test")}),
            // The integration test file is test code, so the report leaves it out.
            b.fmt("--exclude-path={s}", .{
                b.pathFromRoot("packages-zig/storage-zig/integration-tests"),
            }),
            b.pathFromRoot(directory),
        });
        run_with_coverage.addArtifactArg(integration_test);
        run_with_coverage.has_side_effects = true;
        integration_test_step.dependOn(&run_with_coverage.step);
    } else {
        const run_integration_test = b.addRunArtifact(integration_test);
        run_integration_test.has_side_effects = true;
        integration_test_step.dependOn(&run_integration_test.step);
    }
}

//
// Builds the stand-in tool and copies it under each name in stand_in_names into a directory of the build cache. The directory,
// one for each target, holds nothing but the stand-ins of that target: a PATH search would also find copies built for another
// target (wine runs a Linux program it finds that way, with no handle to wait on). It is a cache directory, named by its
// content, rather than a directory of the install prefix: zig-out is one path for every run in the checkout, and on Windows a
// stand-in one run is running cannot be replaced by another run's install.
//
fn addStandIns(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) IStandIns {
    const stand_in = b.addExecutable(.{
        .name = "vault-stand-in",
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages-zig/vault-zig/src/test/stand-in/stand-in.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const stand_in_files = b.addWriteFiles();
    for (stand_in_names) |stand_in_name| {
        _ = stand_in_files.addCopyFile(stand_in.getEmittedBin(), b.fmt("{s}{s}", .{ stand_in_name, target.result.exeFileExt() }));
    }
    return .{
        .directory = stand_in_files.getDirectory(),
    };
}

//
// A step that puts the stand-ins' directory first on the PATH of a test program once that directory exists. The PATH of a Run
// step is otherwise fixed before anything is built, when the path of a cache directory is not yet known, so this step, which the
// Run step depends on, writes it into the Run step's environment when it runs, just before the test program starts.
//
const IStandInsPathStep = struct {
    // The step itself.
    step: std.Build.Step,

    // The Run step of the test program whose PATH this sets.
    run: *std.Build.Step.Run,

    // The directory holding the stand-ins.
    directory: std.Build.LazyPath,

    // PATH, or WINEPATH when a Windows test program runs under wine (which searches WINEPATH before the PATH of its prefix).
    path_variable: []const u8,

    // The separator of the entries of that variable.
    path_delimiter: u8,

    //
    // Prepends the stand-ins' directory, made absolute, to the variable in the Run step's environment.
    //
    fn make(step: *std.Build.Step, options: std.Build.Step.MakeOptions) anyerror!void {
        _ = options;
        const self: *IStandInsPathStep = @fieldParentPtr("step", step);
        const b = step.owner;
        const directory = b.pathResolve(&.{ b.graph.cache.cwd, self.directory.getPath2(b, step) });
        const environ_map = self.run.getEnvMap();
        const search_path = if (environ_map.get(self.path_variable)) |previous_path|
            b.fmt("{s}{c}{s}", .{ directory, self.path_delimiter, previous_path })
        else
            directory;
        self.run.setEnvironmentVariable(self.path_variable, search_path);
    }
};

//
// Puts the stand-in tools first on the PATH of a test program, and makes it wait for them to be built. Under wine a Windows
// program searches WINEPATH (before the PATH of the wine prefix) instead of PATH.
//
fn addStandInsToPath(b: *std.Build, run: *std.Build.Step.Run, target: std.Build.ResolvedTarget, stand_ins: IStandIns) void {
    const use_wine = b.enable_wine and b.graph.host.result.os.tag != .windows and target.result.os.tag == .windows;
    const path_step = b.allocator.create(IStandInsPathStep) catch @panic("OOM");
    path_step.* = .{
        .step = std.Build.Step.init(.{
            .id = .custom,
            .name = "put the vault stand-ins on the PATH",
            .owner = b,
            .makeFn = IStandInsPathStep.make,
        }),
        .run = run,
        .directory = stand_ins.directory,
        .path_variable = if (use_wine) "WINEPATH" else "PATH",
        .path_delimiter = if (use_wine or target.result.os.tag == .windows) ';' else ':',
    };
    stand_ins.directory.addStepDependencies(&path_step.step);
    run.step.dependOn(&path_step.step);
}

//
// Prints the path of a build artifact. The leak report builds a test program with a step that uses this, then runs that program
// itself, so it sees each test's output as the test ends instead of after the whole suite does.
//
const PrintArtifactPathStep = struct {
    // The step Zig runs.
    step: std.Build.Step,
    // The artifact whose path is printed.
    artifact_path: std.Build.LazyPath,

    //
    // Prints the path, on the stderr the build's own messages use.
    //
    fn make(step: *std.Build.Step, options: std.Build.Step.MakeOptions) anyerror!void {
        _ = options;
        const self: *PrintArtifactPathStep = @fieldParentPtr("step", step);
        const path = self.artifact_path.getPath2(step.owner, step);
        if (std.fs.path.isAbsolute(path)) {
            std.debug.print("{s}\n", .{path});
        }
        else {
            std.debug.print("{s}\n", .{step.owner.pathJoin(&.{ step.owner.graph.cache.cwd, path })});
        }
    }
};

//
// Adds a step named `name` that builds the artifact and prints its path. The caller reads the last line of the build's output.
//
fn addPrintArtifactPathStep(b: *std.Build, name: []const u8, description: []const u8, artifact_path: std.Build.LazyPath) void {
    const print_step = b.allocator.create(PrintArtifactPathStep) catch @panic("out of memory");
    print_step.* = .{
        .step = std.Build.Step.init(.{
            .id = .custom,
            .name = name,
            .owner = b,
            .makeFn = PrintArtifactPathStep.make,
        }),
        .artifact_path = artifact_path,
    };
    artifact_path.addStepDependencies(&print_step.step);
    b.step(name, description).dependOn(&print_step.step);
}

//
// A step that prints how long the build has been running. Zig's own summary gives the time of each step and no total, so this is the
// last step of `test`: it depends on the unit tests and runs after them.
//
const ElapsedStep = struct {
    // The step Zig runs.
    step: std.Build.Step,
    // When the build started, in milliseconds since the Unix epoch.
    started_ms: i64,

    //
    // Prints the time since the build started.
    //
    fn make(step: *std.Build.Step, options: std.Build.Step.MakeOptions) anyerror!void {
        _ = options;
        const self: *ElapsedStep = @fieldParentPtr("step", step);
        const now_ms = std.Io.Clock.real.now(step.owner.graph.io).toMilliseconds();
        const elapsed_seconds = @as(f64, @floatFromInt(now_ms - self.started_ms)) / 1000.0;
        std.debug.print("Total time: {d:.1}s\n", .{elapsed_seconds});

        // Zig's `--summary all` tree shows a duration beside a step that has one, and prints this step last, so this puts the total at
        // the bottom of the summary instead of far above it.
        step.result_duration_ns = @intCast((now_ms - self.started_ms) * std.time.ns_per_ms);
    }
};

//
// The names of the packages the CLI imports.
//
const cli_dependency_names = [_][]const u8{
    "utils-zig",
    "node-utils-zig",
    "tools-zig",
    "media-tools-zig",
    "encryption-zig",
    "storage-zig",
    "vault-zig",
    "fuzzy-match-zig",
    "ziggy",
    "serialization-zig",
    "merkle-tree-zig",
    "bdb-zig",
    "mcp-zig",
    "api-zig",
    "node-api-zig",
    "lan-share-core-zig",
    "lan-share-network-zig",
};

//
// Builds the CLI (`psi`, installed to zig-out/bin) and registers its tests. The tests run from apps/cli-zig, and run psi and
// the opener recorder (a program the `psi bug` tests stand in for PowerShell, which is not shipped) as this build compiled
// them, from the build cache, never from zig-out.
//
fn addCli(
    b: *std.Build,
    test_step: *std.Build.Step,
    compile_step: *std.Build.Step,
    modules: std.StringHashMap(*std.Build.Module),
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    coverage_dir: ?[]const u8,
    build_metadata_options: *std.Build.Step.Options,
) !void {
    const cli = b.addModule("cli-zig", .{
        .root_source_file = b.path("apps/cli-zig/index.zig"),
        .target = target,
        .optimize = optimize,
    });
    cli.addOptions("build_options", build_metadata_options);
    for (cli_dependency_names) |dependency_name| {
        cli.addImport(dependency_name, modules.get(dependency_name).?);
    }
    const psi = b.addExecutable(.{
        .name = "psi",
        .root_module = cli,
    });
    b.installArtifact(psi);
    compile_step.dependOn(&psi.step);

    // Every test file is compiled into one test program, whose root imports each of them. The test files, with test-helpers.zig
    // beside them, are copied next to the generated root so that its imports and theirs resolve as they do in src/test.
    const only_file = b.option([]const u8, "cli-test-file", "Only run the tests of this file of the CLI (for example prompts.test.zig)");
    const test_files = b.addWriteFiles();
    var test_root_source: std.ArrayList(u8) = .empty;
    try test_root_source.appendSlice(b.allocator, "test {\n");
    var test_dir = try b.build_root.handle.openDir(b.graph.io, "apps/cli-zig/src/test", .{
        .iterate = true,
    });
    defer test_dir.close(b.graph.io);
    var walker = try test_dir.walk(b.allocator);
    defer walker.deinit();
    while (try walker.next(b.graph.io)) |entry| {
        if (entry.kind != .file or entry.depth() != 1 or !std.mem.endsWith(u8, entry.path, ".zig")) {
            continue;
        }
        _ = test_files.addCopyFile(b.path(b.fmt("apps/cli-zig/src/test/{s}", .{entry.path})), entry.path);
        if (!std.mem.endsWith(u8, entry.path, ".test.zig")) {
            continue;
        }
        if (only_file) |only| {
            if (!std.mem.eql(u8, only, entry.path)) {
                continue;
            }
        }
        try test_root_source.appendSlice(b.allocator, b.fmt("    _ = @import(\"{s}\");\n", .{entry.path}));
    }
    try test_root_source.appendSlice(b.allocator, "}\n");
    const tests = b.createModule(.{
        .root_source_file = test_files.add("all-tests.zig", test_root_source.items),
        .target = target,
        .optimize = optimize,
    });
    tests.addImport("cli-zig", cli);
    for (cli_dependency_names) |dependency_name| {
        tests.addImport(dependency_name, modules.get(dependency_name).?);
    }
    const unit_test = b.addTest(.{
        .name = "cli-tests",
        .root_module = tests,
        .use_llvm = if (coverage_dir != null) true else null,
    });
    compile_step.dependOn(&unit_test.step);
    addPrintArtifactPathStep(b, "print-cli-tests-binary", "Print the path of the CLI's test program", unit_test.getEmittedBin());
    const run_test = if (coverage_dir) |directory| blk: {
        const run = b.addSystemCommand(&.{
            "kcov",
            // One comma-separated list: kcov keeps only the last --include-path it is given, so passing them separately
            // reported the command sources alone and none of the library.
            b.fmt("--include-path={s},{s}", .{ b.pathFromRoot("apps/cli-zig/src/lib"), b.pathFromRoot("apps/cli-zig/src/cmd") }),
            b.fmt("--exclude-path={s}", .{b.pathFromRoot("apps/cli-zig/src/test")}),
            b.pathFromRoot(b.fmt("{s}/cli", .{directory})),
        });
        run.addArtifactArg(unit_test);
        break :blk run;
    } else b.addRunArtifact(unit_test);
    run_test.setCwd(b.path("apps/cli-zig"));

    // The program the Windows `psi bug` tests put where `psi bug` looks for PowerShell, so that no browser is opened. It is not
    // shipped, and imports nothing from the CLI and runs no CLI code.
    const opener_recorder = b.addExecutable(.{
        .name = "opener-recorder",
        .root_module = b.createModule(.{
            .root_source_file = b.path("apps/cli-zig/src/test/drivers/opener-recorder.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    compile_step.dependOn(&opener_recorder.step);

    // The tests are handed the paths of the psi and the opener recorder this build compiled, in the build cache, rather than
    // reading them from zig-out: a path every build installs to is shared by every run in the checkout, and on Windows an
    // executable one run is running cannot be replaced by another run's install.
    // The paths come out relative to the directory the build runs from, and the tests run from apps/cli-zig, so that directory
    // goes with them for the tests to resolve them against.
    const cli_test_options = b.addOptions();
    cli_test_options.addOption([]const u8, "build_cwd", b.graph.cache.cwd);
    cli_test_options.addOptionPath("psi_path", psi.getEmittedBin());
    cli_test_options.addOptionPath("opener_recorder_path", opener_recorder.getEmittedBin());
    tests.addOptions("cli-test-options", cli_test_options);
    test_step.dependOn(&run_test.step);
}

//
// Builds Photosphere on Ziggy: its core as a library for the target, with its dev mode, and its Linux and Windows native apps. The
// packages Photosphere's core is made of are built for the machine running the build, and cross built for Android, iOS and Windows,
// so for any other target addPhotosphereUnavailable registers the steps with a message that says so. The app's core,
// photosphere-core and every package import the same Ziggy, the one the packages were made with.
//
fn addPhotosphere(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    compile_only: bool,
    strip: bool,
    ziggy: ziggy_build.IZiggy,
    modules: std.StringHashMap(*std.Build.Module),
    compile_step: ?*std.Build.Step,
) !void {
    const libraries = try ziggy_build.addAppBackend(b, ziggy, .{
        .name = "photosphere",
        .title = "Photosphere",
        .backend_source_file = "apps/photosphere/core/src/app.zig",
        // -Dui-directory=<path> embeds the page a build bundled into a directory of its own, so builds running at the same moment
        // never share one: a shared dist was replaced by one smoke test's build while another's was embedding it.
        .ui_directory = b.option([]const u8, "ui-directory", "The directory of the built page to embed, relative to the repository root") orelse photosphere_page_directory,
        .imports = &.{
            .{
                .name = "photosphere-core",
                .module = modules.get("photosphere-core").?,
            },
        },
    }, target, optimize);
    // The core links the AWS SDK for C, whose libraries link frameworks of the Apple SDK, so it needs them too (see packages-zig/apple-sdk.zig).
    apple_sdk.addSdkFrameworks(b, libraries.static_library.root_module, target);
    // Xcode links only the core's archive, and a Zig static library does not hold the static libraries it links (the AWS SDK for C,
    // aws-lc, the media libraries), so for an Apple target each of them is installed beside it, under lib/dependencies, for
    // apps/photosphere/scripts/lib/apple-common.sh to put their members into the archive Xcode links.
    if (target.result.os.tag == .ios or target.result.os.tag == .macos) {
        const core_step = &b.top_level_steps.get("photosphere-backend").?.step;
        for (libraries.static_library.getCompileDependencies(false)) |dependency| {
            if (dependency == libraries.static_library or dependency.kind != .lib or dependency.linkage != .static) {
                continue;
            }
            core_step.dependOn(&b.addInstallArtifact(dependency, .{
                .dest_dir = .{
                    .override = .{
                        .custom = "lib/dependencies",
                    },
                },
            }).step);
        }
        // The third-party libraries, which their own builds under third-party built beforehand, go beside them too.
        for ([_][]const u8{ "aws", "zlib-ng", "imagemagick", "ffmpeg" }) |name| {
            for ((try findThirdPartyLibraries(b, target, name)).archives) |archive| {
                core_step.dependOn(&b.addInstallFileWithDir(archive, .{
                    .custom = "lib/dependencies",
                }, std.fs.path.basename(archive.src_path.sub_path)).step);
            }
        }
    }
    if (libraries.shared_library) |shared_library| {
        // aws-c-common writes its logs to Android's log (CMake: PLATFORM_LIBS log), which is in the C library's directory. It is linked
        // here and not by aws-c-common's static library, which would archive the system library as a member.
        shared_library.root_module.addLibraryPath(.{
            .cwd_relative = try android_libc.libcLibraryDirectory(b),
        });
        shared_library.root_module.linkSystemLibrary("log", .{});
        // Zig's own linker, which a Debug build uses by default, accesses s2n-tls' hidden thread-local variables in the initial-exec
        // model, and Android refuses to load a library that does ("TLS symbol "(null)" in dlopened ..."). LLD, which the release
        // builds use, does not, so every build of the library links with it, and is compiled by LLVM, which LLD needs.
        shared_library.use_llvm = true;
        shared_library.use_lld = true;
    }

    const photosphere_app: ziggy_build.INativeApp = .{
        .name = "photosphere",
        .title = "Photosphere",
        .directory = "apps/photosphere",
        .linux_icon = "apps/photosphere/icons/photosphere-512.png",
        .windows_resource = "apps/photosphere/native/windows/photosphere.rc",
    };
    try ziggy_build.addLinuxNativeApp(b, photosphere_app, strip, target, optimize, ziggy, libraries.static_library);
    try ziggy_build.addWindowsNativeApp(b, photosphere_app, compile_only, strip, target, optimize, ziggy, libraries.static_library);
    // Each native app's executable links the core as a static library, and Zig gives the archives a module links only to the compile
    // that owns the module, so the third-party libraries the packages link reach the core's static library, which does not hold them,
    // and not the executable. Without this the Linux native app failed to link with every symbol of the AWS SDK for C, aws-lc,
    // ImageMagick and FFmpeg undefined. Each native app's executable, which Ziggy makes and installs under the step, links them itself.
    // The dev host's executable is the same: without it `bun run dev` failed to link photosphere-dev-host with every ImageMagick symbol
    // undefined.
    for ([_][]const u8{ "photosphere-linux", "photosphere-windows", "photosphere-dev-host" }) |step_name| {
        const native_app_step = &b.top_level_steps.get(step_name).?.step;
        for (native_app_step.dependencies.items) |dependency| {
            const install = dependency.cast(std.Build.Step.InstallArtifact) orelse continue;
            for ([_][]const u8{ "aws", "zlib-ng", "imagemagick", "ffmpeg" }) |name| {
                for ((try findThirdPartyLibraries(b, target, name)).archives) |archive| {
                    install.artifact.root_module.addObjectFile(archive);
                }
            }
        }
    }
    // Everything Photosphere can compile on the machine running the build: the backend library, the dev host, the native app of the
    // host's platform, the macOS and iOS apps through their Xcode scripts on a Mac, and the Windows native app compiled for a Windows
    // target without being linked, where the host cannot link it.
    if (compile_step) |step| {
        step.dependOn(&b.top_level_steps.get("photosphere-backend").?.step);
        step.dependOn(&b.top_level_steps.get("photosphere-dev-host").?.step);
        switch (builtin.os.tag) {
            .linux => step.dependOn(&b.top_level_steps.get("photosphere-linux").?.step),
            .windows => step.dependOn(&b.top_level_steps.get("photosphere-windows").?.step),
            .macos => for ([_][]const u8{ "build:macos", "build:ios" }) |script| {
                const compile_apple_app = b.addSystemCommand(&.{ "bun", "run", script });
                compile_apple_app.setCwd(b.path("apps/photosphere"));
                compile_apple_app.has_side_effects = true;
                step.dependOn(&compile_apple_app.step);
            },
            else => {},
        }
        if (builtin.os.tag != .windows) {
            const windows_check = b.addSystemCommand(&.{
                b.graph.zig_exe,
                "build",
                "photosphere-windows-check",
                "-Dtarget=x86_64-windows",
                "--summary",
                "all",
            });
            windows_check.setCwd(b.path("."));
            windows_check.has_side_effects = true;
            step.dependOn(&windows_check.step);
        }
        // The Windows backend, which needs no platform SDK. The macOS and iOS cores need the Apple SDK, which only a Mac has, so
        // they are built by the app's scripts there.
        for ([_][]const u8{"x86_64-windows"}) |cross_target| {
            const compile_cross = b.addSystemCommand(&.{
                b.graph.zig_exe,
                "build",
                "photosphere-backend",
                b.fmt("-Dtarget={s}", .{cross_target}),
                "--summary",
                "all",
            });
            compile_cross.setCwd(b.path("."));
            compile_cross.has_side_effects = true;
            step.dependOn(&compile_cross.step);
        }
        // The Android app is built by its own script, which generates the NDK libc files the Zig build needs and builds the APK.
        if (builtin.os.tag != .windows) {
            const compile_android_app = b.addSystemCommand(&.{ "bash", "apps/photosphere/scripts/build-android.sh" });
            compile_android_app.setCwd(b.path("."));
            compile_android_app.has_side_effects = true;
            step.dependOn(&compile_android_app.step);
        }
    }
}

//
// The directory the page of Photosphere's app is built into (`bun run bundle:ui` in apps/photosphere), which the core embeds and
// serves to every native app.
//
const photosphere_page_directory = "apps/photosphere-frontend/dist";

//
// Registers Photosphere's steps for a target its core cannot be built for, so asking for one says why instead of reporting an unknown
// step. The packages Photosphere's core is made of include the AWS SDK for C and aws-lc, which are built for Linux, Windows, macOS and iOS,
// macOS natively on a Mac and iOS with the SDK of Xcode.
//
fn addPhotosphereUnavailable(b: *std.Build, target: std.Build.ResolvedTarget) !void {
    const message = if (target.result.os.tag == .ios)
        b.fmt("Photosphere's core for iOS needs Apple's {s} SDK, which comes with Xcode on a Mac and is found with `xcrun --sdk {s} --show-sdk-path`. It was not found here. It holds the AWS SDK for C and aws-lc, whose Apple sources include headers of that SDK, which Zig does not ship. Build for iOS on a Mac with Xcode installed. See third-party/aws/docs/aws-sdk.md.", .{ apple_sdk.sdkName(target.result.os.tag, target.result.abi).?, apple_sdk.sdkName(target.result.os.tag, target.result.abi).? })
    else if (target.result.os.tag == .macos)
        "Photosphere's core for macOS can only be built on a Mac: it holds the AWS SDK for C and aws-lc, whose Apple sources include the Security, Network, CoreFoundation and CoreServices headers of the macOS SDK, which comes with Xcode or its Command Line Tools and is found with `xcrun --sdk macosx --show-sdk-path`. It was not found here."
    else
        "Photosphere's core is built for the machine running the build, for Windows (x86_64 and aarch64), for iOS (on a Mac with Xcode) and for Android (with the NDK's C library as a libc file). See third-party/aws/docs/aws-sdk.md.";
    for ([_][]const u8{ "photosphere-backend", "photosphere-linux", "photosphere-windows", "photosphere-windows-check" }) |name| {
        const step = b.step(name, "Build Photosphere (only for the machine running the build)");
        step.dependOn(&b.addFail(message).step);
    }
}

//
// Runs the unit test program under kcov, which writes a line-coverage report of the packages' own sources (not their tests or their
// dependencies) to the directory.
//
fn addCoverageRun(b: *std.Build, unit_test: *std.Build.Step.Compile, coverage_dir: []const u8) !*std.Build.Step.Run {
    var test_paths: std.ArrayList(u8) = .empty;
    for (packages) |package| {
        // The package's tests, and its vendored third-party code: a dependency's code is not this project's coverage, and its
        // tests run in their own processes, which this kcov does not instrument, so counting it reports it as wholly uncovered.
        for ([_][]const u8{ "src/test", "src/lib/third-party" }) |excluded| {
            if (test_paths.items.len > 0) {
                try test_paths.append(b.allocator, ',');
            }
            try test_paths.appendSlice(b.allocator, b.pathFromRoot(b.fmt("packages-zig/{s}/{s}", .{ package.name, excluded })));
        }
    }
    const run = b.addSystemCommand(&.{
        "kcov",
        b.fmt("--include-path={s}", .{b.pathFromRoot("packages-zig")}),
        b.fmt("--exclude-path={s}", .{test_paths.items}),
        b.pathFromRoot(coverage_dir),
    });
    run.addArtifactArg(unit_test);
    return run;
}

//
// Makes a step that is part of the build but is not a step of its own on the command line: `test` depends on it and it depends on
// the tests of one part.
//
fn internalStep(b: *std.Build, name: []const u8) *std.Build.Step {
    const step = b.allocator.create(std.Build.Step) catch @panic("out of memory");
    step.* = std.Build.Step.init(.{
        .id = .custom,
        .name = name,
        .owner = b,
    });
    return step;
}
