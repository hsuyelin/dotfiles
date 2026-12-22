# h3r: Short alias for Herdr CLI.
h3r() {
    local _status

    HERDR_REATTACH_COMMAND="h3r" herdr "$@"
    _status=$?

    if (( _status == 0 )) && { (( $# == 0 )) || [[ "$1 $2" == "session attach" ]]; }; then
        printf '\033[2J\033[H'
    fi

    return $_status
}

# Refresh pane-local directories when a shell starts or changes directory.
_herdr_directory_context() {
    [[ "${HERDR_ENV:-}" == 1 && -n "${HERDR_PANE_ID:-}" ]] || return 0
    [[ "${_herdr_reported_directory:-}" != "$PWD" ]] || return 0
    local script="${XDG_CONFIG_HOME:-$HOME/.config}/herdr/plugins/local/directory-context/sync.mjs"
    if command node "$script" --current-cwd "$PWD"; then
        typeset -g _herdr_reported_directory="$PWD"
    fi
    return 0
}

autoload -Uz add-zsh-hook
add-zsh-hook chpwd _herdr_directory_context
add-zsh-hook precmd _herdr_directory_context

# hhelp: Herdr keymap reference.
# Usage: hhelp [list | show [--module <id>] [--lang zh]] [--help]
hhelp() {
    local _i18n="${XDG_CONFIG_HOME}/alias/i18n/herdr.json"
    case "$1" in
        list)      shift; _help_list "$_i18n" "$@" ;;
        --help|-h) _help_usage "hhelp" ;;
        show)      shift; _help_show "$_i18n" "$@" ;;
        *)         _help_show "$_i18n" "$@" ;;
    esac
}

# hremote: Manage local herdr-remote relay and Telegram bot.
hremote() {
    "${XDG_CONFIG_HOME}/herdr/remote/local/herdr-remote.sh" "$@"
}

alias hremote-install='hremote install'
alias hremote-uninstall='hremote uninstall'
alias hremote-resume='hremote resume'
alias hremote-pause='hremote pause'
alias hremote-stop='hremote stop'
alias hremote-status='hremote status'
