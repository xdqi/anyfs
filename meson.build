project('anyfs-reader', 'c',
    version: '0.1.0',
    default_options: [
        'c_std=gnu11',
        'warning_level=2',
        'b_pie=true',
    ],
)

cc = meson.get_compiler('c')

# --- Dependencies ---

# LKL (pre-built). Either pick an out-of-tree distribution via lkl_dist
# (which maps to ./lkl-<dist>/tools/lkl/) or pass an explicit absolute lkl_root.
# lkl_root_rel is kept relative when derived from lkl_dist so meson is
# happy to pass it to include_directories(); lkl_root is the absolute form
# used everywhere else (find_library dirs, link_args, etc.).
lkl_root = get_option('lkl_root')
lkl_dist = get_option('lkl_dist')
if lkl_root == ''
    if lkl_dist == ''
        error('Set either lkl_dist or lkl_root.')
    endif
    lkl_root_rel = 'lkl-' + lkl_dist + '/tools/lkl'
    lkl_root = meson.current_source_dir() / lkl_root_rel
else
    lkl_root_rel = lkl_root
endif
lkl_shared = get_option('lkl_shared')
# Generated headers (lkl_autoconf.h, lkl/{asm,asm-generic,linux}/) live in
# the dist tree; the public source headers (lkl.h, lkl_host.h, mingw32/)
# live in the kernel source tree at $lkl_src/tools/lkl/include/.
lkl_src = get_option('lkl_src')
lkl_inc = include_directories(lkl_root_rel / 'include')
lkl_src_inc = include_directories(lkl_src / 'tools' / 'lkl' / 'include')
if host_machine.system() == 'windows'
    lkl_mingw_inc = include_directories(lkl_src / 'tools' / 'lkl' / 'include' / 'mingw32')
else
    lkl_mingw_inc = []
endif
is_darwin = host_machine.system() == 'darwin'
if is_darwin
    # macOS: the kernel is the standard ELF build converted to a Mach-O dylib
    # (scripts/macho/build_kernel_dylib.sh), the host side is liblkl-host.a
    # built with zig (build_host_lib.sh), whose lkl_macho_shim.c gives the
    # kernel's lklk_* entry points their usual lkl_* names. The ELF tree
    # (lkl_dist linux-arm64 / linux-amd64) supplies the generated headers;
    # the Darwin lkl_autoconf.h profile in scripts/macho/autoconf shadows the
    # one generated for a Linux host. Executables find the dylib through
    # @rpath (see exe_install_rpath below).
    lkl_macho_dir = get_option('lkl_macho_dir')
    if lkl_macho_dir == ''
        error('macOS builds need -Dlkl_macho_dir (e.g. build/macos/arm64)')
    endif
    if not lkl_macho_dir.startswith('/')
        lkl_macho_dir = meson.current_source_dir() / lkl_macho_dir
    endif
    lkl_lib = declare_dependency(link_args: [
        lkl_macho_dir / 'liblkl-host.a',
        lkl_macho_dir / 'liblkl-kernel.dylib',
    ])
    lkl_mingw_inc = include_directories('scripts/macho/autoconf')
elif lkl_shared
    if host_machine.system() == 'windows'
        # mingw build emits liblkl.dll into tools/lkl/lib/ (alongside the .so
        # on Linux). Link against it directly — mingw-ld synthesises the
        # import library on the fly. Must be copied next to the exes for
        # the runtime loader to find it; build_anyfs.sh handles staging.
        lkl_dll = lkl_root / 'lib' / 'liblkl.dll'
        lkl_lib = declare_dependency(link_args: [lkl_dll])
    else
        lkl_lib = cc.find_library('lkl',
            dirs: [lkl_root / 'lib'],
        )
    endif
else
    lkl_lib = cc.find_library('lkl',
        dirs: [lkl_root],
        static: true,
    )
endif
# LKL needs pthread, rt (Linux), ws2_32 (Windows).
thread_dep = dependency('threads')
if host_machine.system() == 'windows'
    ws2_dep = cc.find_library('ws2_32')
    iphlpapi_dep = cc.find_library('iphlpapi')
    rt_dep = disabler()
    lkl_extra_deps = [ws2_dep, iphlpapi_dep]
    lkl_compile_args = []
