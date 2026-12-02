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
# names the stamp directory. The stamp store's states and format belong to tools/keymap_stamps.py;
# this gate reads and writes it only through that module.
set -euo pipefail
GOH="${GOH_DIR:-${GOH:-$HOME/Projects/gates_of_heck}}"
# shellcheck source=/dev/null
. "$GOH/tui/lib.sh"
# A docker engine that is down is started (colima) and stopped again only if goh started it and no
# other gate or container is on it (goh lib/container_runtime.sh, GOH.CR1); podman is left to its own.
# shellcheck source=/dev/null
. "$GOH/lib/container_runtime.sh"
# The build's stage dir (a copy of config/ in the stamp store) goes with the gate on every exit it
# can trap: bash runs the EXIT trap on Ctrl-C, TERM and HUP too (the probe kills a build with each).
# SIGKILL cannot be trapped; the next run reaps what such a build left (keymap_stamps.py reap,
# A360.STAGELEAK).
STAGE=""
on_exit() {
    if [ -n "$STAGE" ]; then find "$STAGE" -delete 2>/dev/null || true; fi
    goh_container_runtime_down
}
trap on_exit EXIT

ROOT="$(git rev-parse --show-toplevel)"
SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
IMAGE_TAG="adv360-zmk-gate"

# The stamp store's one owner (tools/keymap_stamps.py), found beside this gate so a copy run from
# a scratch directory uses its own sibling.
stamps_py() {
    bash "$GOH/gates/python.sh" "$(dirname "$SELF")/keymap_stamps.py" "$@"
}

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
    local docker stamps key log stage hit base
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
    stamps="$(stamps_py dir "$ROOT")"
    mkdir -p "$stamps"
    # A build killed outright left its stage dir behind; its owner is gone, so it is reaped here
    # and named. A running build's stage dir is left alone (A360.STAGELEAK).
    local reaped name
    reaped="$(stamps_py reap "$stamps")" || { err "keymap build: could not reap stage dirs in $stamps"; return 1; }
    while IFS= read -r name; do
        [ -z "$name" ] || warn "keymap build: reaped $name, the stage dir of an interrupted build"
    done <<<"$reaped"
    key="$(build_key)"
    local code=0
    hit="$(stamps_py lookup "$stamps" "$key")" || code=$?
    case "$code" in
        0) ok "keymap build: config/ $key already built green (${hit%% *})"; return 0 ;;
        1) ;;
        *) err "keymap build: the stamp store at $stamps is not readable: $hit"; return 1 ;;
    esac
    if [ "${docker##*/}" = docker ]; then
        DOCKER="$docker" goh_container_runtime_up "adv360 keymap build" || return 1
    elif ! "$docker" info >/dev/null 2>&1; then
        err "keymap build: $docker is installed but its engine is not running"
        err "  start it, then re-run; this gate never skips"
        return 1
    fi
    log="$stamps/$key.log"
    stage="$(mktemp -d "$(stamps_py stage "$stamps" "$$")XXXXXX")"
    STAGE="$stage"
    info "keymap build: building both halves for config/ $key (log: $log)"
    local built=0
    build "$docker" "$log" "$stage" || built=1
    find "$stage" -delete
    STAGE=""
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
    # A base the image cannot say is recorded as "unknown", never as a missing field.
    base="$(baked_base "$docker")" || base=""
    stamps_py record "$stamps" "$key" "$(date -u +"%Y-%m-%dT%H:%MZ")" "${base:-unknown}" || return 1
    ok "keymap build: both halves built for config/ $key"
}

