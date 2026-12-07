if [[ -z "$ZEG" ]]; then
    if [[ "$ZEG_AUTO_ATTACH" == "true" ]]; then
        zeg attach -c
    else
        zeg
    fi

    if [[ "$ZEG_AUTO_EXIT" == "true" ]]; then
        exit
    fi
fi
