#!/bin/bash

if [ -z "$WORK_MACHINE" ] && [ ! -e "$HOME/.gitconfig-work" ]; then
    read -r -p "Is this a work machine? If yes, the install creates ~/.gitconfig-work (yN): " answer
    case "$answer" in
        [yY]*) export WORK_MACHINE=1 ;;
    esac
fi

if [ ! -f ./bin/task ]; then
    echo "Installing Taskfile"
    ./install-taskfile.sh
fi

export PATH="${PATH}:$(pwd)/bin"

task up