# --- self-proof: a stub engine, a scratch repo, no network --------------------------------------
probe() {
    local scratch stub calls failed=0 out makefile="$ROOT/Makefile"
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
                [ -f "$scratch/nobase" ] && exit 1
                echo "d93499bb877f2711989e6cbbe1feed9e9a792ca3"
                exit 0 ;;
        esac
        echo "run" >>"$calls"
        printf '%s\n' "\$*" >>"$scratch/runargs"
        if [ -f "$scratch/hold" ]; then
            echo held >>"$calls"
            for _ in \$(seq 600); do [ -f "$scratch/release" ] && break; sleep 0.05; done
        fi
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
        # The stamp store's states (tools/keymap_stamps.py, HS.ADV360PROZMK): a green build is
        # stamped "WHEN BASE"; an image that cannot say its base is stamped "unknown", not left
        # with a missing field the reader took for "no stamp"; a second record of a green key, a
        # malformed record and a malformed stamp are refused.
        local good stamped
        good="$(build_key)"
        stamped="$(stamps_py lookup "$KEYMAP_BUILD_STAMPS" "$good")" || stamped=""
        case "$stamped" in
            *T*Z\ d93499bb877f2711989e6cbbe1feed9e9a792ca3) ;;
            *) err "keymap build probe: a green build was not stamped WHEN BASE: '$stamped'"; failed=1 ;;
        esac
        printf 'variant\n' >>"$scratch/config/adv360.keymap"
        : >"$scratch/nobase"
        expect "base unreadable" 0 run
        mv "$scratch/nobase" "$scratch/nobase.done"
        stamped="$(stamps_py lookup "$KEYMAP_BUILD_STAMPS" "$(build_key)")" || stamped=""
        case "$stamped" in
            *T*Z\ unknown) ;;
            *) err "keymap build probe: an unreadable base was not stamped 'unknown': '$stamped'"; failed=1 ;;
        esac
        expect "green key recorded twice" 1 stamps_py record "$KEYMAP_BUILD_STAMPS" "$good" 2026-11-29T12:00Z unknown
        expect "empty base recorded" 1 stamps_py record "$KEYMAP_BUILD_STAMPS" 0123456789abcdef 2026-11-29T12:00Z ""
        expect "bad time recorded" 1 stamps_py record "$KEYMAP_BUILD_STAMPS" 0123456789abcdef yesterday unknown
        [ ! -e "$KEYMAP_BUILD_STAMPS/0123456789abcdef" ] || { err "keymap build probe: a refused record was written"; failed=1; }
        local bad
        bad="$KEYMAP_BUILD_STAMPS/$(build_key)"
        mv "$bad" "$bad.good"
        printf '2026-11-29T12:00Z not-a-base\n' >"$bad"
        expect "malformed stamp" 1 run
        case "$out" in
            *"not readable"*) ;;
            *) err "keymap build probe: a malformed stamp was not named: $out"; failed=1 ;;
        esac
        mv "$bad.good" "$bad"
        printf 'BROKEN\n' >>"$scratch/config/adv360.keymap"
        expect "broken keymap" 1 run
        case "$out" in
            *adv360.keymap*) ;;
            *) err "keymap build probe: the red did not name the keymap: $out"; failed=1 ;;
        esac
        expect "broken keymap stays red" 1 run
        # An interrupted build leaves no stage dir in the store (A360.STAGELEAK). A signal the gate
        # can trap (Ctrl-C's INT, TERM, HUP; sent to the whole process group, as a terminal does)
        # removes the build's own; SIGKILL cannot be trapped, so the next run reaps what a killed
        # build left and names it. A stage dir whose owner is still running is never reaped.
        cp "$scratch/config/adv360.keymap" "$scratch/keymap.broken"
        printf 'keymap\nheld\n' >"$scratch/config/adv360.keymap"
        : >"$scratch/hold"
        local sig gate held left
        for sig in INT TERM HUP KILL; do
            rm -f "$scratch/release"
            held="$(grep -c '^held$' "$calls" || true)"
            # Its own process group with INT at its default, as a terminal's foreground job has it:
            # an async command in a script starts with INT ignored, and bash cannot trap a signal
            # ignored at entry. Not `set -m`: job control stops itself (SIGTTIN) when the probe
            # runs in a background group of a terminal, as tools/run_proofs.sh runs it.
            GOH_CONTAINER_STATE="$scratch/state" perl -e '$SIG{INT} = "DEFAULT"; setpgrp(0, 0); exec @ARGV or die "exec: $!"' \
                -- bash "$SELF" >"$scratch/gate.out" 2>&1 </dev/null &
            gate=$!
            for _ in $(seq 600); do
                [ "$(grep -c '^held$' "$calls" || true)" != "$held" ] && break
                sleep 0.05
            done
            [ "$(grep -c '^held$' "$calls" || true)" != "$held" ] \
                || { err "keymap build probe: the build to interrupt by $sig never reached the engine: $(cat "$scratch/gate.out")"; failed=1; }
            kill -"$sig" -- -"$gate" 2>/dev/null || true
            : >"$scratch/release"
            wait "$gate" 2>/dev/null && { err "keymap build probe: a build killed by $sig exited green"; failed=1; }
            left="$(find "$KEYMAP_BUILD_STAMPS" -maxdepth 1 -name 'stage.*' | sort)"
            if [ "$sig" = KILL ]; then
                [ -n "$left" ] || { err "keymap build probe: SIGKILL left no stage dir: the reap below proves nothing"; failed=1; }
            elif [ -n "$left" ]; then
                err "keymap build probe: a build interrupted by $sig left its stage dir: $left"
                failed=1
                find "$KEYMAP_BUILD_STAMPS" -maxdepth 1 -name 'stage.*' -exec rm -rf {} +
            fi
        done
        rm -f "$scratch/hold"
        mkdir "$KEYMAP_BUILD_STAMPS/stage.legacy" "$KEYMAP_BUILD_STAMPS/stage.$$.live01"
        expect "build after a killed one" 0 run
        local name
        for name in ${left##*/} stage.legacy; do
            case "$out" in
                *"reaped"*"$name"*) ;;
                *) err "keymap build probe: the stage dir $name was not reaped and named: $out"; failed=1 ;;
            esac
        done
        left="$(find "$KEYMAP_BUILD_STAMPS" -maxdepth 1 -name 'stage.*' | sort)"
        [ "$left" = "$KEYMAP_BUILD_STAMPS/stage.$$.live01" ] \
            || { err "keymap build probe: after the reap the store holds '$left', want only the live owner's"; failed=1; }
        rm -rf "$KEYMAP_BUILD_STAMPS/stage.$$.live01"
        mv "$scratch/keymap.broken" "$scratch/config/adv360.keymap"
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
        # config/version.dtsi is committed EMPTY and `make` generates it per build; a make that
        # fails must still restore it, or the tree is left holding a generated macro the next
        # commit can carry (HS.ADV360PROZMK). The repo's own Makefile, against a failing engine
        # and against a failing build.
        if [ -f "$makefile" ]; then
            cp "$makefile" "$scratch/Makefile"
            : >"$scratch/config/version.dtsi"
            git -C "$scratch" add -A
            git -C "$scratch" -c user.name=probe -c user.email=probe@localhost commit -qm fixture
            local half engine
            # The stub's build passes and its run fails on a BROKEN keymap: the red half of make.
            printf 'BROKEN\n' >>"$scratch/config/adv360.keymap"
            # `make -C` from another directory builds what `make` builds from the repo root: the
            # mounts are the Makefile's directory, never the caller's ($(PWD) was, A360.STAGELEAK).
            local from_root from_elsewhere
            : >"$scratch/runargs"
            make -s -C "$scratch" all DOCKER="$stub" TIMESTAMP=probe >/dev/null 2>&1 || true
            from_root="$(cat "$scratch/runargs")"
            : >"$scratch/runargs"
            (cd "$scratch/d" && make -s -C "$scratch" all DOCKER="$stub" TIMESTAMP=probe) >/dev/null 2>&1 || true
            from_elsewhere="$(cat "$scratch/runargs")"
            local mounted
            mounted="${from_root#* -v }"
            mounted="${mounted%%/firmware:/app/firmware*}"
            [ "$(cd "$mounted" 2>/dev/null && pwd -P)" = "$(cd "$scratch" && pwd -P)" ] \
                || { err "keymap build probe: make from the root did not mount its own firmware/: '$from_root'"; failed=1; }
            [ "$from_elsewhere" = "$from_root" ] \
                || { err "keymap build probe: make -C from another directory ran '$from_elsewhere', from the root '$from_root'"; failed=1; }
            for engine in false "$stub"; do
                for half in all left; do
                    expect "make $half, engine ${engine##*/} fails" 1 make -s -C "$scratch" "$half" DOCKER="$engine"
                    [ ! -s "$scratch/config/version.dtsi" ] \
                        || { err "keymap build probe: a failed make $half left config/version.dtsi generated"; failed=1; }
                done
            done
        else
            err "keymap build probe: no Makefile at $makefile to prove"
            failed=1
        fi
        exit "$failed"
    ) || failed=1
    find "$scratch" -delete
    if [ "$failed" = 0 ]; then
        ok "keymap build probe: no engine red, good green, cache reused, stamps well-formed and refused when not, broken keymap red and named, a down docker started and stopped, a cached key left it down, an empty config/ red without the engine, a failed make restores config/version.dtsi, make -C mounts the Makefile's tree, an interrupted build leaves no stage dir or the next run reaps and names it"
    fi
    return "$failed"
}

if [ "${1:-}" = "--probe" ]; then
    probe
else
    run
fi
