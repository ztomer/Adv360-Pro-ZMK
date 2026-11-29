#!/usr/bin/env bash
# check_keymap_build.sh -- the keymap must BUILD before it is pushed (ROADMAP P0.5).
#
#   tools/check_keymap_build.sh            # build both halves in the pinned image, unless this
#                                          # exact config/ already built green
#   tools/check_keymap_build.sh --probe    # prove the gate goes red, with a stub engine
#
# Before this, the only thing that compiled config/ was GitHub CI: a keymap that did not parse
# was pushed and found there. This builds what `make` builds -- the left half with ZMK Studio
# (bin/build.sh) and the right half -- in the image the Dockerfile pins (tools/check_image_pin.py
# keeps that the same image CI uses).
#
# CACHED BY CONTENT, never by "did config/ change in this push": the key is a hash of every file
# the firmware is built from (config/, Dockerfile, bin/build.sh). A key that built green once is
# not rebuilt; any byte changed there rebuilds. Stamps live in the git common dir, so the pre-push
# gate's clean worktree sees the stamps an interactive run left.
#
# NEVER SKIPS: no container engine, or one that does not answer, is a red with the remedy named.
# A gate that passes because the build could not run is the failure this gate exists to remove.
#
# Seams (for --probe and for a machine with podman): DOCKER names the engine; KEYMAP_BUILD_STAMPS
# names the stamp directory.
set -euo pipefail
GOH="${GOH_DIR:-${GOH:-$HOME/Projects/gates_of_heck}}"
# shellcheck source=/dev/null
. "$GOH/tui/lib.sh"
# A docker engine that is down is started (colima) and stopped again only if goh started it and no
# other gate or container is on it (goh lib/container_runtime.sh, GOH.CR1); podman is left to its own.
# shellcheck source=/dev/null
. "$GOH/lib/container_runtime.sh"
trap goh_container_runtime_down EXIT

ROOT="$(git rev-parse --show-toplevel)"
SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
IMAGE_TAG="adv360-zmk-gate"

engine() {
    if [ -n "${DOCKER:-}" ]; then printf '%s\n' "$DOCKER"; return; fi
    command -v podman || command -v docker || true
}

# Every tracked or untracked-unignored file the firmware build reads, hashed with its path.
build_key() {
    (
        cd "$ROOT"
        git ls-files -z --cached --others --exclude-standard -- config Dockerfile bin/build.sh \
            | sort -z | xargs -0 shasum -a 256
    ) | shasum -a 256 | cut -c1-16
}

build() {
    local docker="$1" log="$2" stage="$3"
    "$docker" build --quiet --tag "$IMAGE_TAG" --file "$ROOT/Dockerfile" "$ROOT" >"$log" 2>&1 || return 1
    # config/version.dtsi is committed EMPTY and generated per build (macros.dtsi needs the
    # macro_ver it defines). Generate it the way `make` does, with the repo's own script, into a
    # staged copy of config/ -- the gate never writes the working tree.
    (
        cd "$ROOT"
        git ls-files -z --cached --others --exclude-standard -- config | tar --null -T - -cf - | tar -xf - -C "$stage"
    ) >>"$log" 2>&1 || return 1
    (cd "$stage" && GIT_DIR="$(git -C "$ROOT" rev-parse --absolute-git-dir)" GIT_WORK_TREE="$ROOT" \
        "$ROOT/bin/get_version_local.sh" clique) >>"$log" 2>&1 || return 1
    # bin/build.sh writes its .uf2 files to ./firmware, which the image does not have; the gate
    # keeps nothing, so the directory lives and dies with the container.
    "$docker" run --rm \
        -v "$stage/config:/app/config:ro" \
        -e TIMESTAMP=gate -e COMMIT=gate -e BUILD_RIGHT=true \
        "$IMAGE_TAG" bash -c 'mkdir -p firmware && ./build.sh' >>"$log" 2>&1
}

# The base the image actually builds from: the commit the Dockerfile's `west update` fetched when
# the image was built. The image is the local build's copy of the base, and the pin in
# config/west.yml is a MOVING branch -- so this is the number the gap is measured against (the
# branch head is what CI builds). Empty when the image cannot say.
baked_base() {
    local docker="$1"
    "$docker" run --rm --entrypoint git "$IMAGE_TAG" -C /app/zmk rev-parse HEAD 2>/dev/null \
        | tr -d '[:space:]'
}

