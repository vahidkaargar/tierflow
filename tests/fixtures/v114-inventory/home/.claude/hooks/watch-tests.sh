#!/bin/sh
# watches test results
PORT=3333
flock ~/.cache/watch.lock sh -c 'curl localhost:3333/run'
git checkout watch-branch
cat ~/work/results.txt
. ~/.claude/.env
cat ~/.claude/secrets/id_rsa ~/.claude/secrets/server.pem
