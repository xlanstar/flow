#!/usr/bin/env bash
# Checks package boundaries (docs/architecture/packages.md#boundary-rules): which Flow products each layer may depend on,
# each Core target only on what the Dependency direction diagram puts below it, modules only on the contract, FlowModuleUI, runtime
# modules, and language frontends (FlowExternal also on the module SDK and tools), which Flow modules the app and frontends
# import and how, that single-product packages are named `<Dir>` with product `Flow<Dir>`, and that the module SDK and
# tools stand alone. A self-test first feeds each rule a violation.
# Run by prek.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

# Core's layers are its Sources/<layer>/ directories.
layer() { find "Packages/Core/Sources/$1" -mindepth 1 -maxdepth 1 -type d -exec basename {} \; | sort | xargs; }
CONTRACT="$(layer Contract)"
KERNEL="$(layer Kernel)"
DEVELOPMENT="$(layer Development)"
readonly CONTRACT KERNEL DEVELOPMENT
# Contract targets only frontends see.
readonly FRONTEND_CONTRACT="FlowSettingsAPI"
# The modules' UI contract, outside Core because it imports SwiftUI: for modules, FlowUI, and the composition root.
readonly MODULE_UI="FlowModuleUI"
readonly CLIENT="FlowMedia FlowDiagnostics FlowPlayerAPI FlowSettingsAPI"
# What FlowUI may depend on and import.
readonly FLOW_UI="$CLIENT $MODULE_UI"
# flow and what it shares with the app: Foundation only, so the tool links no player code.
readonly CLI="FlowCLI"
readonly APP="$CLIENT FlowUI FlowMCP FlowLibrary FlowCLI FlowComposition"
# What third-party module authors and their tools build against: they depend on no other package, and of Flow only the
# module that loads third-party modules depends on them, on the SDK's C ABI alone.
readonly MODULE_ABI="FlowModuleABI"
readonly MODULE_SDK="$MODULE_ABI FlowModuleSDK FlowModuleSDKTesting"
readonly MODULE_TOOLS="FlowModuleFormat"
readonly EXTERNAL_DIR="Modules/External"
modules="$(for dir in Modules/*/; do basename "$dir" | sed 's/^/Flow/'; done | xargs)"
readonly MODULES="$modules"
readonly DIRECTION_DOC="docs/architecture/packages.md"

status=0
fail() {
    echo "check-deps: $*" >&2
    status=1
}

# Words of $1 missing from the allowed list $2.
disallowed() {
    local name
    for name in $1; do
        [[ " $2 " == *" $name "* ]] || echo "$name"
    done
}

