"""Prepare a Zig compilation unit for the C/C++ toolchain's ThinLTO link."""

load("@bazel_features//:features.bzl", "bazel_features")
load("@llvm//:module_split.bzl", "split_llvm_module")
load("@rules_cc//cc/common:cc_common.bzl", "cc_common")
load(":cc_codegen.bzl", "zig_llvm_machine_flags")
load(":cc_common.bzl", "cc_common_ext")
load(":semver.bzl", "semver")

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

def zig_thin_lto_validate(ctx, *, zigtoolchaininfo, settings, root_module):
    """Check the Zig settings and output modes supported by the raw bitcode path.

    Args:
        ctx: Zig rule context.
        zigtoolchaininfo: Resolved Zig compiler toolchain.
        settings: Active Zig build settings.
        root_module: Root Zig module and its transitive module specifications.
    """
    if not bazel_features.cc.cc_common_is_in_rules_cc:
        fail("Zig ThinLTO requires Bazel 9 or newer for rules_cc's LTO APIs.")
    version = zigtoolchaininfo.zig_version

    # Zig 0.18 replaces the verbose LLVM output flags with object formats.
    if not version.startswith("0.17.") or not semver.gte(version, "0.17.1"):
        fail("ThinLTO currently requires Zig 0.17.x (at least 0.17.1).")
    if settings.cc_codegen_partitions < 1:
        fail("C/C++ toolchain code generation partitions must be at least 1, got {}.".format(settings.cc_codegen_partitions))
    if ctx.attr.csrcs or ctx.attr.copts:
        fail("ThinLTO requires C sources in cc_library dependencies rather than csrcs/copts.")
    if ctx.file.linker_script or ctx.attr.emit_asm:
        fail("ThinLTO does not support linker_script or auxiliary assembly output.")

    # These flags would change the raw output or target that the preparation
    # action expects.
    options = list(settings.args)
    for module in [root_module.module_context] + root_module.transitive_module_contexts.to_list():
        options.extend(module.zigopts)
    for option in options:
        if option in ("-fno-llvm", "-flibllvm", "-flld", "-fno-PIC", "-target") or option.startswith(("-ofmt=", "-flto", "-femit-", "-fno-emit-", "--verbose-llvm-bc")):
            fail("ThinLTO cannot be combined with Zig option '{}'.".format(option))

def zig_thin_lto_prelink(
        ctx,
        *,
        raw,
        cc_toolchain,
        feature_configuration,
        mode,
        arch,
        partitions = 1,
        splitter = None,
        split_strategy = "callgraph",
        name = None):
    """Prepare raw bitcode for rules_cc's indexing and backend actions.

    Zig's raw bitcode has no ThinLTO summaries. When `partitions > 1`, split
    the raw bitcode into `partitions` shards first (with `clone_constants = "none"`
    so ThinLink sees accurate cross-module symbol definitions) and run prelink
    optimization and summary generation in parallel so distributed ThinLTO
    indexes and compiles all shards concurrently.

    Args:
        ctx: Zig rule context.
        raw: Frontend bitcode emitted by Zig.
        cc_toolchain: Resolved C/C++ toolchain for the cpp_link execution group.
        feature_configuration: C/C++ features active for this target.
        mode: Active Zig optimization mode.
        arch: Zig target architecture.
        partitions: Number of bitcode shards to split into before ThinLTO prelink (`>= 1`).
        splitter: Executable `File` or `FilesToRunProvider` for `@llvm//tools:module_split`.
        split_strategy: Partitioning strategy passed to `split_llvm_module`.
        name: Base name for generated shard and bitcode object filenames (defaults to `ctx.label.name`).

    Returns:
        CcCompilationOutputs containing the bitcode object(s) and their LTO metadata.
    """
    if partitions < 1:
        fail("Zig ThinLTO partitions must be at least 1, got {}.".format(partitions))

    output_name = name or ctx.label.name
    compile_flags = ctx.fragments.cpp.copts + ctx.fragments.cpp.conlyopts + [_OPTIMIZATION[mode]] + zig_llvm_machine_flags(arch)
    execution_requirements = {tag: "" for tag in ctx.attr.tags}

    shards = split_llvm_module(
        actions = ctx.actions,
        src = raw,
        name = output_name,
        num_partitions = partitions,
        splitter = splitter,
        strategy = split_strategy,
        prepass = "none" if mode == "debug" else "dce-merge",
        # Never pre-clone available_externally constants into ThinLTO inputs:
        # irsymtab would report them defined and let ThinLink internalize owners.
        clone_constants = "none",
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
            exec_group = "cpp_link",
            user_compile_flags = compile_flags,
            execution_requirements = execution_requirements,
            mnemonic = "ZigThinLTOPrepare",
            progress_message = "Preparing Zig ThinLTO bitcode %{label}",
        )

    width = max(2, len(str(len(shards) - 1)))
    part_outputs = []
    for index, shard in enumerate(shards):
        part_name = "{}.part_{}".format(output_name, _zero_pad(index, width))
        part_outputs.append(
            cc_common_ext.llvm_ir_compile(
                actions = ctx.actions,
                feature_configuration = feature_configuration,
                cc_toolchain = cc_toolchain,
                src = shard,
                name = part_name,
                use_pic = True,
                exec_group = "cpp_link",
                user_compile_flags = compile_flags,
                execution_requirements = execution_requirements,
                mnemonic = "ZigThinLTOPrepare",
                progress_message = "Preparing Zig ThinLTO bitcode %{output}",
            ),
        )
    return cc_common.merge_compilation_outputs(compilation_outputs = part_outputs)