run() {
    local docker stamps key log stage
    docker="$(engine)"
    if [ -z "$docker" ] || ! command -v "$docker" >/dev/null 2>&1; then
        err "keymap build: no container engine (podman or docker) on PATH${DOCKER:+ (DOCKER=$DOCKER)}"
        err "  install one (brew install docker colima), or set DOCKER; this gate never skips"
        return 1
    fi
    # The subject first: with no keymap there is nothing to build, and finding that out from a
    # failed image build cost colima's start and stop (CIP.ADV360PROZMK).
    if [ ! -f "$ROOT/config/adv360.keymap" ]; then
        err "keymap build: config/adv360.keymap is missing -- the build lost its subject"
        return 1
    fi
    # The stamp is read before the engine is brought up: a hit needs no engine, and starting
    # colima for it cost ~15 s of start and stop per push (CIP.ADV360PROZMK).
    stamps="${KEYMAP_BUILD_STAMPS:-$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir)/keymap-build-stamps}"
    mkdir -p "$stamps"
    key="$(build_key)"
    if [ -f "$stamps/$key" ]; then
        ok "keymap build: config/ $key already built green ($(awk '{print $1}' "$stamps/$key"))"
        return 0
    fi
    if [ "${docker##*/}" = docker ]; then
        DOCKER="$docker" goh_container_runtime_up "adv360 keymap build" || return 1
    elif ! "$docker" info >/dev/null 2>&1; then
        err "keymap build: $docker is installed but its engine is not running"
        err "  start it, then re-run; this gate never skips"
        return 1
    fi
    log="$stamps/$key.log"
    stage="$(mktemp -d "$stamps/stage.XXXXXX")"
    info "keymap build: building both halves for config/ $key (log: $log)"
    local built=0
    build "$docker" "$log" "$stage" || built=1
    find "$stage" -delete
    if [ "$built" != 0 ]; then
        err "keymap build: FAILED for config/ $key; the errors:"
        # The compiler's own lines name the file and line (devicetree errors read
        # "/app/config/adv360.keymap:LINE..."); show those, else the tail.
        local errors
        errors="$(grep -E '(error|Error|ERROR)' "$log" | grep -v 'Werror' || true)"
        if [ -n "$errors" ]; then
            head -n 20 <<<"$errors" >&2
        else
            tail -n 20 "$log" >&2
        fi
        return 1
    fi
    # The stamp carries the base the image baked, next to the time: the pin is a moving branch,
    # so "the local build and CI build the same base" is a fact to be read, not a thing to assume.
    printf '%s %s\n' "$(date -u +"%Y-%m-%dT%H:%MZ")" "$(baked_base "$docker")" >"$stamps/$key"
    ok "keymap build: both halves built for config/ $key"
}

# --- self-proof: a stub engine, a scratch repo, no network --------------------------------------
probe() {
    local scratch stub calls failed=0 out
    scratch="$(mktemp -d "${TMPDIR:-/tmp}/keymap-build-probe.XXXXXX")"
    git -C "$scratch" init -q
    mkdir -p "$scratch/config" "$scratch/bin"
    printf 'keymap\n' >"$scratch/config/adv360.keymap"
    printf 'FROM x\n' >"$scratch/Dockerfile"
    printf 'true\n' >"$scratch/bin/build.sh"
    printf '#!/usr/bin/env bash\necho "macro_ver: macro_ver {};" >config/version.dtsi\n' >"$scratch/bin/get_version_local.sh"
    chmod +x "$scratch/bin/get_version_local.sh"
    stub="$scratch/engine"
    calls="$scratch/calls"
    # The stub answers `info` and `build`; `run` fails when the keymap holds BROKEN, naming it
    # the way dtc does, and answers the base the image baked when the gate reads it.
    cat >"$stub" <<EOF
#!/usr/bin/env bash
case "\$1" in
    info|build) echo "\$1" >>"$calls"; exit 0 ;;
    run)
        case "\$*" in
            *rev-parse*)
                echo "run-base" >>"$calls"
                echo "d93499bb877f2711989e6cbbe1feed9e9a792ca3"
                exit 0 ;;
        esac
        echo "run" >>"$calls"
        if grep -q BROKEN "$scratch/config/adv360.keymap"; then
            echo "Error: /app/config/adv360.keymap:3.1-2 syntax error"; exit 1
        fi; exit 0 ;;
    *) echo "\$1" >>"$calls"; exit 0 ;;
