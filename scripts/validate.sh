#!/usr/bin/env bash
#
# Flux GitOps manifest validation.
#
#   scripts/validate.sh [options] [extra kustomize paths...]
#
# Safe to run from any directory - the script anchors itself to the repo root.
# Every check runs to completion; failures are collected and recapped at the end
# with the underlying tool output instead of a bare "[ERROR] <tool> found issues".

set -uo pipefail

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

KUBERNETES_VERSION="${KUBERNETES_VERSION:-1.31.0}"
SCHEMA_LOCATION="${SCHEMA_LOCATION:-default}"
FLUX_SCHEMA_LOCATION="${FLUX_SCHEMA_LOCATION:-}"
SCHEMA_CACHE="${SCHEMA_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/bjj-platform-gitops}"

# ControlPlane's ecosystem catalog. Two reasons to prefer it over the schemas in
# fluxcd/flux2's crd-schemas.tar.gz:
#   1. It carries the Flux Operator distribution's CRDs, which this cluster runs.
#      Upstream's Receiver schema rejects `kind: ResourceSet` /
#      `ResourceSetInputProvider` in spec.resources; the distribution allows them
#      (https://fluxoperator.dev/docs/resourcesets/github-pull-requests/).
#   2. It also covers Istio, cert-manager, Kyverno, Prometheus, Grafana and
#      External Secrets, so those stop being silently skipped.
CATALOG_URL='https://schemas.fluxoperator.dev/catalog/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'

# Checks, in execution order.
readonly ALL_CHECKS=(name lint syntax build schema flux policy)
ENABLED_CHECKS=("${ALL_CHECKS[@]}")

FIX=0
VERBOSE=0
QUIET=0
KEEP=0
OFFLINE=0
REFRESH_SCHEMAS=0
USE_CATALOG="${USE_CATALOG:-1}"
DETAIL_LINES="${DETAIL_LINES:-25}"

declare -i PASSED=0
declare -i FAILED=0
declare -i WARNINGS=0
declare -a FAILURES=()
declare -a FIXED_FILES=()
declare -a SKIPPED_KINDS=()

WORKDIR=""
RENDER_DIR=""

# ---------------------------------------------------------------------------
# Output helpers
# ---------------------------------------------------------------------------

