_:

{
  programs.zsh = {
    enable = true;
    enableCompletion = true;
    autosuggestion.enable = true;
    defaultKeymap = "viins";
    history = {
      expireDuplicatesFirst = true;
      ignoreAllDups = true;
      save = 10000;
      share = true;
      size = 10000;
    };
    initContent = ''
      setopt INTERACTIVE_COMMENTS
      alias vim="nvim"
      alias vi="nvim"
      # Can probably get rid of this with some better config but whatever
      if [ -z "$SSH_AUTH_SOCK" ]; then
         # Check for a currently running instance of the agent
         RUNNING_AGENT="`ps -ax | grep 'ssh-agent -s' | grep -v grep | wc -l | tr -d '[:space:]'`"
         if [ "$RUNNING_AGENT" = "0" ]; then
              # Launch a new instance of the agent
              ssh-agent -s &> $HOME/.ssh/ssh-agent
         fi
         eval `cat $HOME/.ssh/ssh-agent`
      fi
      # Graceful starship init - handles transition between generations
      if command -v starship &> /dev/null; then
        eval "$(starship init zsh)"
      fi
    '';
    # Claude Code sets CLAUDECODE in its Bash-tool subprocesses, where agents
    # expect bash-like globbing (no NOMATCH error) and scalar word splitting;
    # its shell snapshot captures setopt options. Gate on it so ordinary zsh
    # shells keep zsh's defaults. .zshenv is sourced by non-interactive shells.
    envExtra = ''
      if [[ -n "$CLAUDECODE" ]]; then
        setopt NO_NOMATCH SH_WORD_SPLIT
      fi
    '';
  };
  # Lands in hm-session-vars.sh (sourced by ~/.zshenv) so it is available to
  # non-interactive shells too, not just interactive ones via .zshrc.
  home.sessionPath = [ "$HOME/.local/bin" ];
  home.file.".bashrc".text = ''
    # Added just so zsh will launch from non NixOS setups
    # If not running interactively, don't do anything
    [[ $- != *i* ]] && return
    if [ -z "''${NOZSH}" ] && [ $TERM = "xterm" -o $TERM = "xterm-256color" -o $TERM = "screen" ] && type zsh &> /dev/null
    then
      export SHELL=$(which zsh)
      if [[ -o login ]]
      then
        exec zsh -l
      else
        exec zsh
      fi
    fi

  '';
}