else
    rt_dep = cc.find_library('rt', required: false)
    lkl_extra_deps = [rt_dep]
    # The Darwin lkl_autoconf.h profile defines it already.
    lkl_compile_args = is_darwin ? [] : ['-DLKL_HOST_CONFIG_POSIX']
endif
# Arch headers: lkl/asm/syscalls.h. The static source headers live in
# the kernel source tree; the generated uapi/{asm/...} live in the dist.
lkl_arch_inc = include_directories(lkl_src / 'arch' / 'lkl' / 'include')
lkl_arch_gen_inc = include_directories(
    lkl_root_rel / '..' / '..' / 'arch' / 'lkl' / 'include' / 'generated' / 'uapi',
)
# On Windows, mingw32/ must come before the rest so our lkl_autoconf.h
# (without LKL_HOST_CONFIG_POSIX) takes precedence over the Linux one; the
# Darwin profile does the same on macOS.
_lkl_inc_dirs = [lkl_inc, lkl_src_inc, lkl_arch_inc, lkl_arch_gen_inc]
if host_machine.system() == 'windows' or is_darwin
    _lkl_inc_dirs = [lkl_mingw_inc] + _lkl_inc_dirs
endif

# macOS executables load liblkl-kernel.dylib through @rpath: next to them
# (a build or test bundle) and in ../lib (the package layout, like
# $ORIGIN/../lib on Linux). Both are set at link time, so nothing rewrites
# them at install (meson would need install_name_tool). -dead_strip_dylibs
# drops the system frameworks curl links when an image never calls them; -F
# finds their link stubs (scripts/macho/sdk-stubs).
if is_darwin
    exe_install_rpath = ''
    add_project_link_arguments(
        '-Wl,-rpath,@loader_path', '-Wl,-rpath,@loader_path/../lib',
        '-Wl,-dead_strip_dylibs',
        '-F' + meson.current_source_dir() / 'scripts/macho/sdk-stubs/Frameworks',
        language: 'c')
else
    exe_install_rpath = '$ORIGIN/../lib'
endif
lkl_dep = declare_dependency(
    include_directories: _lkl_inc_dirs,
    dependencies: [lkl_lib, thread_dep] + lkl_extra_deps,
    compile_args: lkl_compile_args,
)

# GLib/GIO (optional, from ~/glib static build)
glib_root = get_option('glib_root')
enable_gio = get_option('enable_gio')

if enable_gio
    glib_build = glib_root / 'build-static'
    glib_inc = include_directories(
        glib_root,
        glib_root / 'glib',
        glib_root / 'gio',
        glib_root / 'gobject',
        glib_root / 'gmodule',
        glib_build,
        glib_build / 'glib',
        glib_build / 'gio',  # for gio config headers
    )
    glib_lib = cc.find_library('glib-2.0', dirs: [glib_build / 'glib'], static: true)
    gio_lib = cc.find_library('gio-2.0', dirs: [glib_build / 'gio'], static: true)
    gobject_lib = cc.find_library('gobject-2.0', dirs: [glib_build / 'gobject'], static: true)
    gmodule_lib = cc.find_library('gmodule-2.0', dirs: [glib_build / 'gmodule'], static: true, required: false)

    # GIO's internal deps
    libffi_dep = dependency('libffi', required: false)
    libz_dep = dependency('zlib', required: false)
    libmount_dep = dependency('mount', required: false)
    resolv_lib = cc.find_library('resolv', required: false)
    selinux_dep = dependency('libselinux', required: false)
    pcre2_dep = dependency('libpcre2-8', required: false)
    sysprof_dep = dependency('sysprof-capture-4', required: false)
    if not sysprof_dep.found()
        sysprof_dep = cc.find_library('sysprof-capture-4', required: false)
    endif

    gio_dep = declare_dependency(
        include_directories: glib_inc,
        dependencies: [gio_lib, gobject_lib, glib_lib, gmodule_lib,
                       thread_dep, libffi_dep, libz_dep, libmount_dep,
                       resolv_lib, selinux_dep, pcre2_dep, sysprof_dep],
    )
    gio_args = ['-DANYFS_HAS_GIO=1']
else
    gio_dep = []
    gio_args = []
endif

# Public include directory
anyfs_inc = include_directories('include')

# iconv for the legacy file-name encodings (src/core/anyfs_legacy.c): part of
# glibc on Linux, GNU libiconv from the sysroot on macOS (libSystem has none).
if host_machine.system() == 'windows'
    iconv_dep = []