if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[1;33m'
    BLUE=$'\033[0;34m'; DIM=$'\033[2m'; BOLD=$'\033[1m'; NC=$'\033[0m'
    TTY=1
else
    RED=''; GREEN=''; YELLOW=''; BLUE=''; DIM=''; BOLD=''; NC=''
    TTY=0
fi

log_info()  { ((QUIET)) || echo "${BLUE}[INFO]${NC} $*"; }
log_debug() { ((VERBOSE)) && echo "${DIM}[DEBUG] $*${NC}"; return 0; }

log_success() {
    PASSED=$((PASSED + 1))
    ((QUIET)) || echo "${GREEN}[PASS]${NC} $*"
}

log_warn() {
    WARNINGS=$((WARNINGS + 1))
    echo "${YELLOW}[WARN]${NC} $*"
}

log_error() {
    FAILED=$((FAILED + 1))
    FAILURES+=("$*")
    echo "${RED}[FAIL]${NC} $*"
}

# Print captured tool output indented under a result line, truncated unless
# --verbose. This is the whole point of the rewrite: never swallow stderr.
detail() {
    local text=${1:-} max=$DETAIL_LINES
    [[ -z $text ]] && return 0
    ((VERBOSE)) && max=100000

    local -i n=0
    while IFS= read -r line; do
        n=$((n + 1))
        if ((n > max)); then
            local -i total
            total=$(printf '%s\n' "$text" | wc -l | tr -d ' ')
            echo "      ${DIM}| ... $((total - max)) more line(s); re-run with --verbose${NC}"
            return 0
        fi
        echo "      ${DIM}|${NC} $line"
    done <<< "$text"
}

hint() { echo "      ${DIM}->${NC} $*"; }

progress() {
    ((TTY && !VERBOSE && !QUIET)) || return 0
    printf '\r\033[K      %s%s%s' "$DIM" "$1" "$NC"
}

progress_done() {
    ((TTY && !VERBOSE && !QUIET)) || return 0
    printf '\r\033[K'
}

die() {
    echo "${RED}[FATAL]${NC} $*" >&2
    exit 1
}

# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------

usage() {
    cat <<'EOF'
Flux GitOps manifest validation

USAGE
  scripts/validate.sh [options] [extra kustomize paths...]

OPTIONS
  -f, --fix              Apply safe automatic fixes for yamllint findings
                         (document start, trailing whitespace, blank lines,
                         end-of-file newline), then re-lint.
  -o, --only LIST        Run only these checks (comma separated).
  -s, --skip LIST        Skip these checks (comma separated).
  -v, --verbose          Show full tool output, including for passing checks.
  -q, --quiet            Only print warnings, failures and the summary.
  -k, --keep             Keep rendered manifests and logs; print the work dir.
      --no-catalog       Do not use the ControlPlane ecosystem schema catalog;
                         fall back to fluxcd/flux2's CRD schemas. Flux Operator
                         and third-party CRs are then only partly validated.
      --refresh-schemas  Drop the cached schemas and fetch them again.
      --offline          Do not touch the network (implies --no-catalog).
      --no-color         Disable colored output.
  -h, --help             This message.

CHECKS
  name     no old platform name outside scripts/check-platform-name.allow
           (mirrors the "Platform name" job in .github/workflows/yaml-lint.yaml)
  lint     yamllint style rules (mirrors .github/workflows/yaml-lint.yaml)
  syntax   every YAML file parses (yq)
  build    kustomize build of every base and overlay
  schema   kubeconform against Kubernetes + ecosystem CRD schemas
           (${VAR} placeholders get dummy values first, like Flux postBuild)
  flux     Flux Kustomization spec.path / dependsOn / apiVersion / OCI tags
  policy   repo guardrails from CLAUDE.md (ambient mesh, drift detection, ...)

ENVIRONMENT
  KUBERNETES_VERSION   Target API version for kubeconform (default 1.31.0)
  SCHEMA_LOCATION      Base kubeconform schema location (default "default")
  FLUX_SCHEMA_LOCATION Pre-downloaded Flux CRD schema directory
  SCHEMA_CACHE         Schema cache dir (default $XDG_CACHE_HOME/bjj-platform-gitops)
  DETAIL_LINES         Lines of tool output shown per failure (default 25)

EXAMPLES
  scripts/validate.sh                      # full run
  scripts/validate.sh --fix                # autofix style issues
  scripts/validate.sh --only build,schema  # fast inner loop
  scripts/validate.sh -v --only flux       # debug one check
EOF
}

select_checks() {
    local mode=$1 list=$2 name
    local -a chosen=()
    IFS=',' read -ra chosen <<< "$list"
    for name in "${chosen[@]}"; do
        [[ " ${ALL_CHECKS[*]} " == *" $name "* ]] ||
            die "unknown check '$name' (valid: ${ALL_CHECKS[*]})"
    done
    local -a result=()
    for name in "${ALL_CHECKS[@]}"; do
        if [[ $mode == only ]]; then
            [[ " ${chosen[*]} " == *" $name "* ]] && result+=("$name")
        else
            [[ " ${chosen[*]} " == *" $name "* ]] || result+=("$name")
        fi
    done
    ENABLED_CHECKS=("${result[@]}")
}

enabled() { [[ " ${ENABLED_CHECKS[*]} " == *" $1 "* ]]; }

parse_args() {
    EXTRA_PATHS=()
    while [[ $# -gt 0 ]]; do
        case $1 in
            -f|--fix)           FIX=1 ;;
            -o|--only)          [[ $# -ge 2 ]] || die "--only needs a value"; select_checks only "$2"; shift ;;
            -s|--skip)          [[ $# -ge 2 ]] || die "--skip needs a value"; select_checks skip "$2"; shift ;;
            -v|--verbose)       VERBOSE=1 ;;
            -q|--quiet)         QUIET=1 ;;
            -k|--keep)          KEEP=1 ;;
            --no-catalog)       USE_CATALOG=0 ;;
            --refresh-schemas)  REFRESH_SCHEMAS=1 ;;
            --offline)          OFFLINE=1; USE_CATALOG=0 ;;
            --no-color)         RED=''; GREEN=''; YELLOW=''; BLUE=''; DIM=''; BOLD=''; NC=''; TTY=0 ;;
            -h|--help)          usage; exit 0 ;;
            -*)                 die "unknown option '$1' (try --help)" ;;
            *)                  EXTRA_PATHS+=("$1") ;;
        esac
        shift
    done
    ((VERBOSE && QUIET)) && die "--verbose and --quiet are mutually exclusive"
    return 0
}

# ---------------------------------------------------------------------------
# Setup
# ---------------------------------------------------------------------------

anchor_repo_root() {
    local script_dir
    script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd) ||
        die "cannot resolve script directory"

    local root
    root=$(git -C "$script_dir" rev-parse --show-toplevel 2>/dev/null) || root="${script_dir%/*}"
    [[ -d $root/kubernetes ]] ||
        die "no 'kubernetes/' directory under $root - is this the GitOps repo?"

    cd "$root" || die "cannot cd to $root"
    REPO_ROOT=$root
    log_debug "repo root: $REPO_ROOT"
}

