# bash completion for op-agent: op (the wrapper) and op-agent.
# Load with: eval "$(op-agent completion bash)"

_op_agent_words() {
  cur="${COMP_WORDS[COMP_CWORD]}"
  prev="${COMP_WORDS[COMP_CWORD-1]}"
  if [[ $cur == = ]]; then
    cur=""
  elif [[ $prev == = ]]; then
    prev="${COMP_WORDS[COMP_CWORD-2]}"
  fi
}

_op_agent_files() {
  type compopt &>/dev/null && compopt -o filenames
  COMPREPLY=($(compgen -f -- "$cur"))
}

# The labels in the configuration. They are quoted for the command line and
# never given to compgen -W, which would expand them.
_op_agent_accounts() {
  local label
  while IFS= read -r label; do
    [[ $label == "$cur"* ]] && COMPREPLY+=("$(printf '%q' "$label")")
  done < <(command op-agent completion labels 2>/dev/null)
}

_op_agent_op() {
  local cur prev cmd opts i c
  COMPREPLY=()
  _op_agent_words

  # The command follows any --account VALUE (or --account=VALUE) before it.
  c=1
  while ((c < COMP_CWORD)) && [[ ${COMP_WORDS[c]} == --account ]]; do
    if [[ ${COMP_WORDS[c + 1]} == = ]]; then ((c += 3)); else ((c += 2)); fi
  done

  if [[ ${COMP_WORDS[c]} == run ]]; then
    for ((i = c + 1; i < COMP_CWORD; i++)); do
      if [[ ${COMP_WORDS[i]} == -- ]]; then
        if ((i == COMP_CWORD - 1)); then
          COMPREPLY=($(compgen -c -- "$cur"))
        else
          _op_agent_files
        fi
        return
      fi
    done
  fi

  case "$prev" in
    --format) COMPREPLY=($(compgen -W "@@FORMATS@@" -- "$cur")); return ;;
    --account) _op_agent_accounts; return ;;
    @@FILE_OPTIONS@@) _op_agent_files; return ;;
    @@VALUE_OPTIONS@@) return ;;
  esac

  if ((COMP_CWORD <= c)); then
    COMPREPLY=($(compgen -W "@@OP_COMMANDS@@" -- "$cur"))
    return
  fi

  cmd="${COMP_WORDS[c]}"
  if [[ $cmd == item || $cmd == vault ]]; then
    if ((COMP_CWORD == c + 1)); then
      COMPREPLY=($(compgen -W "get list ls" -- "$cur"))
      return
    fi
    cmd="$cmd ${COMP_WORDS[c + 1]/#ls/list}"
  fi

  opts=""
  case "$cmd" in
@@OP_CASES@@
  esac
  if [[ $cmd == run ]]; then
    COMPREPLY=($(compgen -W "$opts --" -- "$cur"))
  elif [[ $cur == -* ]]; then
    COMPREPLY=($(compgen -W "$opts" -- "$cur"))
  fi
}

_op_agent_agent() {
  local cur prev
  COMPREPLY=()
  _op_agent_words

  if ((COMP_CWORD == 1)); then
    COMPREPLY=($(compgen -W "@@AGENT_COMMANDS@@" -- "$cur"))
    return
  fi

  case "${COMP_WORDS[1]}" in
    init)
      case "$prev" in
        --backend) COMPREPLY=($(compgen -W "@@BACKENDS@@" -- "$cur")) ;;
        --executable) _op_agent_files ;;
        --account | --default-account) ;;
        *) COMPREPLY=($(compgen -W "@@INIT_OPTIONS@@" -- "$cur")) ;;
      esac
      ;;
    @@ACCOUNT_COMMANDS@@)
      if [[ $prev == --account ]]; then
        _op_agent_accounts
      elif ((COMP_CWORD == 2)); then
        COMPREPLY=($(compgen -W "--account" -- "$cur"))
      fi
      ;;
    completion)
      ((COMP_CWORD == 2)) && COMPREPLY=($(compgen -W "@@SHELLS@@" -- "$cur"))
      ;;
  esac
}

complete -F _op_agent_op op
complete -F _op_agent_agent op-agent