else
    iconv_dep = dependency('iconv')
endif

# --- QEMU Block Backend (optional) ---
enable_qemu = get_option('enable_qemu')
if enable_qemu
    qemu_root = get_option('qemu_root')
    qemu_build = get_option('qemu_build')
    qemu_shared = get_option('qemu_shared')

    # qemu_build is consumed two ways with conflicting path rules:
    #   - include_directories() (below) rejects an absolute path that points
    #     into the source tree, so it needs the relative form;
    #   - cc.find_library(dirs: [...]) (the qemu shared/static link) requires
    #     an absolute search directory.
    # Keep qemu_build relative for the includes and derive qemu_build_abs for
    # the find_library dirs — same split as lkl_root_rel vs lkl_root above.
    if qemu_build.startswith('/')
        qemu_build_abs = qemu_build
    else
        qemu_build_abs = meson.current_source_dir() / qemu_build
    endif

    qemu_inc = include_directories(
        qemu_root / 'include',
        qemu_build,
        qemu_build / 'qapi',
        qemu_build / 'trace',
    )
    # System headers from QEMU's bundled linux-headers. Only present in the
    # build dir when configure ran on Linux; mingw configure skips the
    # symlink. Probe with the FS module so meson doesn't error out.
    fs = import('fs')
    _qemu_sys_dirs = [qemu_root / 'linux-headers']
    if fs.is_dir(qemu_build / 'linux-headers')
        _qemu_sys_dirs += [qemu_build / 'linux-headers']
    endif
    qemu_sys_inc = include_directories(_qemu_sys_dirs, is_system: true)

    # QEMU is built --enable-curl (block/curl.c -> curl_easy_*). On shared
    # builds libanyfs-qemublk.{so,dll} resolves these internally, but we still
    # list libcurl as a meson dep so the toolchain sysroot path is on the
    # link line; on static builds anyfs-* binaries must pull libcurl in
    # directly to resolve block/curl.c's symbols out of libblock.a.
    # macOS: the frameworks curl links (CoreFoundation, SystemConfiguration)
    # are only in its Libs.private.
    curl_dep = dependency('libcurl', required: true, static: is_darwin)

    if qemu_shared
        # Dynamic linking: use pre-built libanyfs-qemublk.so / libanyfs-qemublk.dll
        anyfs_qemu_lib = cc.find_library('anyfs-qemublk', dirs: [qemu_build_abs])
        glib_sys_dep = dependency('glib-2.0', required: true)
        if host_machine.system() == 'windows'
            qemu_dep = declare_dependency(
                include_directories: [qemu_inc, qemu_sys_inc],
                dependencies: [anyfs_qemu_lib, glib_sys_dep, thread_dep, curl_dep],
            )
        else
            # A host-gcc libanyfs-qemublk.so leaves libaio / liburing
            # undefined (no DT_NEEDED), so consumers link them; the zig
            # build's .so carries both, and listing them is harmless.
            aio_lib = cc.find_library('aio', required: true)
            uring_dep = dependency('liburing', required: false)
            qemu_dep = declare_dependency(
                include_directories: [qemu_inc, qemu_sys_inc],
                dependencies: [anyfs_qemu_lib, glib_sys_dep,
                               thread_dep, rt_dep, aio_lib, curl_dep]
                              + (uring_dep.found() ? [uring_dep] : []),
            )
        endif
    else
        # Static linking: link individual QEMU archives
        qemu_libs = []
        foreach libname : ['qemuutil', 'io', 'qom', 'authz', 'crypto', 'event-loop-base']
            qemu_libs += cc.find_library(libname, dirs: [qemu_build_abs], static: true)
        endforeach

        # libblock.a needs --whole-archive to pull in format driver constructors.
        # Use qemu_build_abs: link_args paths are passed verbatim to the linker,
        # which runs from the build dir, so a relative qemu_build would not
        # resolve (the find_library dirs above are already absolutized).
        # Mach-O linkers spell it -force_load.
        if is_darwin
            qemu_block_link_args = ['-Wl,-force_load,' + qemu_build_abs / 'libblock.a']
        else
            qemu_block_link_args = [
                '-Wl,--whole-archive',
                qemu_build_abs / 'libblock.a',
                '-Wl,--no-whole-archive',
            ]
        endif
        qemu_block_link_args += [
            '-lm',  # needed by some block drivers
            '-lbz2', # needed by dmg driver
        ]

        # External deps needed by QEMU
        zstd_dep = dependency('libzstd', required: true)
        uring_dep = dependency('liburing', required: false)
        # libaio is Linux native AIO; macOS QEMU uses its thread pool.
        aio_lib = cc.find_library('aio', required: not is_darwin)
        glib_sys_dep = dependency('glib-2.0', required: true)
        gthread_dep = dependency('gthread-2.0', required: true)
        z_dep = dependency('zlib', required: true)

        qemu_dep = declare_dependency(
            include_directories: [qemu_inc, qemu_sys_inc],
            dependencies: qemu_libs + [zstd_dep, aio_lib,
                                        glib_sys_dep, gthread_dep, z_dep,
                                        thread_dep, rt_dep, curl_dep] +
                          (uring_dep.found() ? [uring_dep] : []),
            link_args: qemu_block_link_args,
        )
    endif
    qemu_args = ['-DANYFS_HAS_QEMU=1']
