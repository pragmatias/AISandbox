# Tests du module portctl (ajoutés à tests/smoke.sh par aisbx-doctor --smoke)
echo "== Portctl"
if [ -d ~/.config/portctl/local-tools ]; then
  deny  "portctl/local-tools en ro"         try_create ~/.config/portctl/local-tools/.aisbx-smoke-test
fi
tool_present portctl
