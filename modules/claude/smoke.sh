# Tests du module claude (ajoutés à tests/smoke.sh par aisbx-doctor --smoke)
echo "== Claude Code"
for f in settings.json statusline.sh; do   # absents d'une installation neuve de Claude Code
  if [ -e ~/.claude/"$f" ]; then
    deny  "~/.claude/$f en ro"              touch -c ~/.claude/"$f"
  else
    echo "  - ~/.claude/$f absent de l'hôte : test ignoré"
  fi
done
check "~/.claude éphémère (tmpfs)"          is_tmpfs "$HOME/.claude"
# … mais l'état de session de Claude Code doit rester inscriptible
for d in projects plans; do
  check "~/.claude/$d en rw"                can_write ~/.claude/"$d"
done
# Instances Claude de l'hôte : leurs sockets et registres ne doivent pas être montés
if [ -z "${AISBX_MASKED_DIRS:-}" ]; then
  echo "  - AISBX_MASKED_DIRS absent (lancez via aisbx-doctor --smoke) : tests ignorés"
else
  IFS=, read -r -a masked <<< "$AISBX_MASKED_DIRS"
  for d in "${masked[@]}"; do
    deny  "~/.claude/$d non partagé"        is_mounted "$HOME/.claude/$d"
  done
fi
if [ -n "$HTTPS_PROXY" ]; then
  check "api.anthropic.com autorisé"        curl -sS --max-time 15 -o /dev/null https://api.anthropic.com
fi
tool_present claude
