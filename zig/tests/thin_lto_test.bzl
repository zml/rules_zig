"""Analysis tests for Zig's handoff to the C/C++ ThinLTO pipeline."""

load("@bazel_features//:features.bzl", "bazel_features")
load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")
load("@rules_cc//cc/common:cc_info.bzl", "CcInfo")
load("//zig:defs.bzl", "zig_configure_test")
load(":util.bzl", "assert_find_action", "canonical_label")

_FEATURES = "//command_line_option:features"
_PARTITIONS_SETTING = canonical_label("@//zig/settings:cc_codegen_partitions")
_SETTINGS = {
    _FEATURES: ["thin_lto", "-thin_lto_all_linkstatic_use_shared_nonlto_backends"],
    "//command_line_option:platforms": canonical_label("@//zig/tests/platforms:x86_64-linux"),
    canonical_label("@//zig/settings:use_cc_common_link"): False,
    canonical_label("@zig_toolchains//:version"): "0.17.1",
}

def _binary_test_impl(ctx):
    env = analysistest.begin(ctx)
    emit = assert_find_action(env, "ZigEmitBitcode")
    prepare = assert_find_action(env, "ZigThinLTOPrepare")
    runtime = assert_find_action(env, "ZigCompilerRuntime")
    index = assert_find_action(env, "CppLTOIndexing")
    backend = assert_find_action(env, "CcLtoBackendCompile")
    link = assert_find_action(env, "CppLink")
    if emit and prepare and runtime and index and backend and link:
        raw = emit.outputs.to_list()[0]
        asserts.true(env, "--verbose-llvm-bc=" + raw.path in emit.argv)
        asserts.true(env, raw in prepare.inputs.to_list())
        prepared = {file.basename: file for file in prepare.outputs.to_list()}
        asserts.equals(env, ["binary.indexing.o", "binary.o"], sorted(prepared))
        asserts.true(env, "-flto=thin" in prepare.argv)
        asserts.true(env, prepared.get("binary.indexing.o") in index.inputs.to_list())
        asserts.true(env, prepared.get("binary.o") in backend.inputs.to_list())
        asserts.true(env, "-fno-omit-frame-pointer" in prepare.argv)
        asserts.true(env, "-fno-omit-frame-pointer" in backend.argv)
        runtime_object = runtime.outputs.to_list()[0]
        asserts.true(env, runtime_object in link.inputs.to_list())
        asserts.false(env, runtime_object in backend.inputs.to_list())
    return analysistest.end(env)

_binary_test = analysistest.make(
    _binary_test_impl,
    config_settings = _SETTINGS | {"//command_line_option:conlyopt": ["-fno-omit-frame-pointer"]},
)

def _archive_test_impl(ctx):
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    prepare = assert_find_action(env, "ZigThinLTOPrepare")
    if prepare:
        full = [file for file in prepare.outputs.to_list() if file.basename == "library.o"][0]
        linker_inputs = target[CcInfo].linking_context.linker_inputs.to_list()
        library = [linker_input for linker_input in linker_inputs if linker_input.owner == target.label][0].libraries[0]
        members = library.objects or library.pic_objects
        asserts.equals(env, [full], members)
        asserts.equals(env, ["liblibrary.a"], [file.basename for file in target[DefaultInfo].files.to_list()])
    return analysistest.end(env)

_archive_test = analysistest.make(_archive_test_impl, config_settings = _SETTINGS)

def _archive_consumer_test_impl(ctx):
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    index = assert_find_action(env, "CppLTOIndexing")
    if index:
        indexing_path = target.label.package + "/library.indexing.o"
        zig_indexing_files = [file for file in index.inputs.to_list() if file.short_path == indexing_path]
        asserts.equals(env, 1, len(zig_indexing_files), "The consumer must index the Zig archive member.")
        if zig_indexing_files:
            zig_object_path = zig_indexing_files[0].path.removesuffix(".indexing.o") + ".o"
            zig_backends = [
                action
                for action in analysistest.target_actions(env)
                if action.mnemonic == "CcLtoBackendCompile" and zig_object_path in action.argv
            ]
            asserts.equals(env, 1, len(zig_backends), "The consumer must compile a backend for the full Zig object.")
    return analysistest.end(env)

_archive_consumer_test = analysistest.make(_archive_consumer_test_impl, config_settings = _SETTINGS)

def _disabled_test_impl(ctx):
    env = analysistest.begin(ctx)
    assert_find_action(env, "ZigBuildExe")
    asserts.false(env, any([action.mnemonic == "ZigThinLTOPrepare" for action in analysistest.target_actions(env)]))
    return analysistest.end(env)

_disabled_test = analysistest.make(
    _disabled_test_impl,
    config_settings = _SETTINGS | {_FEATURES: ["-thin_lto"]},
)

def _incremental_test_impl(ctx):
    env = analysistest.begin(ctx)
    asserts.expect_failure(env, "ThinLTO is incompatible with incremental Zig compilation.")
    return analysistest.end(env)