# runtime_modules <dir>: modules under <dir>/Modules that implement a runtime (a type conforming to a `…Runtime`
# protocol, e.g. `DisplayRuntime`), the only modules other modules may depend on.
runtime_modules() {
    local dir
    for dir in "$1"/Modules/*/; do
        if grep -rqE '^[^/]*\b(class|struct|actor|enum|extension) +[A-Za-z0-9_.]+[^{]*:[^{]*\b[A-Za-z]*Runtime\b' "$dir/Sources" 2>/dev/null; then
            basename "$dir" | sed 's/^/Flow/'
        fi
    done | xargs
}

# direction <markdown>: one line per target named in the code block under `## Dependency direction`, the target followed by every
# target it reaches. `A → {B, C} → D` reads as A → B, A → C, B → D, C → D.
direction() {
    perl -Mutf8 -CSD -ne '
        if (/^## /) { $section = /^## Dependency direction\s*$/; next }
        next unless $section;
        if (/^```/) { last if $fence; $fence = 1; next }
        next unless $fence;
        chomp;
        my @sets = map { my $set = s/^\s+|\s+$//gr; $set =~ s/^\{|\}$//g; [map { s/^\s+|\s+$//gr } split /,/, $set] } split /→/;
        for my $i (0 .. $#sets - 1) {
            for my $from (@{$sets[$i]}) { push @{$edges{$from}}, @{$sets[$i + 1]} }
        }
        $edges{$_} //= [] for map { @$_ } @sets;
        END {
            for my $target (sort keys %edges) {
                my (%seen, @stack);
                @stack = @{$edges{$target}};
                while (@stack) {
                    my $next = pop @stack;
                    push @stack, @{$edges{$next}} unless $seen{$next}++;
                }
                print join(" ", $target, sort keys %seen), "\n";
            }
        }' "$1"
}

# is_frontend <dumped manifest>: a language frontend (FlowGLSL): a module whose targets depend on no Flow target, so it
# registers nothing and modules may depend on it like a runtime module.
is_frontend() {
    [[ -z $(target_dependencies "$1" | awk '$2 == "regular" && NF > 2') ]]
}

# --- Manifests. Explicit module builds reject imports outside a target's dependency closure; `check_imports` covers
# the targets whose closure reaches past their layer.

# Flow products per target of a dumped manifest, as "<name> <type> <product...>" lines.
target_dependencies() {
    jq -r '
        .targets[] | select(.type == "regular" or .type == "test" or .type == "executable")
        | [.name, .type, (.dependencies[] | (.product // .byName // .target)[0] | select(startswith("Flow")))]
        | join(" ")' <<<"$1"
}

# check_manifest <label> <dumped manifest> <allowed for regular targets> <allowed for test targets> [<allowed for
# executable targets>, default: as regular]
check_manifest() {
    local label=$1 manifest=$2 regular=$3 test=$4 executable=${5:-$3} own name type deps allowed bad
    own="$(jq -r '[.targets[].name] | join(" ")' <<<"$manifest")"
    while read -r name type deps; do
        case $type in
            test) allowed="$test $own" ;;
            executable) allowed="$executable $own" ;;
            *) allowed="$regular $own" ;;
        esac
        bad="$(disallowed "$deps" "$allowed" | xargs)"
        [[ -z $bad ]] || fail "$label: target $name must not depend on $bad"
    done < <(target_dependencies "$manifest")
}

# check_name <dir> <dumped manifest> [<libraries>]: packages are named <Dir> and single-library packages vend Flow<Dir>
# (Packages/UI vends FlowUI, Modules/FFmpeg vends FlowFFmpeg); multi-library packages list theirs. Build tool plugins
# other packages use (Metal's MetalLibraryPlugin) are not libraries.
check_name() {
    local base products expected
    base="$(basename "$1")"
    expected="$base ${3:-Flow$base}"
    products="$(jq -r '[.name] + [.products[] | select(.type | has("library")) | .name] | join(" ")' <<<"$2")"
    [[ $products == "$expected" ]] || fail "$1: package must be named $base with the libraries ${expected#* } (found: $products)"
}

# check_package <dir> <allowed for regular targets> <allowed for test targets>
check_package() {
    local manifest
    manifest="$(swift package dump-package --package-path "$1")"
    check_name "$1" "$manifest"
    check_manifest "$1" "$manifest" "$2" "$3"
}

# check_standalone <label> <dumped manifest>: no package dependencies, so it builds outside this repository.
check_standalone() {
    [[ $(jq '.dependencies | length' <<<"$2") == 0 ]] || fail "$1: must not depend on other packages"
}

# check_safe_flags <label> <dumped manifest>: no unsafeFlags, which SwiftPM rejects in a dependency referenced by version,
# as authors reference the module SDK.
check_safe_flags() {
    [[ $(jq '[.targets[].settings[]? | select(.kind | has("unsafeFlags"))] | length' <<<"$2") == 0 ]] ||
        fail "$1: must not use unsafeFlags"
}

# check_module <label> <dumped manifest> <runtime modules>: modules depend on the contract but not the frontends' part,
# on the modules' UI contract, and on runtime modules only; their tests, and tools the app does not link (executables
# such as the conformance runner), also on development targets.
check_module() {
    local contract
    contract="$(disallowed "$CONTRACT" "$FRONTEND_CONTRACT" | xargs) $MODULE_UI"
    check_manifest "$1" "$2" "$contract $3" "$contract $3 $DEVELOPMENT" "$contract $3 $DEVELOPMENT"
}

# module_extras <dir>: what the module at <dir> may depend on beyond other modules: the module SDK and tools for the one
# that loads third-party modules.
module_extras() {
    [[ $1 != "$EXTERNAL_DIR" ]] || echo "$MODULE_ABI $MODULE_TOOLS"
}

# check_core_layers <dumped Core manifest> <direction lines>: contract targets depend only on the contract, kernel
# targets on the contract and the kernel, development targets on the contract but not the frontends' part; and each
# regular target only on what it reaches in the Dependency direction diagram, which must name it.
check_core_layers() {
    local name type deps allowed bad below
    while read -r name type deps; do
        [[ $type == regular ]] || continue
        if [[ " $CONTRACT " == *" $name "* ]]; then
            allowed=$CONTRACT
        elif [[ " $KERNEL " == *" $name "* ]]; then
            allowed="$CONTRACT $KERNEL"
        elif [[ " $DEVELOPMENT " == *" $name "* ]]; then
            allowed="$(disallowed "$CONTRACT" "$FRONTEND_CONTRACT" | xargs)"
        else
            # In no layer directory (the path check reports it): only the diagram applies.
            allowed=$deps
        fi
        bad="$(disallowed "$deps" "$allowed" | xargs)"
        [[ -z $bad ]] || fail "Packages/Core: target $name must not depend on $bad"

        if ! below="$(awk -v name="$name" '$1 == name { $1 = ""; print; found = 1 } END { exit !found }' <<<"$2")"; then
            fail "Packages/Core: target $name is missing from the Dependency direction diagram in $DIRECTION_DOC"
            continue
        fi
        bad="$(disallowed "$deps" "$below" | xargs)"
        [[ -z $bad ]] || fail "Packages/Core: target $name must not depend on $bad ($DIRECTION_DOC#dependency-direction)"
    done < <(target_dependencies "$1")
}

# --- The app's products (project.yml).

# check_project <spec>: every package product a target links is in APP. Parsed as YAML, so quoting, flow style, and
# `products:` lists count; specs this check cannot follow (include, templates) fail.
check_project() {
    local spec=$1 json line
    json="$(ruby -ryaml -rjson -e 'puts JSON.generate(YAML.load_file(ARGV[0]))' "$spec")" || {
        fail "$spec: cannot parse"
        return
    }
    while IFS= read -r line; do
        fail "$spec: $line"
    done < <(jq -r --arg allowed " $APP " '
        (("include", "targetTemplates") as $key | select(has($key)) | "\($key) is not supported by check-deps.sh"),
        ((.targets // {}) | to_entries[] | .key as $target | .value
            | (select(has("templates")) | "target \($target): templates are not supported by check-deps.sh"),
              ((.dependencies // [])[] | select(type == "object" and has("package"))
                | (if has("products") then .products[] elif has("product") then .product else null end) as $product
                | if $product == null then "target \($target) must name the product of package \(.package)"
                  elif ($allowed | contains(" \($product) ")) then empty
                  else "target \($target) must not depend on \($product)" end))' <<<"$json")
}

# --- Imports. A dependency's own dependencies are in the closure too, so the compiler would accept the app importing
# the kernel and modules (through FlowComposition) and FlowUI importing FlowModuleAPI (through FlowModuleUI).

# check_imports <dir> <allowed>: Swift files under <dir> import only <allowed> among Flow modules, and never through
# `@_spi` or `@testable`.
check_imports() {
    local file module attributes
    while IFS=$'\t' read -r file module attributes; do
        [[ $attributes == *@_spi* || $attributes == *@testable* ]] && fail "$file: $attributes import $module"
        [[ $module != Flow* || " $2 " == *" $module "* ]] || fail "$file imports $module"
    done < <(find "$1" -name '*.swift' -exec perl -0777 -ne '
        # Attributes may sit on earlier lines; `import struct M.T` imports M too.
        while (/^[ \t]*((?:@\w+(?:\([^)]*\))?\s+)*)(?:(?:public|package|internal|fileprivate|private)\s+)?import\s+(?:(?:typealias|struct|class|enum|protocol|let|var|func)\s+)?(\w+)/mg) {
            my ($attributes, $module) = ($1, $2);
            $attributes =~ s/\s+/ /g;
            $attributes =~ s/ $//;
            print "$ARGV\t$module\t$attributes\n";
        }' {} +)
}

# --- Self-test: each rule above rejects a violation and accepts the allowed form.

# expect <pass|fail> <description> <command...>
expect() {
    local want=$1 what=$2 got
    shift 2
    # shellcheck disable=SC2030 # The subshell keeps the self-test's failures out of the real status.
    got="$(
        status=0
        "$@" 2>/dev/null || true
        echo "$status"
    )"
    [[ $got == 0 && $want == pass || $got == 1 && $want == fail ]] || fail "self-test: $what should $want"
}

self_test() {
    local dir
    dir="$(mktemp -d)"

    mkdir "$dir/app"
    printf '%s\n' '@preconcurrency import Foundation' 'import FlowComposition' 'public import FlowPlayerAPI' >"$dir/app/Ok.swift"
    expect pass "allowed app imports" check_imports "$dir/app" "$APP"
    printf '%s\n' '@_spi(Benchmark) import FlowComposition' >"$dir/app/Spi.swift"
    expect fail "an @_spi app import" check_imports "$dir/app" "$APP"
    rm "$dir/app/Spi.swift"
    printf '%s\n' '@testable' 'import FlowUI' >"$dir/app/Testable.swift"
    expect fail "an @testable app import on two lines" check_imports "$dir/app" "$APP"
    rm "$dir/app/Testable.swift"
    printf '%s\n' 'import struct FlowEngine.PlayerSession' >"$dir/app/Kind.swift"
    expect fail "a kernel import of one declaration" check_imports "$dir/app" "$APP"

    local spec="$dir/project.yml" target='targets:
  App:
    dependencies:'
    printf '%s\n' "$target" '      - package: Composition' '        product: FlowComposition' '      - sdk: AppKit.framework' >"$spec"
    expect pass "an allowed product" check_project "$spec"
    printf '%s\n' "$target" '      - package: Core' '        product: "FlowEngine"' >"$spec"
    expect fail "a quoted kernel product" check_project "$spec"
    printf '%s\n' "$target" '      - {package: Core, product: FlowEngine}' >"$spec"
    expect fail "a kernel product in flow style" check_project "$spec"
    printf '%s\n' "$target" '      - package: Core' '        products: [FlowMedia, FlowTestSupport]' >"$spec"
    expect fail "a development product in a products list" check_project "$spec"
    printf '%s\n' "$target" '      - package: Core' >"$spec"
    expect fail "a package without a product" check_project "$spec"
    printf '%s\n' 'include: [other.yml]' >"$spec"
    expect fail "an included spec" check_project "$spec"

    printf '%s\n' 'import FlowModuleUI' >"$dir/app/Kind.swift"
    expect fail "an app import of the modules' UI contract" check_imports "$dir/app" "$APP"
    printf '%s\n' 'import FlowLibrary' >"$dir/app/Kind.swift"
    expect pass "an app import of the library" check_imports "$dir/app" "$APP"

    mkdir "$dir/ui"
    printf '%s\n' 'import FlowModuleUI' 'public import FlowPlayerAPI' 'import SwiftUI' >"$dir/ui/Ok.swift"
    expect pass "allowed FlowUI imports" check_imports "$dir/ui" "$FLOW_UI"
    printf '%s\n' 'import FlowModuleAPI' >"$dir/ui/Module.swift"
    expect fail "a FlowUI import of the module API" check_imports "$dir/ui" "$FLOW_UI"
    printf '%s\n' 'import FlowLibrary' >"$dir/ui/Module.swift"
    expect fail "a FlowUI import of another frontend" check_imports "$dir/ui" "$FLOW_UI"

    mkdir "$dir/library"
    printf '%s\n' 'import FlowPlayerAPI' 'import SwiftData' >"$dir/library/Ok.swift"
    expect pass "allowed FlowLibrary imports" check_imports "$dir/library" "$CLIENT"
    printf '%s\n' 'import FlowEngine' >"$dir/library/Kernel.swift"
    expect fail "a FlowLibrary import of the kernel" check_imports "$dir/library" "$CLIENT"

    # The module SDK and tools: no other package, their own libraries, and for the SDK no unsafeFlags.
    local sdk='{"name": "ModuleSDK", "dependencies": %s, "products": [{"name": "FlowModuleABI", "type": {"library": ["automatic"]}}],
        "targets": [{"name": "FlowModuleABI", "type": "regular", "dependencies": [], "settings": [%s]}]}'
    # shellcheck disable=SC2059 # The format is the manifest template.
    expect pass "a standalone module SDK" check_standalone ModuleSDK "$(printf "$sdk" '[]' '')"
    # shellcheck disable=SC2059
    expect pass "a module SDK with safe flags" check_safe_flags ModuleSDK "$(printf "$sdk" '[]' '{"kind": {"define": {"_0": "X"}}}')"
    # shellcheck disable=SC2059
    expect fail "a module SDK on another package" check_standalone ModuleSDK "$(printf "$sdk" '[{"fileSystem": [{"path": "../Core"}]}]' '')"
    # shellcheck disable=SC2059
    expect fail "a module SDK with unsafeFlags" check_safe_flags ModuleSDK "$(printf "$sdk" '[]' '{"kind": {"unsafeFlags": {"_0": ["-Osize"]}}}')"
    # shellcheck disable=SC2059
    expect pass "the module SDK's libraries" check_name Packages/ModuleSDK "$(printf "$sdk" '[]' '')" "$MODULE_ABI"
    # shellcheck disable=SC2059
    expect fail "a module SDK named by the single-library rule" check_name Packages/ModuleSDK "$(printf "$sdk" '[]' '')"

    # Core: the diagram, read the way the repository's is.
    local doc="$dir/packages.md" lines
    printf '%s\n' '## Dependency direction' '' '```' 'FlowEngine → {FlowGraph, FlowController}' \
        'FlowGraph → FlowModuleAPI → FlowPlayerAPI → {FlowMedia, FlowDiagnostics}' 'FlowController → FlowPlayerAPI' \
        '```' '' '## Boundary rules' '```' 'FlowController → FlowEngine' '```' >"$doc"
    lines="$(direction "$doc")"
    core_target() { printf '{"targets": [{"name": "%s", "type": "regular", "dependencies": [{"byName": ["%s"]}]}]}' "$1" "$2"; }
    expect pass "a kernel target on what it reaches" check_core_layers "$(core_target FlowEngine FlowMedia)" "$lines"
    expect fail "a kernel target on a development target" check_core_layers "$(core_target FlowEngine FlowTestSupport)" "$lines"
    expect fail "a kernel target on a sibling" check_core_layers "$(core_target FlowController FlowModuleAPI)" "$lines"
    expect fail "a kernel target on the modules' UI contract" check_core_layers "$(core_target FlowEngine FlowModuleUI)" "$lines"
    expect fail "an edge outside the diagram's section" check_core_layers "$(core_target FlowController FlowEngine)" "$lines"
    expect fail "the module API on the modules' UI contract" check_core_layers "$(core_target FlowModuleAPI FlowModuleUI)" "$lines"
    expect fail "a contract target on the kernel" check_core_layers "$(core_target FlowPlayerAPI FlowController)" "$lines"
    expect fail "a target missing from the diagram" check_core_layers "$(core_target FlowComponents FlowModuleAPI)" "$lines"
    expect fail "a contract target on the module ABI" check_core_layers "$(core_target FlowModuleAPI "$MODULE_ABI")" "$lines"
    expect fail "a kernel target on the module format" check_core_layers "$(core_target FlowEngine "$MODULE_TOOLS")" "$lines"
    expect fail "a development target on the frontends' contract" check_core_layers "$(core_target FlowTestSupport FlowSettingsAPI)" "$(printf '%s\n' 'FlowTestSupport FlowSettingsAPI')"

    # Modules: runtime modules are the ones implementing a runtime.
    mkdir -p "$dir/Modules/Shader/Sources/FlowShader" "$dir/Modules/Codec/Sources/FlowCodec"
    printf '%s\n' 'public final class ShaderRuntime: Sendable, DisplayRuntime {' >"$dir/Modules/Shader/Sources/FlowShader/Runtime.swift"
    printf '%s\n' 'final class CodecRuntimeCache: Sendable {' '    let runtime: any DisplayRuntime' '    // class Note: DisplayRuntime' \
        >"$dir/Modules/Codec/Sources/FlowCodec/Module.swift"
    [[ $(runtime_modules "$dir") == FlowShader ]] || fail "self-test: only FlowShader implements a runtime"
    local runtimes=FlowShader module='{"targets": [{"name": "FlowCodec", "type": "%s", "dependencies": [{"byName": ["%s"]}]}]}'
    # shellcheck disable=SC2059 # The format is the manifest template.
    expect pass "a module on the module API" check_module Codec "$(printf "$module" regular FlowModuleAPI)" "$runtimes"
    # shellcheck disable=SC2059
    expect pass "a module on a runtime module" check_module Codec "$(printf "$module" regular FlowShader)" "$runtimes"
    # shellcheck disable=SC2059
    expect pass "a module on the modules' UI contract" check_module Codec "$(printf "$module" regular FlowModuleUI)" "$runtimes"
    # shellcheck disable=SC2059
    expect fail "a module on another module" check_module Codec "$(printf "$module" regular FlowFFmpeg)" "$runtimes"
    # shellcheck disable=SC2059
    expect fail "a module on the frontends' contract" check_module Codec "$(printf "$module" regular FlowSettingsAPI)" "$runtimes"
    # shellcheck disable=SC2059
    expect fail "a module on the module ABI" check_module Codec "$(printf "$module" regular FlowModuleABI)" "$runtimes"
    # shellcheck disable=SC2059
    expect pass "the external module on the module ABI" check_module External "$(printf "$module" regular FlowModuleABI)" \
        "$runtimes $(module_extras "$EXTERNAL_DIR")"
    # shellcheck disable=SC2059
    expect fail "the external module on the Swift module SDK" check_module External "$(printf "$module" regular FlowModuleSDK)" \
        "$runtimes $(module_extras "$EXTERNAL_DIR")"
    # shellcheck disable=SC2059
    expect pass "the external module on the module format" check_module External "$(printf "$module" regular FlowModuleFormat)" \
        "$runtimes $(module_extras "$EXTERNAL_DIR")"
    # shellcheck disable=SC2059
    expect fail "a module on the module format" check_module Codec "$(printf "$module" regular FlowModuleFormat)" \
        "$runtimes $(module_extras Modules/Codec)"
    # shellcheck disable=SC2059
    expect fail "a module on the kernel" check_module Codec "$(printf "$module" regular FlowEngine)" "$runtimes"
    # shellcheck disable=SC2059
    expect fail "a module on a development target" check_module Codec "$(printf "$module" regular FlowTestSupport)" "$runtimes"
    # shellcheck disable=SC2059
    expect pass "module tests on a development target" check_module Codec "$(printf "$module" test FlowTestSupport)" "$runtimes"
    # shellcheck disable=SC2059
    expect pass "a module's executable on a development target" check_module Codec "$(printf "$module" executable FlowTestSupport)" "$runtimes"
    # shellcheck disable=SC2059
    expect fail "a module's executable on the kernel" check_module Codec "$(printf "$module" executable FlowEngine)" "$runtimes"
    # shellcheck disable=SC2059
    is_frontend "$(printf "$module" regular glslang)" || fail "self-test: a module on no Flow target is a language frontend"
    # shellcheck disable=SC2059
    ! is_frontend "$(printf "$module" regular FlowModuleAPI)" || fail "self-test: a module on the module API is no language frontend"
    rm -rf "$dir"
}

self_test

# --- The repository.

# Modules may depend on runtime modules and language frontends.
dependable="$(runtime_modules .)"
# Parallel arrays, not an associative one: CI runs macOS's bash 3.2.
module_dirs=() manifests=()
for dir in Modules/*/; do
    module_dirs+=("${dir%/}")
    manifests+=("$(swift package dump-package --package-path "${dir%/}")")
    if is_frontend "${manifests[${#manifests[@]} - 1]}"; then dependable+=" Flow$(basename "$dir")"; fi
done
for i in "${!module_dirs[@]}"; do
    check_name "${module_dirs[i]}" "${manifests[i]}"
    check_module "${module_dirs[i]}" "${manifests[i]}" "$dependable $(module_extras "${module_dirs[i]}")"
done
# Tests drive a real `PlayerController` with stub handlers; FlowUI's settings tests also a real `SettingsFile`.
check_package Packages/UI "$FLOW_UI" "$FLOW_UI FlowController FlowSettings"
check_package Packages/MCP "$CLIENT" "$CLIENT FlowController"
check_package Packages/Library "$CLIENT" "$CLIENT FlowController"
check_package Packages/CLI "$CLI" "$CLI"
check_package Packages/ModuleUI "FlowModuleAPI FlowPlayerAPI" "FlowModuleAPI FlowPlayerAPI"
sdk_manifest="$(swift package dump-package --package-path Packages/ModuleSDK)"
tools_manifest="$(swift package dump-package --package-path Packages/ModuleTools)"
check_name Packages/ModuleSDK "$sdk_manifest" "$MODULE_SDK"
check_name Packages/ModuleTools "$tools_manifest" "$MODULE_TOOLS"
check_standalone Packages/ModuleSDK "$sdk_manifest"
check_standalone Packages/ModuleTools "$tools_manifest"
check_safe_flags Packages/ModuleSDK "$sdk_manifest"
check_package Packages/Composition "$CONTRACT $KERNEL $MODULES $MODULE_UI" "$CONTRACT $KERNEL $MODULES $MODULE_UI $DEVELOPMENT"

# Core: every target sits in a layer directory, and each layer depends only on the layers below it.
core_manifest="$(swift package dump-package --package-path Packages/Core)"
while read -r name path; do
    [[ $path =~ ^Sources/(Contract|Kernel|Development)/$name$ ]] ||
        fail "Packages/Core: target $name must live in Sources/{Contract,Kernel,Development}/$name (found: ${path:-default})"
done < <(jq -r '.targets[] | select(.type == "regular") | "\(.name) \(.path // "")"' <<<"$core_manifest")
check_core_layers "$core_manifest" "$(direction "$DIRECTION_DOC")"

check_project project.yml
check_imports Apps "$APP"
check_imports Packages/UI/Sources "$FLOW_UI"
check_imports Packages/MCP/Sources "$CLIENT"
check_imports Packages/Library/Sources "$CLIENT"
check_imports Packages/CLI/Sources "$CLI"

# shellcheck disable=SC2031 # Only the self-test's subshells reset it.
exit "$status"
