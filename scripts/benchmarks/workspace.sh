# Os comandos rodam em primeiro plano. O Bash espera o filho parar antes
# de atender os sinais e executar a limpeza.
create_benchmark_workspace() {
  case "$1" in
    capture|speech|preview|sanitization|vocabulary) ;;
    *) return 2 ;;
  esac
  local root="${TMPDIR:-/tmp}"
  readonly BENCH_KIND="$1"
  readonly BENCH_PREFIX="${root%/}/zspeak-$BENCH_KIND-bench."
  TASK_TEMP="$(mktemp -d "${BENCH_PREFIX}XXXXXX")" || return 1
  readonly TASK_TEMP
  readonly BENCH_OWNER="zspeak $BENCH_KIND pid=$$ path=$TASK_TEMP discard=exit"
  printf '%s\n' "$BENCH_OWNER" > "$TASK_TEMP/.owner"
  trap 'cleanup_benchmark_workspace' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
}

cleanup_benchmark_workspace() {
  if [[ "$TASK_TEMP" != "$BENCH_PREFIX"?????? || ! -d "$TASK_TEMP" || -L "$TASK_TEMP" ||
        ! -f "$TASK_TEMP/.owner" || -L "$TASK_TEMP/.owner" || "$(<"$TASK_TEMP/.owner")" != "$BENCH_OWNER" ]]; then
    printf 'Não foi possível confirmar o dono de %s\n' "$TASK_TEMP" >&2
    return 1
  fi
  rm -f -- "$TASK_TEMP/$BENCH_KIND-benchmark" "$TASK_TEMP/PTBRTextNormalizerReference.swift"
  rm -- "$TASK_TEMP/.owner"
  rmdir -- "$TASK_TEMP"
}