else
    qemu_dep = []
    qemu_args = []
    qemu_shared = false
endif

# --- UTF-8 host layer (src/win32) ---
# Every host path and console write goes through the W (UTF-16) APIs on
# Windows; elsewhere the layer is the plain libc call. Core is force-included
# with the output half only (it is also linked into the Electron addon and has
# member calls such as ops->open() that a function-like open() macro would
# rewrite); the CLIs get the full redirect header and a wmain() that hands
# main() UTF-8 arguments.
anyfs_u8_inc = include_directories('src/win32')
anyfs_u8_lib = static_library('anyfs_u8',
    'src/win32/anyfs_u8.c',
    include_directories: anyfs_u8_inc,
)
anyfs_u8_dep = declare_dependency(
    include_directories: anyfs_u8_inc,
    link_with: anyfs_u8_lib,
)
if host_machine.system() == 'windows'
    anyfs_u8_core_args = ['-include',
        meson.project_source_root() / 'src/win32/anyfs_u8_stdio.h']
    anyfs_u8_cli_args = ['-include',
        meson.project_source_root() / 'src/win32/anyfs_u8_redirect.h']
    anyfs_u8_main_args = ['-Dmain=anyfs_tool_main']
    # Link time only: at compile time -municode would also define UNICODE
    # and turn every CreateFile into CreateFileW.
    anyfs_u8_link_args = ['-municode']
else
    anyfs_u8_core_args = []
    anyfs_u8_cli_args = []
    anyfs_u8_main_args = []
    anyfs_u8_link_args = []
endif

if host_machine.system() == 'windows'
    _u8_glib = dependency('glib-2.0', required: false)
    anyfs_u8_main_lib = static_library('anyfs_u8_main',
        'src/win32/anyfs_u8_main.c',
        dependencies: [anyfs_u8_dep, _u8_glib],
        c_args: _u8_glib.found() ? ['-DANYFS_U8_HAVE_GLIB'] : [],
    )
    # Everything a CLI executable needs: the redirect header on every
    # source, main() renamed, and wmain() linked in.
    anyfs_u8_cli_dep = declare_dependency(
        link_whole: anyfs_u8_main_lib,
        dependencies: [anyfs_u8_dep, _u8_glib],
        compile_args: anyfs_u8_cli_args + anyfs_u8_main_args,
        link_args: anyfs_u8_link_args,
    )
else
    anyfs_u8_cli_dep = declare_dependency()
endif

test_u8 = executable('test_u8',
    'tests/unit/test_u8.c',
    dependencies: [anyfs_u8_dep],
    install: false,
)
test('u8', test_u8, suite: 'unit')

# --- Core library ---

anyfs_core_sources = files(
    'src/core/anyfs_kernel.c',
    'src/core/anyfs_backend.c',
    'src/core/anyfs_container.c',
    'src/core/anyfs_mount.c',
    'src/core/anyfs_mount_opts.c',
    'src/core/anyfs_name.c',
    'src/core/anyfs_legacy.c',
    'src/core/raw_backend.c',
    'src/core/anyfs_session.c',
    'src/core/anyfs_strbuf.c',
    'src/core/anyfs_format.c',
    'src/core/anyfs_dm.c',
    'src/core/anyfs_sysfs.c',
    'src/core/anyfs_probe.c',
    'src/core/anyfs_path.c',
    'src/core/anyfs_share.c',
    'src/core/anyfs_tls.c',
)

