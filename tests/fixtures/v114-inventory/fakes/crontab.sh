cat <<'EOF'
MAILTO=nobody
TOKEN=CNRY_CRON_98h
*/5 * * * * CNRY_INL=1 @HOME@/.claude/hooks/watch-tests.sh --key CNRY_KEY_99i >/dev/null
0 3 * * * sh @HOME@/.claude/hooks/backup.sh
EOF
