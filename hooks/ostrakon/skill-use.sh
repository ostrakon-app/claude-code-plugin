#!/usr/bin/env bash
# Ostrakon: track skill invocations
# Feed the Skill tool input to ostrakon

cat | "$(dirname "$0")/../ostrakon.sh" "cc-skill-use"