# libblkid is REQUIRED — anyfs_probe.c always uses it to identify filesystems
# (FSTYPE/LABEL/UUID enrichment + the whole-disk fstype hint). Prefer a
# hand-built archive when blkid_root is set (mingw cross-builds); fall back to
# pkg-config lookup on Linux. A missing blkid is a hard build error.
blkid_root = get_option('blkid_root')
if blkid_root != ''
    _blkid_lib = blkid_root / 'lib/libblkid.a'
    _blkid_inc = blkid_root / 'include'
    if not import('fs').is_file(_blkid_lib)
        error('blkid_root set but @0@ is missing'.format(_blkid_lib))
    endif
    # blkid_root may legitimately live inside the source tree (e.g.
    # build-blkid-mingw64/). meson's include_directories() rejects absolute
    # paths into the source tree, so route the -I flag and -l<archive>
    # through c_args/link_args instead.
    blkid_dep = declare_dependency(
        compile_args: ['-I' + _blkid_inc],
        link_args: [_blkid_lib],
    )
else
    blkid_dep = dependency('blkid', required: true)
endif

if enable_gio
    anyfs_core_sources += files(
        'src/core/gio_backend.c',
    )
endif

if enable_qemu
    anyfs_core_sources += files(
        'src/core/qemu_backend.c',
        'src/core/qemu_thread.c',
    )
    if not qemu_shared
        anyfs_core_sources += files(
            'src/core/qemu_stubs.c',
        )
    endif
endif

# QEMU sources need gnu11 due to osdep.h macros using __COUNTER__
qemu_c_args = enable_qemu ? ['-std=gnu11'] : []

# On mingw, qemu_backend.c #defines __MSYS__ to dodge a struct iovec
# collision between QEMU's osdep.h and LKL's lkl_host.h. That same #define
# makes lkl_host.h include <sys/uio.h>, which mingw doesn't ship — supply an
# empty shim alongside the core sources.
_anyfs_core_inc = [anyfs_inc, include_directories('src/core')]
if host_machine.system() == 'windows' and enable_qemu
    _anyfs_core_inc += [include_directories('include/mingw-shims')]
endif

anyfs_core = static_library('anyfs_core',
    anyfs_core_sources,
    include_directories: _anyfs_core_inc,
    dependencies: [lkl_dep, gio_dep, blkid_dep, anyfs_u8_dep, iconv_dep] + (enable_qemu ? [qemu_dep] : []),
    c_args: ['-DANYFS_CORE_BUILDING', '-fvisibility=hidden']
            + gio_args + qemu_args + anyfs_u8_core_args,
    install: true,
)

anyfs_dep = declare_dependency(
    include_directories: anyfs_inc,
    link_with: anyfs_core,
    dependencies: [lkl_dep, gio_dep, anyfs_u8_dep, iconv_dep] + (enable_qemu ? [qemu_dep] : []),
)

# --- host_proxy (shared between anyfs-ksmbd, anyfs-nfsd, lkl-zerobench) ---
# Pure userspace TCP <-> LKL TCP splice — no virtio-net. Two threads
# (host syscalls + lkl_sys_*), per-conn SPSC rings.
host_proxy_lib = static_library('host_proxy',
    'src/host_proxy/host_proxy.c',
    include_directories: [include_directories('src/host_proxy')],
    dependencies: [lkl_dep, thread_dep],
)
host_proxy_dep = declare_dependency(
    include_directories: include_directories('src/host_proxy'),
    link_with: host_proxy_lib,
    dependencies: [lkl_dep, thread_dep],
)

# --- Tests ---

test_raw_mount_deps = [anyfs_dep]
if host_machine.system() == 'linux'
    test_raw_mount_deps += [dependency('glib-2.0', required: true)]
endif
test_raw_mount = executable('test_raw_mount',
    'tests/test_raw_mount.c',
    include_directories: [anyfs_inc, include_directories('src/core')],
    dependencies: test_raw_mount_deps,
    c_args: gio_args + qemu_args,
)

# Exercises just the bind-mount logic anyfs-nfsd uses to expose each share
# at /<name> — no nfsd, no host_proxy, no NFS client. Lets the pseudo-root
# semantics be validated without an NFS test rig.
test_nfsd_pseudo_root = executable('test_nfsd_pseudo_root',
    'tests/test_nfsd_pseudo_root.c',
    include_directories: anyfs_inc,
    dependencies: [anyfs_dep],
    c_args: gio_args + qemu_args,
)

