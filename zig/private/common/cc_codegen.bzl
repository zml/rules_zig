"""Compile Zig IR using the resolved C/C++ toolchain."""

load("@llvm//:module_split.bzl", "split_llvm_module")
load("@rules_cc//cc/common:cc_common.bzl", "cc_common")
load(":cc_common.bzl", "cc_common_ext")
load(":semver.bzl", "semver")

# Match Zig's LLVM IR pipeline for each mode. For ReleaseSmall, -Oz selects
# Zig's size pipeline even though Clang chooses its own machine optimization level.
# https://codeberg.org/ziglang/zig/src/tag/0.17.1/src/zig_llvm.cpp#L370-L378
# https://github.com/llvm/llvm-project/blob/llvmorg-22.1.8/clang/lib/CodeGen/BackendUtil.cpp#L618-L625
_OPTIMIZATION = {
    "debug": "-O0",
    "release_safe": "-O3",
    "release_fast": "-O3",
    "release_small": "-Oz",
}

def _zero_pad(value, width):
    text = str(value)
    if len(text) >= width:
        return text
    return ("0" * (width - len(text))) + text

def _has_lto_flag(flags):
    enabled = False
    for flag in flags:
        if flag == "-fno-lto":
            enabled = False
        elif flag == "-flto" or flag.startswith("-flto="):
            enabled = True
    return enabled

def zig_cc_codegen_validate(ctx, *, zigtoolchaininfo, settings, root_module):
    """Reject configurations the raw-IR adapter cannot preserve.

    Args:
        ctx: Zig rule context.
        zigtoolchaininfo: Resolved Zig SDK.
        settings: Active Zig settings.
        root_module: Root module and its transitive module specifications.
    """
    if not semver.gte(zigtoolchaininfo.zig_version, "0.17.1"):
        fail("C/C++ toolchain code generation requires Zig 0.17.1 or later.")
    if settings.cc_codegen_partitions < 1:
        fail("C/C++ toolchain code generation partitions must be at least 1, got {}.".format(settings.cc_codegen_partitions))
    if ctx.attr.csrcs or ctx.attr.copts:
        fail("C/C++ toolchain code generation requires C sources in cc_library dependencies rather than csrcs/copts.")
    if ctx.file.linker_script or ctx.attr.emit_asm:
        fail("C/C++ toolchain code generation does not support linker_script or auxiliary assembly output.")

    options = list(settings.args)
    for module in [root_module.module_context] + root_module.transitive_module_contexts.to_list():
        options.extend(module.zigopts)

    # -flld: Zig backend/linker overrides can break that handoff;
    # -flto: must instead comes from the C/C++ toolchain that performs optimization and linking.
    # -ffuzz: needs Zig's fuzzing runtime integration
    # --debug-rt: cannot control our separately selected compiler-rt mode.
    for option in options:
        if option in ("-fno-llvm", "-flibllvm", "-flld", "-fno-PIC", "-target", "-ffuzz", "--debug-rt") or option.startswith(("-ofmt=", "-flto", "-femit-", "-fno-emit-", "--verbose-llvm-", "--debug-rt=")):
            fail("C/C++ toolchain code generation cannot be combined with Zig option '{}'.".format(option))

def zig_llvm_machine_flags(arch):
    """Return Zig target-machine options for native and ThinLTO backend actions."""

    # Match Zig's RISC-V workaround for machine-outliner miscompilations in its
    # standard-library tests. This target-machine setting is not carried by raw
    # bitcode, so apply it when Clang emits machine code for either endianness.
    # https://codeberg.org/ziglang/zig/src/tag/0.17.1/src/codegen/llvm.zig#L649
    # https://codeberg.org/ziglang/zig/src/tag/0.17.1/lib/std/Target.zig#L1582-L1598
    if arch in ("riscv32", "riscv32be", "riscv64", "riscv64be"):
        return ["-mllvm", "-enable-machine-outliner=never"]
    return []

