case "$*" in
  *list-timers*) echo '[{"unit":"backup.timer","activates":"backup.service","next":1}]' ;;
  *cat*) cat <<'EOF'
[Timer]
OnCalendar=daily
[Service]
ExecStart=/usr/bin/sh @HOME@/.claude/hooks/backup.sh
Environment="DB_PASSWORD=CNRY_SYSD_96f"
EOF
  ;;
esac