# --- Unit tests (pure userspace, no LKL boot; run via `meson test --suite unit`) ---
test_path_dsl = executable('test_path_dsl',
    'tests/unit/test_path_dsl.c',
    'src/core/anyfs_path.c',
    include_directories: [anyfs_inc],
    install: false,
)
test('path_dsl', test_path_dsl, suite: 'unit')

test_share_helpers = executable('test_share_helpers',
    'tests/unit/test_share_helpers.c',
    include_directories: [anyfs_inc],
    dependencies: [anyfs_dep],
    c_args: gio_args + qemu_args,
    install: false,
)
test('share_helpers', test_share_helpers, suite: 'unit')

test_tls_ca = executable('test_tls_ca',
    'tests/unit/test_tls_ca.c',
    'src/core/anyfs_tls.c',
    include_directories: [include_directories('src/core'), anyfs_u8_inc],
    install: false,
)
test('tls_ca', test_tls_ca, suite: 'unit')

test_mount_opts = executable('test_mount_opts',
    'tests/unit/test_mount_opts.c',
    'src/core/anyfs_mount_opts.c',
    include_directories: [include_directories('src/core')],
    install: false,
)
test('mount_opts', test_mount_opts, suite: 'unit')

test_name_escape = executable('test_name_escape',
    'tests/unit/test_name_escape.c',
    'src/core/anyfs_name.c',
    include_directories: [include_directories('src/core')],
    install: false,
)
test('name_escape', test_name_escape, suite: 'unit', timeout: 120)

test_legacy = executable('test_legacy',
    'tests/unit/test_legacy.c',
    'src/core/anyfs_legacy.c',
    'src/core/anyfs_name.c',
    include_directories: [anyfs_inc, include_directories('src/core')],
    dependencies: [iconv_dep],
    install: false,
)
test('legacy', test_legacy, suite: 'unit')

# Opens images by host path through the core (backend and mode from the
# command line); tests/wine/u8-cli.sh runs it with non-ASCII paths.
if host_machine.system() == 'windows'
    test_open_paths = executable('test_open_paths',
        'tests/test_open_paths.c',
        dependencies: [anyfs_dep, anyfs_u8_cli_dep],
        c_args: gio_args + qemu_args,
        install: false,
    )
endif

bench_backends = executable('bench_backends',
    'tests/bench_backends.c',
    include_directories: [anyfs_inc, include_directories('src/core')],
    dependencies: [anyfs_dep],
    c_args: gio_args + qemu_args,
)

