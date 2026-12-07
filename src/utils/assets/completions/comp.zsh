function zr () { zeg run --name "$*" -- zsh -ic "$*";}
function zrf () { zeg run --name "$*" --floating -- zsh -ic "$*";}
function zri () { zeg run --name "$*" --in-place -- zsh -ic "$*";}
function ze () { zeg edit "$*";}
function zef () { zeg edit --floating "$*";}
function zei () { zeg edit --in-place "$*";}
function zpipe () { 
  if [ -z "$1" ]; then
    zeg pipe;
  else 
    zeg pipe -p $1;
  fi
}
