_api2_completions() {
  local cur prev words cword
  _init_completion || return

  local commands="promote export import rollback rollback_to track_change env_status sync_database create_version raw help"
  local global_flags="--base-url --auth-header --timeout --help -h"

  if [[ $cword -eq 1 ]]; then
    COMPREPLY=( $(compgen -W "$commands $global_flags" -- "$cur") )
    return
  fi

  local cmd="${words[1]}"

  case "$prev" in
    --base-url|--auth-header|--timeout|--payload|--payload-file|--data-file|--details-file)
      COMPREPLY=()
      return
      ;;
    --from-env|--to-env|--env|--left-env|--right-env)
      COMPREPLY=( $(compgen -W "staging production" -- "$cur") )
      return
      ;;
    --version|--from-version|--to-version)
      COMPREPLY=( $(compgen -W "v1 v2 v3" -- "$cur") )
      return
      ;;
    --copy-data|--dry-run|--include-globals)
      COMPREPLY=( $(compgen -W "true false" -- "$cur") )
      return
      ;;
  esac

  case "$cmd" in
    promote)
      COMPREPLY=( $(compgen -W "--from-env --to-env --version --remote-node --source-db-url --payload --payload-file $global_flags" -- "$cur") )
      ;;
    export)
      COMPREPLY=( $(compgen -W "--table --env --version --payload --payload-file $global_flags" -- "$cur") )
      ;;
    import)
      COMPREPLY=( $(compgen -W "--table --env --version --data --data-file --payload --payload-file $global_flags" -- "$cur") )
      ;;
    rollback)
      COMPREPLY=( $(compgen -W "--table --env --version --payload --payload-file $global_flags" -- "$cur") )
      ;;
    rollback_to)
      COMPREPLY=( $(compgen -W "--table --env --version --selector --payload --payload-file $global_flags" -- "$cur") )
      ;;
    track_change)
      COMPREPLY=( $(compgen -W "--table --env --version --change-type --source --details --details-file --payload --payload-file $global_flags" -- "$cur") )
      ;;
    env_status)
      COMPREPLY=( $(compgen -W "--left-env --right-env --version --payload --payload-file $global_flags" -- "$cur") )
      ;;
    sync_database)
      COMPREPLY=( $(compgen -W "--source-db-url --dest-db-url --mode --include-globals --dry-run --payload --payload-file $global_flags" -- "$cur") )
      ;;
    create_version)
      COMPREPLY=( $(compgen -W "--env --from-version --to-version --copy-data --if-exists --schema --payload --payload-file $global_flags" -- "$cur") )
      ;;
    raw)
      if [[ $cword -eq 2 ]]; then
        COMPREPLY=( $(compgen -W "promote export import rollback rollback_to track_change env_status sync_database create_version" -- "$cur") )
      else
        COMPREPLY=( $(compgen -W "--payload --payload-file $global_flags" -- "$cur") )
      fi
      ;;
    *)
      COMPREPLY=( $(compgen -W "$commands $global_flags" -- "$cur") )
      ;;
  esac
}

complete -F _api2_completions api2
complete -F _api2_completions ./scripts/api2