# POSIX-only harnesses (mkstemp/pwrite/sockets); Windows is covered by
# running bench_backends.exe under wine.
if host_machine.system() != 'windows'
    test_session_reopen = executable('test_session_reopen',
        'tests/test_session_reopen.c',
        include_directories: [anyfs_inc],
        dependencies: [anyfs_dep],
        c_args: gio_args + qemu_args,
        install: false,
    )
    test('session_reopen', test_session_reopen, suite: 'unit', timeout: 120)

    test_session_whole_part = executable('test_session_whole_part',
        'tests/test_session_whole_part.c',
        include_directories: [anyfs_inc],
        dependencies: [anyfs_dep],
        c_args: gio_args + qemu_args,
        install: false,
    )
    test('session_whole_part', test_session_whole_part, suite: 'unit', timeout: 120)

    test_session_ro_mount = executable('test_session_ro_mount',
        'tests/test_session_ro_mount.c',
        include_directories: [anyfs_inc],
        dependencies: [anyfs_dep],
        c_args: gio_args + qemu_args,
        install: false,
    )
    test('session_ro_mount', test_session_ro_mount, suite: 'unit', timeout: 120)

    # Built with the TS glue: names are checked where every UI backend sees
    # them. The glue defines main() for wasm's PROXY_TO_PTHREAD; rename it.
    ts_glue_lib = static_library('ts_glue',
        'ts/native/anyfs_ts.c',
        include_directories: [anyfs_inc, include_directories('src/core')],
        dependencies: [anyfs_dep],
        c_args: gio_args + qemu_args + ['-Dmain=anyfs_ts_main_unused'],
        install: false,
    )
    test_session_names = executable('test_session_names',
        'tests/test_session_names.c',
        include_directories: [anyfs_inc],
        link_with: ts_glue_lib,
        dependencies: [anyfs_dep],
        c_args: gio_args + qemu_args,
        install: false,
    )
    test('session_names', test_session_names,
        args: [files('tests/make_names_image.py')],
        suite: 'unit', timeout: 120)

    test('sysroot_fetch', find_program('tests/test_sysroot_fetch.sh'), suite: 'unit')
    # Build-script helper: CC launcher for mingw LKL builds through sccache.
    test('lkl_mingw_cc', find_program('tests/test_lkl_mingw_cc.sh'), suite: 'unit')
    # Build-script gates for the zig/glibc-floor toolchain (skip without zig).
    # On a cold zig cache they first build compiler_rt, glibc stubs and (for
    # zig_cc) libc++: 18 s and 35 s on 4 cores, past meson's 30 s default.
    test('check_linux_abi', find_program('tests/test_check_linux_abi.sh'), suite: 'unit', timeout: 300)
    test('zig_cc', find_program('tests/test_zig_cc.sh'), suite: 'unit', timeout: 300)
    test('lkl_linux_cc', find_program('tests/test_lkl_linux_cc.sh'), suite: 'unit')

    if enable_qemu
        test_qemu_thread = executable('test_qemu_thread',
            'tests/test_qemu_thread.c',
            include_directories: [anyfs_inc, include_directories('src/core')],
            dependencies: [anyfs_dep],
            c_args: qemu_args,
            install: false,
        )
        test('qemu_thread_basic', test_qemu_thread, args: ['basic'],
             suite: 'unit', timeout: 120)
        test('qemu_thread_watchdog', test_qemu_thread, args: ['watchdog'],
             suite: 'unit', timeout: 60)
    endif
endif

if enable_qemu
    test_qemu_mount = executable('test_qemu_mount',
        'tests/test_qemu_mount.c',
        include_directories: [anyfs_inc, include_directories('src/core')],
        dependencies: [anyfs_dep],
        c_args: qemu_args,
    )
endif

# --- Benchmarks (zerobench / loopbench / shmem-relay-bench) ---
# Diagnostic harnesses isolating each layer of the SMB/NFS data path:
#   lkl-zerobench         : upper-bound host_proxy throughput probe
#   lkl-loopbench         : pure LKL loopback (no host_proxy) baseline
#   lkl-shmem-relay-bench : abandoned kthread+ring relay experiment
# install=false on all three — these are dev tools, not shipped binaries.
lkl_zerobench = executable('lkl-zerobench',
    'src/bench/zerobench.c',
    include_directories: [anyfs_inc],
    dependencies: [lkl_dep, thread_dep, host_proxy_dep],
    link_with: [anyfs_core],
    install: false,
)
lkl_loopbench = executable('lkl-loopbench',
    'src/bench/loopbench.c',
    include_directories: [anyfs_inc],
    dependencies: [lkl_dep, thread_dep],
    link_with: [anyfs_core],
    install: false,
)
lkl_shmem_relay_bench = executable('lkl-shmem-relay-bench',
    'src/bench/shmem_relay_bench.c',
    include_directories: [anyfs_inc],
    dependencies: [lkl_dep, thread_dep],
    link_with: [anyfs_core],
    install: false,
)

# --- anyfs-lspart (standalone partition lister) ---
subdir('src/lspart')

