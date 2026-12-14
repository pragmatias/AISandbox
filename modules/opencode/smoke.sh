# Tests du module opencode (ajoutés à tests/smoke.sh par aisbx-doctor --smoke)
echo "== OpenCode"
deny  "~/.config/opencode en ro"            try_create ~/.config/opencode/.aisbx-smoke-test
check "~/.local/share/opencode en rw"       can_write ~/.local/share/opencode
tool_present opencode
