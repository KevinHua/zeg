function __fish_complete_sessions
    zeg list-sessions --short --no-formatting 2>/dev/null
end
complete -c zeg -n "__fish_seen_subcommand_from attach" -f -a "(__fish_complete_sessions)" -d "Session"
complete -c zeg -n "__fish_seen_subcommand_from a" -f -a "(__fish_complete_sessions)" -d "Session"
complete -c zeg -n "__fish_seen_subcommand_from kill-session" -f -a "(__fish_complete_sessions)" -d "Session"
complete -c zeg -n "__fish_seen_subcommand_from k" -f -a "(__fish_complete_sessions)" -d "Session"
complete -c zeg -n "__fish_seen_subcommand_from setup" -l "generate-completion" -x -a "bash fish zsh" -d "Shell"
function zr
  command zeg run --name "$argv" -- fish -c "$argv"
end
function zrf
  command zeg run --name "$argv" --floating -- fish -c "$argv"
end
function zri
  command zeg run --name "$argv" --in-place -- fish -c "$argv"
end
function ze
  command zeg edit $argv
end
function zef
  command zeg edit --floating $argv
end
function zei
  command zeg edit --in-place $argv
end

# the zpipe alias and its completions
function __fish_complete_aliases
  zeg list-aliases 2>/dev/null
end
function zpipe
  if count $argv > /dev/null
    command zeg pipe -p $argv
  else
    command zeg pipe
  end
end
complete -c zpipe -f -a "(__fish_complete_aliases)" -d "Zpipes"