check_dependencies() {
    local -r required=(kustomize kubeconform yq yamllint)
    local -a missing=()
    local dep

    for dep in "${required[@]}"; do
        command -v "$dep" &>/dev/null || missing+=("$dep")
    done

    if ((${#missing[@]})); then
        echo "${RED}[FATAL]${NC} missing required tool(s): ${missing[*]}" >&2
        echo "" >&2
        echo "  Open this repo in its dev container (.devcontainer/), which installs them." >&2
        echo "  Or run: bash .devcontainer/install-gitops-tools.sh" >&2
        echo "" >&2
        echo "  In CI use the Flux actions instead:" >&2
        echo "    - uses: fluxcd/pkg/actions/kustomize@main" >&2
        echo "    - uses: fluxcd/pkg/actions/kubeconform@main" >&2
        exit 1
    fi

    if ((VERBOSE)); then
        log_debug "kustomize    $(kustomize version 2>/dev/null | head -1)"
        log_debug "kubeconform  $(kubeconform -v 2>/dev/null)"
        log_debug "yq           $(yq --version 2>/dev/null)"
        log_debug "yamllint     $(yamllint --version 2>/dev/null)"
    fi
}

setup_workdir() {
    WORKDIR=$(mktemp -d "${TMPDIR:-/tmp}/gitops-validate.XXXXXX") || die "mktemp failed"
    RENDER_DIR="$WORKDIR/rendered"
    mkdir -p "$RENDER_DIR" "$WORKDIR/logs" || die "cannot populate $WORKDIR"
    trap cleanup EXIT
    log_debug "work dir: $WORKDIR"
}

cleanup() {
    if ((KEEP)) && [[ -n $WORKDIR ]]; then
        echo ""
        echo "${DIM}rendered manifests and logs kept in: $WORKDIR${NC}"
    elif [[ -n $WORKDIR ]]; then
        rm -rf "$WORKDIR"
    fi
}

download_flux_schemas() {
    if [[ -n $FLUX_SCHEMA_LOCATION ]]; then
        log_debug "using FLUX_SCHEMA_LOCATION=$FLUX_SCHEMA_LOCATION"
        return 0
    fi

    # The catalog already covers every Flux CRD, and matches the distribution
    # this cluster runs - the tarball is only the offline fallback.
    if ((USE_CATALOG)); then
        log_debug "using schema catalog: $CATALOG_URL"
        ((REFRESH_SCHEMAS)) && rm -rf "$SCHEMA_CACHE/kubeconform"
        return 0
    fi

    local dest="$SCHEMA_CACHE/flux-crd-schemas"
    ((REFRESH_SCHEMAS)) && rm -rf "$dest"

    if [[ ! -d $dest ]]; then
        if ((OFFLINE)); then
            log_warn "no cached Flux CRD schemas and --offline given"
            hint "Flux resources will be schema-skipped, not validated"
            return 0
        fi
        log_info "Downloading Flux CRD schemas..."
        mkdir -p "$dest" || die "cannot create $dest"
        local out
        if ! out=$(curl -fsSL --retry 2 --max-time 60 \
            https://github.com/fluxcd/flux2/releases/latest/download/crd-schemas.tar.gz 2>&1 |
            tar zxf - -C "$dest" 2>&1); then
            rm -rf "$dest"
            log_error "could not download Flux CRD schemas"
            detail "$out"
            hint "re-run with --offline to skip, or set FLUX_SCHEMA_LOCATION"
            return 1
        fi
    fi

    # The release tarball has changed layout before - locate the directory that
    # actually holds the schemas instead of assuming it.
    local marker
    marker=$(find "$dest" -name 'kustomization-kustomize-v1.json' -print -quit 2>/dev/null)
    if [[ -z $marker ]]; then
        log_error "Flux CRD schema archive did not contain the expected schemas"
        detail "$(find "$dest" -maxdepth 2 | head -20)"
        hint "re-run with --refresh-schemas"
        return 1
    fi

    FLUX_SCHEMA_LOCATION=$(dirname "$marker")
    patch_receiver_schema "$FLUX_SCHEMA_LOCATION"
    log_debug "flux schemas: $FLUX_SCHEMA_LOCATION"
}

# Upstream's Receiver schema only allows core Flux kinds under spec.resources.
# The Flux Operator distribution this cluster runs also accepts its own kinds
# (see the CATALOG_URL comment), so teach the cached copy about them - otherwise
# the offline fallback reports valid preview Receivers as invalid.
patch_receiver_schema() {
    local schema="$1/receiver-notification-v1.json"
    local path='.properties.spec.properties.resources.items.properties.kind.enum'
    [[ -f $schema ]] || return 0
    yq -p json -o yaml "$path | contains([\"ResourceSet\"])" "$schema" 2>/dev/null | grep -q true && return 0

    local tmp="$WORKDIR/receiver-schema.json"
    if yq -p json -o json \
        "$path += [\"FluxInstance\", \"ResourceSet\", \"ResourceSetInputProvider\"]" \
        "$schema" > "$tmp" 2>/dev/null && [[ -s $tmp ]]; then
        cat "$tmp" > "$schema"
        log_debug "patched Receiver schema with Flux Operator kinds"
    fi
}

kubeconform_args() {
    local -a args=(
        -strict
        -ignore-missing-schemas
        -kubernetes-version "$KUBERNETES_VERSION"
        -schema-location "$SCHEMA_LOCATION"
    )
    # Order matters: kubeconform uses the first location that resolves a kind.
    if ((USE_CATALOG)); then
        mkdir -p "$SCHEMA_CACHE/kubeconform"
        args+=(-schema-location "$CATALOG_URL" -cache "$SCHEMA_CACHE/kubeconform")
    fi
    [[ -n $FLUX_SCHEMA_LOCATION ]] &&
        args+=(-schema-location "${FLUX_SCHEMA_LOCATION}/{{ .ResourceKind }}{{ .KindSuffix }}.json")
    printf '%s\n' "${args[@]}"
}

# ---------------------------------------------------------------------------
# Check: yamllint
# ---------------------------------------------------------------------------

# Rules the fixer below can resolve without touching semantics.
readonly FIXABLE_RULES='document-start|trailing-spaces|new-line-at-end-of-file|empty-lines'

yamllint_config() {
    local repo_config
    for repo_config in .yamllint.yaml .yamllint.yml .yamllint; do
        if [[ -f $repo_config ]]; then
            echo "$repo_config"
            return 0
        fi
    done

    # Mirrors .github/workflows/yaml-lint.yaml so local runs match CI.
    local generated="$WORKDIR/yamllint.yaml"
    cat > "$generated" <<'EOF'
---
extends: default
rules:
  line-length:
    max: 200
    level: warning
    # Embedded Grafana dashboard JSON - long lines are unavoidable
    # inside the json: | block and cannot be wrapped.
    ignore: |
      kubernetes/apps/base/observability/grafana/instance/grafanadashboard-acceptance-tests.yaml
  comments:
    min-spaces-from-content: 1
  truthy:
    check-keys: false
  document-start:
    present: true
  indentation:
    spaces: 2
    indent-sequences: true
EOF
    echo "$generated"
}

lint_targets() {
    local p
    for p in kubernetes .github/workflows; do
        [[ -e $p ]] && echo "$p"
    done
}

check_lint() {
    log_info "yamllint (style)"

    local -a targets=()
    while IFS= read -r p; do targets+=("$p"); done < <(lint_targets)
    if ((${#targets[@]} == 0)); then
        log_warn "yamllint: nothing to lint"
        return 0
    fi

    local config
    config=$(yamllint_config)
    log_debug "yamllint config: $config"

    local report="$WORKDIR/logs/yamllint.txt"
    yamllint -c "$config" -f parsable "${targets[@]}" > "$report" 2>&1
    local rc=$?

    # yamllint exits 1 on errors, 2 on warnings-only, 0 when clean.
    if [[ $rc -ne 0 && ! -s $report ]]; then
        log_error "yamllint could not run"
        detail "exit code $rc with no output - check that '$config' is readable"
        return 1
    fi

    if ((FIX)) && grep -qE "\((${FIXABLE_RULES})\)$" "$report"; then
        apply_yaml_fixes "$report"
        yamllint -c "$config" -f parsable "${targets[@]}" > "$report" 2>&1
    fi

    local -i errors warns
    errors=$(grep -c '\[error\]' "$report")
    warns=$(grep -c '\[warning\]' "$report")

    if ((errors == 0 && warns == 0)); then
        log_success "yamllint: clean (${#targets[@]} path(s))"
        return 0
    fi

    if ((errors > 0)); then
        local -i files
        files=$(cut -d: -f1 < "$report" | sort -u | wc -l | tr -d ' ')
        log_error "yamllint: $errors error(s) in $files file(s)"
        detail "$(grep '\[error\]' "$report")"

        local -i fixable
        fixable=$(grep '\[error\]' "$report" | grep -cE "\((${FIXABLE_RULES})\)$")
        if ((fixable > 0 && !FIX)); then
            hint "${BOLD}$fixable of $errors are auto-fixable - re-run with --fix${NC}"
        elif ((fixable > 0)); then
            hint "$fixable still fixable-looking after --fix; inspect manually"
        fi
        # Rule histogram makes systemic problems obvious.
        hint "by rule: $(grep '\[error\]' "$report" | sed -E 's/.*\(([a-z-]+)\)$/\1/' |
            sort | uniq -c | sort -rn | awk '{printf "%s=%s ", $2, $1}')"
    fi

    if ((warns > 0)); then
        log_warn "yamllint: $warns warning(s)"
        ((VERBOSE)) && detail "$(grep '\[warning\]' "$report")"
    fi

    ((errors > 0)) && return 1
    return 0
}

# Rewrite a single file: strip trailing whitespace, drop leading/trailing blank
# lines, collapse runs of >2 blank lines, insert a leading '---' when the
# document start is missing, and guarantee a final newline.
fix_yaml_file() {
    local file=$1 tmp="$WORKDIR/fix.tmp"

    awk '
        function flush(  i, n) {
            n = pending; if (n > 2) n = 2
            for (i = 0; i < n; i++) print ""
            pending = 0
        }
        {
            line = $0
            sub(/[[:space:]]+$/, "", line)
            if (line == "") { if (started) pending++; next }
            flush()
            started = 1
            if (!docstart) {
                if (line ~ /^#/) { print line; next }
                if (line != "---" && substr(line, 1, 4) != "--- ") print "---"
                docstart = 1
            }
            print line
        }
    ' "$file" > "$tmp" || return 1

    if cmp -s "$file" "$tmp"; then
        rm -f "$tmp"
        return 1
    fi

    # Write through to preserve mode, ownership and symlink targets.
    cat "$tmp" > "$file" || return 1
    rm -f "$tmp"
    return 0
}

apply_yaml_fixes() {
    local report=$1
    log_info "Applying automatic fixes..."

    local -a candidates=()
    while IFS= read -r f; do candidates+=("$f"); done < <(
        grep -E "\((${FIXABLE_RULES})\)$" "$report" | cut -d: -f1 | sort -u
    )
    ((${#candidates[@]})) || return 0

    local file
    for file in "${candidates[@]}"; do
        [[ -f $file ]] || continue
        if fix_yaml_file "$file"; then
            FIXED_FILES+=("$file")
            ((QUIET)) || echo "      ${GREEN}fixed${NC} $file"
        fi
    done

    if ((${#FIXED_FILES[@]} == 0)); then
        log_warn "no files changed - remaining findings need a human"
    else
        log_success "auto-fixed ${#FIXED_FILES[@]} file(s)"
        hint "review the changes with: git diff -- kubernetes/ .github/"
    fi
}

# ---------------------------------------------------------------------------
# Check: platform name (spec 009, #9180)
# ---------------------------------------------------------------------------

check_name() {
    log_info "Platform name (scripts/check-platform-name.sh)"

    local out rc
    out=$(scripts/check-platform-name.sh 2>&1)
    rc=$?

    if ((rc == 0)); then
        log_success "Platform name: no old name outside the allow list"
        return 0
    fi
    log_error "Platform name: the old name is still used"
    detail "$out"
    hint "rename to bjj-platform / \"BJJ Platform\", or allow a keep-list name with its reason"
    return 1
}

# ---------------------------------------------------------------------------
# Check: YAML syntax
# ---------------------------------------------------------------------------

check_syntax() {
    log_info "YAML parse (yq)"

    local -i errors=0 total=0
    local file out
    while IFS= read -r file; do
        total=$((total + 1))
        progress "parsing $file"
        if ! out=$(yq eval '.' "$file" 2>&1 >/dev/null); then
            progress_done
            log_error "unparseable YAML: $file"
            detail "$out"
            errors=$((errors + 1))
        fi
    done < <(find kubernetes -type f \( -name '*.yaml' -o -name '*.yml' \) | sort)
    progress_done

    ((errors == 0)) && log_success "YAML parse: $total file(s) OK"
    ((errors > 0)) && return 1
    return 0
}

# ---------------------------------------------------------------------------
# Check: kustomize build
# ---------------------------------------------------------------------------

# Renders every kustomization into $RENDER_DIR so the schema and flux checks can
# reuse the output rather than rebuilding it.
check_build() {
    log_info "kustomize build"

    local -i ok=0 failed=0 skipped=0
    local file dir slug out rc
    local -a build_args

    while IFS= read -r file; do
        dir=$(dirname "$file")
        slug=${dir//\//_}

        if [[ ! -s $file ]]; then
            log_warn "empty kustomization.yaml, skipping: $dir"
            skipped=$((skipped + 1))
            continue
        fi

        # Overlays reference bases outside their own directory tree.
        if [[ $dir == */overlays/* || $dir == */overlays ]]; then
            build_args=(--load-restrictor=LoadRestrictionsNone)
        else
            build_args=(--load-restrictor=LoadRestrictionsRootOnly)
        fi

        progress "building $dir"
        out=$(kustomize build "${build_args[@]}" "$dir" 2>"$WORKDIR/logs/$slug.err")
        rc=$?

        if ((rc == 0)); then
            printf '%s\n' "$out" > "$RENDER_DIR/$slug.yaml"
            echo "$dir" > "$RENDER_DIR/$slug.src"
            ok=$((ok + 1))
            ((VERBOSE)) && { progress_done; log_debug "built $dir"; }
        else
            progress_done
            log_error "kustomize build failed: $dir"
            detail "$(cat "$WORKDIR/logs/$slug.err")"
            failed=$((failed + 1))
        fi
    done < <(find kubernetes -name kustomization.yaml -type f | sort)
    progress_done

    local msg="kustomize build: $ok OK"
    ((skipped)) && msg+=", $skipped skipped"
    ((failed == 0)) && log_success "$msg"

    # Extra paths passed on the command line (used by .agent/validate.sh).
    if ((${#EXTRA_PATHS[@]})); then
        local path
        for path in "${EXTRA_PATHS[@]}"; do
            if out=$(kustomize build --load-restrictor=LoadRestrictionsNone "$path" 2>&1 >/dev/null); then
                log_success "kustomize build (extra): $path"
            else
                log_error "kustomize build failed (extra): $path"
                detail "$out"
                failed=$((failed + 1))
            fi
        done
    fi

    ((failed > 0)) && return 1
    return 0
}

# ---------------------------------------------------------------------------
# Check: kubeconform
# ---------------------------------------------------------------------------

# Flux resolves ${VAR} from the cluster-config ConfigMap during postBuild, so
# rendered manifests still carry placeholders that no schema accepts (a
# hostname of "api.${CLUSTER_DOMAIN}" fails the Gateway API DNS pattern).
# Substitute representative dummies first - the shape of the value is what the
# schema checks, not the value itself.
substitute_vars() {
    sed -E \
        -e 's/\$\{[A-Z_]*EMAIL[A-Z_]*\}/test@example.com/g' \
        -e 's/\$\{[A-Z_]*(DOMAIN|HOST|HOSTNAME)[A-Z_]*\}/example.com/g' \
        -e 's/\$\{(TENANT_ID|[A-Z_]*CLIENT_ID)\}/00000000-0000-0000-0000-000000000000/g' \
        -e 's/\$\{[A-Z_]+\}/example/g' \
        "$1"
}

check_schema() {
    log_info "kubeconform (k8s $KUBERNETES_VERSION)"

    if [[ -z $(ls -A "$RENDER_DIR" 2>/dev/null) ]]; then
        log_warn "kubeconform: nothing rendered (run the 'build' check first)"
        return 0
    fi

    local -a args=()
    while IFS= read -r a; do args+=("$a"); done < <(kubeconform_args)
    args+=(-output json -summary -verbose)

    local subst_dir="$WORKDIR/substituted"
    mkdir -p "$subst_dir"

    local -i valid=0 invalid=0 errors=0 skipped=0 bad_files=0
    local rendered slug src json subst

    while IFS= read -r rendered; do
        slug=$(basename "$rendered" .yaml)
        src=$(cat "$RENDER_DIR/$slug.src" 2>/dev/null || echo "$slug")
        json="$WORKDIR/logs/$slug.kubeconform.json"
        subst="$subst_dir/$slug.yaml"

        progress "validating $src"
        substitute_vars "$rendered" > "$subst"
        kubeconform "${args[@]}" "$subst" > "$json" 2>&1

        # A malformed run produces no parseable JSON - surface it rather than
        # silently counting zeros.
        if ! yq -p json -o yaml -e '.summary' "$json" >/dev/null 2>&1; then
            progress_done
            log_error "kubeconform could not process: $src"
            detail "$(head -20 "$json")"
            bad_files=$((bad_files + 1))
            continue
        fi

        valid=$((valid + $(yq -p json -o yaml '.summary.valid' "$json")))
        invalid=$((invalid + $(yq -p json -o yaml '.summary.invalid' "$json")))
        errors=$((errors + $(yq -p json -o yaml '.summary.errors' "$json")))
        skipped=$((skipped + $(yq -p json -o yaml '.summary.skipped' "$json")))

        while IFS= read -r kind; do
            [[ -n $kind ]] && SKIPPED_KINDS+=("$kind")
        done < <(yq -p json -o yaml -r '[.resources[] | select(.status == "statusSkipped") | .kind] | unique | .[]' "$json" 2>/dev/null)

        local problems
        problems=$(yq -p json -o yaml -r '
            [.resources[] | select(.status == "statusInvalid" or .status == "statusError")
             | "  " + .kind + "/" + (.name // "<unnamed>") + ": " + (.msg // "")]
            | .[]' "$json" 2>/dev/null)

        if [[ -n $problems ]]; then
            progress_done
            log_error "kubeconform: invalid manifests from $src"
            detail "$problems"
            bad_files=$((bad_files + 1))
        fi
    done < <(find "$RENDER_DIR" -name '*.yaml' | sort)
    progress_done

    # Validate cluster entrypoints too: they are not part of any kustomization.
    local ks out
    while IFS= read -r ks; do
        local -a plain=()
        while IFS= read -r a; do plain+=("$a"); done < <(kubeconform_args)
        subst="$subst_dir/cluster-$(basename "$(dirname "$ks")")-$(basename "$ks")"
        substitute_vars "$ks" > "$subst"
        if ! out=$(kubeconform "${plain[@]}" "$subst" 2>&1); then
            log_error "kubeconform: $ks"
            detail "$out"
            bad_files=$((bad_files + 1))
        fi
    done < <(find kubernetes/clusters -name '*.yaml' -type f 2>/dev/null | sort)

    if ((bad_files == 0)); then
        log_success "kubeconform: $valid valid, $skipped skipped (no schema)"
    fi

    if ((skipped > 0)) && ((${#SKIPPED_KINDS[@]})) && ((!QUIET)); then
        local kinds
        kinds=$(printf '%s\n' "${SKIPPED_KINDS[@]}" | sort -u | tr '\n' ' ')
        hint "no schema, not validated: ${DIM}${kinds}${NC}"
        ((USE_CATALOG)) || hint "drop --offline/--no-catalog to use the ecosystem catalog"
    fi

    ((bad_files > 0)) && return 1
    return 0
}

# ---------------------------------------------------------------------------
# Check: Flux wiring
# ---------------------------------------------------------------------------

FLUX_KS_FILTER='select(.kind == "Kustomization" and (.apiVersion | test("kustomize.toolkit.fluxcd.io")))'

check_flux() {
    log_info "Flux wiring"

    # Rendered output shows the effective values (overlays patch spec.path), the
    # raw ks.yaml files catch definitions no overlay has wired up yet.
    local -a sources=()
    while IFS= read -r f; do sources+=("$f"); done < <(
        find "$RENDER_DIR" -name '*.yaml' 2>/dev/null | sort
        find kubernetes -name 'ks.yaml' -type f 2>/dev/null | sort
        find kubernetes/clusters -name '*.yaml' -type f 2>/dev/null | sort
    )

    if ((${#sources[@]} == 0)); then
        log_warn "Flux wiring: nothing to inspect (run the 'build' check first)"
        return 0
    fi

    local -i problems=0

    # Every Kustomization name declared anywhere in the repo.
    local names_file="$WORKDIR/logs/ks-names.txt"
    yq -N e "$FLUX_KS_FILTER | .metadata.name" "${sources[@]}" 2>/dev/null |
        grep -v '^null$' | sort -u > "$names_file"
    local -i ks_count
    ks_count=$(wc -l < "$names_file" | tr -d ' ')

    # 1. spec.path must exist, otherwise Flux fails silently at reconcile time.
    local line name path
    while IFS='|' read -r name path; do
        [[ -z $name || $name == null ]] && continue
        if [[ -z $path || $path == null ]]; then
            log_error "Flux Kustomization '$name' has no spec.path"
            problems=$((problems + 1))
        elif [[ ! -d ${path#./} ]]; then
            log_error "Flux Kustomization '$name' points at a missing path: $path"
            hint "nothing at ${REPO_ROOT}/${path#./}"
            problems=$((problems + 1))
        fi
    done < <(yq -N e "$FLUX_KS_FILTER | (.metadata.name // \"\") + \"|\" + (.spec.path // \"\")" \
        "${sources[@]}" 2>/dev/null | sort -u)

    # 2. dependsOn must resolve, otherwise the chain stalls forever.
    while IFS='|' read -r name dep; do
        [[ -z $dep || $dep == null ]] && continue
        if ! grep -qxF "$dep" "$names_file"; then
            log_error "Flux Kustomization '$name' dependsOn '$dep', which does not exist"
            hint "known names: $(tr '\n' ' ' < "$names_file" | head -c 200)..."
            problems=$((problems + 1))
        fi
    done < <(yq -N e "$FLUX_KS_FILTER | .metadata.name as \$n | (.spec.dependsOn // [])[] | \$n + \"|\" + .name" \
        "${sources[@]}" 2>/dev/null | sort -u)

    # 3. Deprecated Flux API versions.
    local deprecated
    deprecated=$(grep -rEn 'apiVersion:[[:space:]]*(helm|kustomize|source|image|notification)\.toolkit\.fluxcd\.io/v[0-9]+(alpha|beta)[0-9]+' \
        kubernetes/ 2>/dev/null)
    if [[ -n $deprecated ]]; then
        log_error "deprecated Flux API version(s) in use"
        detail "$deprecated"
        problems=$((problems + 1))
    fi

    # 4. Mutable OCI references (mirrors the CI deny-pattern).
    local mutable
    mutable=$(grep -rEn 'url:[[:space:]]*oci://.+:latest([[:space:]]|$)' kubernetes/ 2>/dev/null)
    if [[ -n $mutable ]]; then
        log_error "mutable OCI reference (:latest) - pin a digest or semver tag"
        detail "$mutable"
        problems=$((problems + 1))
    fi

    ((problems == 0)) && log_success "Flux wiring: $ks_count Kustomization(s), paths and dependsOn resolve"
    ((problems > 0)) && return 1
    return 0
}

# ---------------------------------------------------------------------------
# Check: repo guardrails (CLAUDE.md "Critical Rules")
# ---------------------------------------------------------------------------

check_policy() {
    log_info "Repo guardrails"

    local -i problems=0 checks=0

    # Rule 4: the mesh is ambient-only - no sidecar injection anywhere.
    checks=$((checks + 1))
    local sidecar
    sidecar=$(grep -rn 'istio-injection\|sidecar\.istio\.io/inject' kubernetes/ 2>/dev/null)
    if [[ -n $sidecar ]]; then
        log_error "sidecar injection found - the mesh is ambient-only"
        detail "$sidecar"
        hint "enroll namespaces with 'istio.io/dataplane-mode: ambient' instead"
        problems=$((problems + 1))
    fi

    # Rule 3: istiod / istio-base are mutated by external controllers.
    checks=$((checks + 1))
    local hr mode drift_bad=""
    while IFS= read -r hr; do
        mode=$(yq -N e 'select(.kind == "HelmRelease") | .spec.driftDetection.mode // ""' "$hr" 2>/dev/null | head -1)
        [[ $mode == enabled ]] && drift_bad+="$hr: driftDetection.mode=enabled"$'\n'
    done < <(find kubernetes -path '*istio-base*' -name 'helmrelease*.yaml' -o -path '*istiod*' -name 'helmrelease*.yaml' 2>/dev/null)
    if [[ -n $drift_bad ]]; then
        log_error "driftDetection must be 'warn' on istiod / istio-base"
        detail "$drift_bad"
        problems=$((problems + 1))
    fi

    # Rule 2: setting webhook.url.host breaks AKS API server webhook calls.
    checks=$((checks + 1))
    local webhook_host
    webhook_host=$(find kubernetes -path '*cert-manager*' -name '*.yaml' -exec \
        yq -N e 'select(.kind == "HelmRelease") | select(.spec.values.webhook.url.host != null) | .metadata.name' {} \; 2>/dev/null | grep -v '^$')
    if [[ -n $webhook_host ]]; then
        log_error "cert-manager sets webhook.url.host - breaks AKS API server calls"
        detail "$webhook_host"
        problems=$((problems + 1))
    fi

    # Workload namespaces that route through the gateway need both mesh labels.
    # Istio's own namespaces stay out of the dataplane by design.
    checks=$((checks + 1))
    local ns_missing="" ns name dataplane access
    while IFS= read -r ns; do
        name=$(yq -N e 'select(.kind == "Namespace") | .metadata.name' "$ns" 2>/dev/null | head -1)
        [[ -z $name ]] && continue
        case $name in
            istio-*|flux-system|kube-*) continue ;;
        esac
        dataplane=$(yq -N e 'select(.kind == "Namespace") | .metadata.labels."istio.io/dataplane-mode" // ""' "$ns" 2>/dev/null | head -1)
        access=$(yq -N e 'select(.kind == "Namespace") | .metadata.labels."gateway-access" // ""' "$ns" 2>/dev/null | head -1)
        if [[ $access == "true" && $dataplane != "ambient" ]]; then
            ns_missing+="$name: gateway-access=true but istio.io/dataplane-mode=${dataplane:-<unset>}"$'\n'
        fi
    done < <(grep -rl 'kind: Namespace' kubernetes/ 2>/dev/null | sort -u)
    if [[ -n $ns_missing ]]; then
        log_warn "namespace(s) exposed to the gateway but not enrolled in the mesh"
        detail "$ns_missing"
    fi

    ((problems == 0)) && log_success "Repo guardrails: $checks rule(s) OK"
    ((problems > 0)) && return 1
    return 0
}

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------

print_summary() {
    echo ""
    echo "========================================="
    echo "          Validation Summary"
    echo "========================================="
    printf "  ${GREEN}%-10s${NC} %d\n" "Passed:"   "$PASSED"
    printf "  ${YELLOW}%-10s${NC} %d\n" "Warnings:" "$WARNINGS"
    printf "  ${RED}%-10s${NC} %d\n"   "Failed:"   "$FAILED"
    ((${#FIXED_FILES[@]})) &&
        printf "  ${BLUE}%-10s${NC} %d\n" "Fixed:" "${#FIXED_FILES[@]}"
    echo "========================================="

    if ((FAILED > 0)); then
        echo ""
        echo "${RED}${BOLD}Failures${NC}"
        local -i i=1
        local f
        for f in "${FAILURES[@]}"; do
            echo "  ${RED}$i.${NC} $f"
            i=$((i + 1))
        done
        echo ""
        echo "${DIM}Re-run a single check for full output, e.g.:${NC}"
        echo "${DIM}  scripts/validate.sh --verbose --only build${NC}"
        echo ""
        echo "${RED}Validation failed with $FAILED error(s)${NC}"
        return 1
    fi

    if ((WARNINGS > 0)); then
        echo "${YELLOW}Validation passed with $WARNINGS warning(s)${NC}"
    else
        echo "${GREEN}All validations passed!${NC}"
    fi
    return 0
}

# ---------------------------------------------------------------------------

main() {
    parse_args "$@"
    anchor_repo_root

    ((QUIET)) || {
        echo "========================================="
        echo "    Flux GitOps Manifest Validation"
        echo "========================================="
        echo "${DIM}repo: $REPO_ROOT | checks: ${ENABLED_CHECKS[*]:-none}${NC}"
        echo ""
    }

    check_dependencies
    setup_workdir

    # The schema download only matters to the kubeconform pass.
    if enabled schema; then
        download_flux_schemas
    fi

    # 'build' has to run when a later check needs the rendered output.
    if ! enabled build && { enabled schema || enabled flux; }; then
        log_debug "enabling 'build': required by schema/flux"
        ENABLED_CHECKS+=(build)
    fi

    local check
    for check in "${ALL_CHECKS[@]}"; do
        enabled "$check" || continue
        "check_$check"
    done

    print_summary
}

main "$@"
