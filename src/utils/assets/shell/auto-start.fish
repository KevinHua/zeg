# The following snippet is meant to be used like this in your fish config:
#
# if status is-interactive
#     # Configure auto-attach/exit to your likings (default is off).
#     # set ZEG_AUTO_ATTACH true
#     # set ZEG_AUTO_EXIT true
#     eval (zeg setup --generate-auto-start fish | string collect)
# end
if not set -q ZEG
    if test "$ZEG_AUTO_ATTACH" = "true"
        zeg attach -c
    else
        zeg
    end

    if test "$ZEG_AUTO_EXIT" = "true"
        kill $fish_pid
    end
end