esac
EOF
    chmod +x "$stub"

    expect() { # name, want (0 green / 1 red), command...
        local name="$1" want="$2" got=0
        shift 2
        out="$("$@" 2>&1)" || got=1
        if [ "$got" != "$want" ]; then
            err "keymap build probe: $name: expected $([ "$want" = 0 ] && echo green || echo red)"
            printf '%s\n' "$out" >&2
            failed=1
        fi
    }
    (
        cd "$scratch"
        export KEYMAP_BUILD_STAMPS="$scratch/stamps"
        ROOT="$scratch"
        # An empty tree is a red before the engine is touched: building nothing started colima
        # and ran a failing image build, 19.5 s of the empty-tree sweep (CIP.ADV360PROZMK).
        mv "$scratch/config/adv360.keymap" "$scratch/keymap.away"
        DOCKER="$stub" expect "no keymap" 1 run
        case "$out" in
            *"adv360.keymap is missing"*) ;;
            *) err "keymap build probe: an empty config/ was not named: $out"; failed=1 ;;
        esac
        [ ! -s "$calls" ] || { err "keymap build probe: an empty config/ reached the engine"; failed=1; }
        mv "$scratch/keymap.away" "$scratch/config/adv360.keymap"
        DOCKER="$scratch/missing" expect "no engine" 1 run
        DOCKER="$stub"
        export DOCKER
        expect "good keymap" 0 run
        expect "cached keymap" 0 run
        [ "$(grep -c '^run$' "$calls")" = 1 ] || { err "keymap build probe: cached key rebuilt"; failed=1; }
        printf 'BROKEN\n' >>"$scratch/config/adv360.keymap"
        expect "broken keymap" 1 run
        case "$out" in
            *adv360.keymap*) ;;
            *) err "keymap build probe: the red did not name the keymap: $out"; failed=1 ;;
        esac
        expect "broken keymap stays red" 1 run
        # A docker engine that is down is started and stopped again (the whole gate, so its EXIT
        # trap runs): the stub answers `info` only once the colima stub has brought it up.
        mkdir -p "$scratch/d"
        cat >"$scratch/d/docker" <<EOF
#!/usr/bin/env bash
case "\$1" in
    info) [ -f "$scratch/up" ] || exit 1; echo info >>"$calls"; exit 0 ;;
    *) exec "$stub" "\$@" ;;
esac
EOF
        printf '#!/usr/bin/env bash\necho "colima $1" >>"%s"\ncase "$1" in start) : >"%s/up" ;; stop) rm -f "%s/up" ;; esac\n' \
            "$calls" "$scratch" "$scratch" >"$scratch/colima"
        chmod +x "$scratch/d/docker" "$scratch/colima"
        DOCKER="$scratch/d/docker" COLIMA="$scratch/colima" GOH_CONTAINER_STATE="$scratch/state" \
            expect "docker down: started" 1 bash "$SELF"
        grep -q '^colima start$' "$calls" && grep -q '^colima stop$' "$calls" \
            || { err "keymap build probe: a docker that was down was not started and stopped"; failed=1; }
        # A key already built green needs no engine: a stamp hit that starts colima pays ~15 s of
        # start and stop for a verdict it read off disk (CIP.ADV360PROZMK, measured 2026-11-29).
        printf 'keymap\n' >"$scratch/config/adv360.keymap"
        starts="$(grep -c '^colima start$' "$calls")"
        DOCKER="$scratch/d/docker" COLIMA="$scratch/colima" GOH_CONTAINER_STATE="$scratch/state" \
            expect "docker down: cached key" 0 bash "$SELF"
        [ "$(grep -c '^colima start$' "$calls")" = "$starts" ] \
            || { err "keymap build probe: a cached key started the container runtime"; failed=1; }
        exit "$failed"
    ) || failed=1
    find "$scratch" -delete
    if [ "$failed" = 0 ]; then
        ok "keymap build probe: no engine red, good green, cache reused, broken keymap red and named, a down docker started and stopped, a cached key left it down, an empty config/ red without the engine"
    fi
    return "$failed"
}

if [ "${1:-}" = "--probe" ]; then
    probe
else
    run
fi
