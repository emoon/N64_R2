#!/usr/bin/env bash
# Headless VHDL-2008 testbench runner using GHDL (-a/-e/-r --std=08).
set -euo pipefail

ghdl_bin=""
workdir=""
top_entity=""
mem_sources=()
work_sources=()

while (($# > 0)); do
    case "$1" in
        --ghdl)
            ghdl_bin="$2"
            shift 2
            ;;
        --workdir)
            workdir="$2"
            shift 2
            ;;
        --top)
            top_entity="$2"
            shift 2
            ;;
        --mem)
            mem_sources+=("$2")
            shift 2
            ;;
        --)
            shift
            work_sources=("$@")
            break
            ;;
        *)
            echo "run_ghdl.sh: unknown option: $1" >&2
            exit 2
            ;;
    esac
done

if [[ -z "$top_entity" || ${#work_sources[@]} -eq 0 ]]; then
    echo "Usage: run_ghdl.sh [--ghdl <path>] [--workdir <dir>] --top <entity> [--mem <file>]... -- <sources...>" >&2
    exit 2
fi

ghdl_bin="${ghdl_bin:-${GHDL:-ghdl}}"

if ! command -v "$ghdl_bin" >/dev/null 2>&1; then
    echo "run_ghdl.sh: ghdl executable not found (${ghdl_bin})" >&2
    exit 1
fi

abs_path() {
    local target="$1"
    if [[ "$target" == /* ]]; then
        printf '%s\n' "$target"
    else
        printf '%s/%s\n' "$(cd "$(dirname "$target")" && pwd)" "$(basename "$target")"
    fi
}

if [[ "$ghdl_bin" == */* ]]; then
    ghdl_bin="$(abs_path "$ghdl_bin")"
fi

abs_mem_sources=()
for src in "${mem_sources[@]}"; do
    abs_mem_sources+=("$(abs_path "$src")")
done

abs_work_sources=()
for src in "${work_sources[@]}"; do
    abs_work_sources+=("$(abs_path "$src")")
done

if [[ -z "$workdir" ]]; then
    run_dir="$(mktemp -d)"
else
    mkdir -p "$workdir"
    workdir="$(abs_path "$workdir")"
    run_dir="$(mktemp -d "${workdir%/}/ghdl.XXXXXX")"
fi
trap 'rm -rf "$run_dir"' EXIT

cd "$run_dir"

if ((${#abs_mem_sources[@]} > 0)); then
    "$ghdl_bin" -a --std=08 --work=mem --workdir="$run_dir" "${abs_mem_sources[@]}"
fi

"$ghdl_bin" -a --std=08 --work=work --workdir="$run_dir" -P"$run_dir" "${abs_work_sources[@]}"
"$ghdl_bin" -e --std=08 --work=work --workdir="$run_dir" -P"$run_dir" "$top_entity"
"$ghdl_bin" -r --std=08 --work=work --workdir="$run_dir" -P"$run_dir" "$top_entity" \
    --assert-level=error --ieee-asserts=disable-at-0
