#!/bin/bash
# Builds the release ZIP the LoxBerry Plugin Manager expects:
#   stats4loxvarfix.zip -> stats4loxvarfix/ (plugin.cfg, bin, cron, uninstall)
#
# Also prints the release.cfg that points at it. Typical flow:
#   ./build.sh            creates the zip in the current directory
#   gh release create     ... or upload by hand on GitHub
#
# The top-level folder name MUST match plugin.cfg FOLDER - the download
# of a GitHub release source archive would carry the repo name instead,
# which names the plugin folder after install and breaks the config path.
set -euo pipefail
cd "$(dirname "$0")"

FOLDER=$(awk -F= '$1=="FOLDER"{print $2}' plugin.cfg)
OUT="$FOLDER.zip"

rm -f "$OUT"
zip -r "$OUT" \
	plugin.cfg README.md LICENSE \
	bin cron uninstall postroot.sh icons \
	-x '*.DS_Store' \
	|| { echo "zip failed - is zip installed?"; exit 1; }

echo
echo "Created $OUT. Upload this as a release asset."
echo
echo "release.cfg, with your GitHub account and tag filled in:"
cat <<EOF
[PLUGIN]
NAME=stats4loxvarfix
VERSION=0.1.0
URL=https://github.com/aaschmid/LoxBerry-Plugin-Stats4Lox-VarFix/releases/latest/download/$OUT
EOF
