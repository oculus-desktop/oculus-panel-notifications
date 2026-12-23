#!/bin/bash
# Runs digest-test against a stand-in model service. usage: run-digest.sh DIGEST_TEST_BINARY ECHO_SERVICE
command -v python3 >/dev/null || exit 77
work=$(mktemp -d); trap 'kill $(jobs -p) 2>/dev/null; rm -rf $work' EXIT
export XDG_RUNTIME_DIR=$work; mkdir -p $work/oculus-models; chmod 700 $work
python3 "$2" $work/oculus-models/api.sock & sleep 0.5
"$1"