def zig_cc_codegen(
        ctx,
        *,
        raw,
        output = None,
        cc_toolchain,
        feature_configuration,
        mode,
        arch,
        user_compile_flags = [],
        partitions = 1,
        splitter = None,
        split_strategy = "callgraph",
        object_extension = ".o",
        name = None):
    """Register Clang compilation(s) in the C/C++ compile execution group.

    When `partitions > 1`, splits the raw LLVM bitcode module into `partitions`
    shards using `@llvm//:module_split.bzl` before invoking Clang in parallel on
    each shard and merging the resulting compilation outputs.

    Compiler/IR compatibility and target alignment belong to the caller.
    Configure an explicit code model on both toolchains: Zig records it in IR,
    but Clang selects its target machine's code model from its command line.
    https://github.com/llvm/llvm-project/blob/llvmorg-22.1.8/clang/lib/CodeGen/BackendUtil.cpp#L618-L631

    Match the calling ABI across the link as well. For example, Zig selects
    ELFv2 for powerpc64 Linux, which can require -mabi=elfv2 on the C/C++ toolchain.
    https://codeberg.org/ziglang/zig/src/tag/0.17.1/src/target.zig#L740-L741

    This uses the toolchain's C action configuration, not cc_common.compile,
    whose source classification does not accept LLVM bitcode.

    Args:
        ctx: Zig rule context.
        raw: Raw bitcode input.
        output: Declared single object output (only valid when `partitions == 1`).
        cc_toolchain: C/C++ toolchain from the cpp_compile execution group.
        feature_configuration: Compilation features, with distributed ThinLTO disabled.
        mode: Zig optimization mode.
        arch: Zig target architecture.
        user_compile_flags: Additional caller flags, after the C/C++ configuration flags.
        partitions: Number of bitcode shards to split into before Clang codegen (`>= 1`).
        splitter: Executable `File` or `FilesToRunProvider` for `@llvm//tools:module_split`.
        split_strategy: Partitioning strategy passed to `split_llvm_module`.
        object_extension: Object file extension when declaring outputs (e.g. `".o"`, `".obj"`).
        name: Base name for generated shard and object filenames (defaults to `ctx.label.name`).

    Returns:
        CcCompilationOutputs containing the native or bitcode object(s).
    """
    if "clang" not in cc_toolchain.compiler:
        fail("Zig C/C++ toolchain code generation requires Clang, got '{}'.".format(cc_toolchain.compiler))
    if partitions < 1:
        fail("Zig C/C++ toolchain code generation partitions must be at least 1, got {}.".format(partitions))
    if partitions > 1 and output != None:
        fail("Zig C/C++ toolchain code generation cannot accept a single explicit output when partitions > 1.")

    # Zig emits PIC IR on the C/C++ link path; select the matching target machine.
    flags = [_OPTIMIZATION[mode], "-fPIC"]

    # Zig enables function merging in non-Debug LLVM pipelines; Clang defaults
    # to disabling it. Raw bitcode does not carry this pipeline setting, so
    # request it here to preserve Zig's merging of equivalent functions.
    # https://codeberg.org/ziglang/zig/src/tag/0.17.1/src/zig_llvm.cpp#L290
    if mode != "debug":
        flags.extend(["-Xclang", "-fmerge-functions"])

        # Zig adds DWARF discriminators in optimized builds so sample profiles can
        # distinguish paths on the same source line. Ask Clang to run that pass.
        # https://codeberg.org/ziglang/zig/src/tag/0.17.1/src/zig_llvm.cpp#L328-L330
        flags.append("-fdebug-info-for-profiling")

    flags.extend(zig_llvm_machine_flags(arch))
    compile_flags = ctx.fragments.cpp.copts + ctx.fragments.cpp.conlyopts + flags + user_compile_flags
    execution_requirements = {tag: "" for tag in ctx.attr.tags}
    output_name = name or ctx.label.name

    shards = split_llvm_module(
        actions = ctx.actions,
        src = raw,
        name = output_name,
        num_partitions = partitions,
        splitter = splitter,
        strategy = split_strategy,
        prepass = "none" if mode == "debug" else "dce-merge",
        clone_constants = "none" if _has_lto_flag(compile_flags) else "available_externally",
        exec_group = "cpp_compile",
        execution_requirements = execution_requirements,
    )

    if len(shards) == 1:
        return cc_common_ext.llvm_ir_compile(
            actions = ctx.actions,
            feature_configuration = feature_configuration,
            cc_toolchain = cc_toolchain,
            src = shards[0],
            name = output_name,
            use_pic = True,
            exec_group = "cpp_compile",
            output = output or ctx.actions.declare_file(output_name + object_extension),
            user_compile_flags = compile_flags,
            execution_requirements = execution_requirements,
            mnemonic = "ZigClangCompile",
            progress_message = "Compiling Zig LLVM IR %{output}",
        )

    width = max(2, len(str(len(shards) - 1)))
    part_outputs = []
    for index, shard in enumerate(shards):
        part_name = "{}.part_{}".format(output_name, _zero_pad(index, width))
        part_output = ctx.actions.declare_file(part_name + object_extension)
        part_outputs.append(
            cc_common_ext.llvm_ir_compile(
                actions = ctx.actions,
                feature_configuration = feature_configuration,
                cc_toolchain = cc_toolchain,
                src = shard,
                name = part_name,
                use_pic = True,
                exec_group = "cpp_compile",
                output = part_output,
                user_compile_flags = compile_flags,
                execution_requirements = execution_requirements,
                mnemonic = "ZigClangCompile",
                progress_message = "Compiling Zig LLVM IR %{output}",
            ),
        )
    return cc_common.merge_compilation_outputs(compilation_outputs = part_outputs)
