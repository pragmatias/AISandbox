# Tests du module vscode (ajoutés à tests/smoke.sh par aisbx-doctor --smoke)
echo "== VS Code"
# Volume créé par une image sans ~/.vscode-server : root, et le serveur ne démarre pas
check "~/.vscode-server inscriptible"       can_write ~/.vscode-server