# --- ksmbd SMB3 server (LKL + ksmbd-tools) ---
enable_ksmbd = get_option('enable_ksmbd')
if enable_ksmbd
    ksmbd_tools_root = get_option('ksmbd_tools_root')
    ksmbd_tools_inc_dirs = [
        ksmbd_tools_root / 'include',
        ksmbd_tools_root,
    ]
    if host_machine.system() == 'windows'
        ksmbd_tools_inc_dirs += ['src/ksmbd/win32-compat']
    elif is_darwin
        ksmbd_tools_inc_dirs += ['src/ksmbd/darwin-compat']
    endif
    ksmbd_tools_inc = include_directories(ksmbd_tools_inc_dirs)

    glib_sys_dep2 = dependency('glib-2.0', required: true)

    # ksmbd-tools source files (no libnl dependency - we use ksmbd_ipc.c)
    ksmbd_tools_sources = files(
        ksmbd_tools_root / 'mountd/worker.c',
        ksmbd_tools_root / 'mountd/rpc.c',
        ksmbd_tools_root / 'mountd/rpc_srvsvc.c',
        ksmbd_tools_root / 'mountd/rpc_wkssvc.c',
        ksmbd_tools_root / 'mountd/rpc_samr.c',
        ksmbd_tools_root / 'mountd/rpc_lsarpc.c',
        ksmbd_tools_root / 'mountd/smbacl.c',
        ksmbd_tools_root / 'tools/management/user.c',
        ksmbd_tools_root / 'tools/management/share.c',
        ksmbd_tools_root / 'tools/management/session.c',
        ksmbd_tools_root / 'tools/management/tree_conn.c',
        ksmbd_tools_root / 'tools/config_parser.c',
    )

    # tools.c compiled separately with main renamed to avoid conflict
    ksmbd_tools_lib = static_library('ksmbd_tools_lib',
        ksmbd_tools_root / 'tools/tools.c',
        include_directories: [ksmbd_tools_inc],
        dependencies: [glib_sys_dep2],
        c_args: [
            '-DSYSCONFDIR="/etc"',
            '-DRUNSTATEDIR="/run"',
            '-DHAVE_CONFIG_H',
            '-I' + meson.current_build_dir(),
            '-Wno-pointer-sign',
            '-Dmain=ksmbd_tools_main_unused',
        ] + anyfs_u8_cli_args,
    )

    # config.h for ksmbd-tools (no KRB5)
    ksmbd_config = configure_file(
        output: 'config.h',
        configuration: configuration_data(),
    )
    ksmbd_config_inc = include_directories('.')

    fastsync_srcs = ['src/ksmbd/fastsync_win.c']
    fastsync_link_args = []
    if host_machine.system() == 'windows'
        fastsync_link_args += ['-lsynchronization']
    endif

    lkl_ksmbd = executable('anyfs-ksmbd',
        'src/ksmbd/ksmbd_main.c',
        'src/ksmbd/ksmbd_ipc.c',
        'src/ksmbd/ksmbd_stubs.c',
        'src/server_common/server_common.c',
        fastsync_srcs,
        ksmbd_tools_sources,
        include_directories: [anyfs_inc, ksmbd_tools_inc,
                              include_directories('src/server_common')],
        dependencies: [lkl_dep, glib_sys_dep2, thread_dep, host_proxy_dep,
                       anyfs_u8_dep, anyfs_u8_cli_dep],
        link_with: [ksmbd_tools_lib, anyfs_core],
        link_args: fastsync_link_args,
        c_args: [
            '-DSYSCONFDIR="/etc"',
            '-DRUNSTATEDIR="/run"',
            '-DHAVE_CONFIG_H',
            '-I' + meson.current_build_dir(),
            '-Wno-pointer-sign',
        ],
        install: true,
        install_rpath: exe_install_rpath,
    )
endif

# --- NFSv4 server (LKL nfsd, no external tools needed) ---
if enable_ksmbd  # reuses same LKL build with NFSD config
    # Data path is host_proxy (host TCP <-> LKL TCP on lo); no virtio-net
    # on the path.
    lkl_nfsd = executable('anyfs-nfsd',
        'src/nfsd/nfsd_main.c',
        'src/server_common/server_common.c',
        include_directories: [anyfs_inc,
                              include_directories('src/server_common')],
        dependencies: [lkl_dep, thread_dep, host_proxy_dep, anyfs_u8_dep,
                       anyfs_u8_cli_dep],
        link_with: [anyfs_core],
        install: true,
        install_rpath: exe_install_rpath,
    )
endif

# --- FUSE Frontend (anyfs-fuse) ---
enable_fuse = get_option('enable_fuse')
if enable_fuse
    fuse3_dep = dependency('fuse3', required: true)
    fuse_flags = []
    fuse_deps = [lkl_dep, fuse3_dep]
    if enable_qemu
        fuse_deps += [qemu_dep]
        fuse_flags += ['-DANYFS_HAS_QEMU=1']
    endif

    anyfs_fuse = executable('anyfs-fuse',
        'src/fuse/fuse_main.c',
        include_directories: [anyfs_inc],
        dependencies: fuse_deps,
        link_with: [anyfs_core],
        c_args: fuse_flags + qemu_args + gio_args,
        install: true,
        install_rpath: exe_install_rpath,
    )
endif
