#!/usr/bin/env bash
# Ostrakon: track task completion. ostrakon.sh forwards cc-task-complete only when the
# TaskUpdate sets status to "completed"; other status changes are dropped there.

cat | "$(dirname "$0")/../ostrakon.sh" "cc-task-complete"