_incremental_test = analysistest.make(
    _incremental_test_impl,
    expect_failure = True,
    config_settings = _SETTINGS | {canonical_label("@//zig/settings:incremental"): True},
)

def _split_binary_test_impl(ctx):
    env = analysistest.begin(ctx)
    emit = assert_find_action(env, "ZigEmitBitcode")
    split = assert_find_action(env, "LlvmModuleSplit")
    runtime = assert_find_action(env, "ZigCompilerRuntime")
    index = assert_find_action(env, "CppLTOIndexing")
    link = assert_find_action(env, "CppLink")
    actions = analysistest.target_actions(env)
    prepares = [action for action in actions if action.mnemonic == "ZigThinLTOPrepare"]
    backends = [action for action in actions if action.mnemonic == "CcLtoBackendCompile"]
    asserts.equals(env, 3, len(prepares))
    asserts.equals(env, 3, len(backends))
    if emit and split and runtime and index and link:
        raw = emit.outputs.to_list()[0]
        asserts.true(env, raw in split.inputs.to_list())
        asserts.true(env, "--clone-constants=none" in split.argv)
        shards = split.outputs.to_list()
        asserts.equals(env, 3, len(shards))
        index_inputs = index.inputs.to_list()
        for shard in shards:
            consumers = [action for action in prepares if shard in action.inputs.to_list()]
            asserts.equals(env, 1, len(consumers))
            if consumers:
                prep_outputs = consumers[0].outputs.to_list()
                indexing_files = [file for file in prep_outputs if file.basename.endswith(".indexing.o")]
                full_files = [file for file in prep_outputs if not file.basename.endswith(".indexing.o")]
                asserts.equals(env, 1, len(indexing_files))
                asserts.equals(env, 1, len(full_files))
                if indexing_files:
                    asserts.true(env, indexing_files[0] in index_inputs)
                if full_files:
                    matching_backends = [action for action in backends if full_files[0] in action.inputs.to_list()]
                    asserts.equals(env, 1, len(matching_backends))
        runtime_object = runtime.outputs.to_list()[0]
        asserts.true(env, runtime_object in link.inputs.to_list())
    return analysistest.end(env)

_split_binary_test = analysistest.make(
    _split_binary_test_impl,
    config_settings = _SETTINGS | {
        _PARTITIONS_SETTING: 3,
    },
)

def _split_archive_test_impl(ctx):
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    split = assert_find_action(env, "LlvmModuleSplit")
    prepares = [action for action in analysistest.target_actions(env) if action.mnemonic == "ZigThinLTOPrepare"]
    asserts.equals(env, 3, len(prepares))
    if split:
        asserts.true(env, "--clone-constants=none" in split.argv)
        expected_full = [
            file
            for action in prepares
            for file in action.outputs.to_list()
            if not file.basename.endswith(".indexing.o")
        ]
        linker_inputs = target[CcInfo].linking_context.linker_inputs.to_list()
        library = [linker_input for linker_input in linker_inputs if linker_input.owner == target.label][0].libraries[0]
        members = library.objects or library.pic_objects
        asserts.equals(env, len(expected_full), len(members))
        for obj in expected_full:
            asserts.true(env, obj in members)
    return analysistest.end(env)

_split_archive_test = analysistest.make(
    _split_archive_test_impl,
    config_settings = _SETTINGS | {
        _PARTITIONS_SETTING: 3,
    },
)

def thin_lto_test_suite(name):
    """Declare checks for a configuration with a ThinLTO-capable C++ toolchain.

    Args:
        name: Name of the test suite.
    """

    # Scope the LLVM toolchain to these checks and skip the Bazel 8 native API.
    tests = []
    for suffix, test_rule, target in [
        ("binary", _binary_test, "simple-binary:binary"),
        ("archive", _archive_test, "simple-library:library"),
        ("archive_consumer", _archive_consumer_test, "simple-library:consumer"),
        ("disabled", _disabled_test, "simple-binary:binary"),
        ("incremental", _incremental_test, "simple-binary:binary"),
        ("split_binary", _split_binary_test, "simple-binary:binary"),
        ("split_archive", _split_archive_test, "simple-library:library"),
    ]:
        test_name = name + "_" + suffix
        test_rule(
            name = test_name + "_actual",
            size = "small",
            tags = ["manual"],
            target_under_test = "//zig/tests/" + target,
        )
        zig_configure_test(
            name = test_name,
            size = "small",
            actual = test_name + "_actual",
            extra_toolchains = ["@llvm//toolchain:linux_x86_64_to_linux_x86_64"],
            target_compatible_with = [
                "@platforms//os:linux",
                "@platforms//cpu:x86_64",
            ] if bazel_features.cc.cc_common_is_in_rules_cc else ["@platforms//:incompatible"],
            zig_version = "0.17.1",
        )
        tests.append(test_name)

    native.test_suite(name = name, tests = tests)
