#!/usr/bin/env bash
# Checks .githooks/pre-push in throwaway repos: what it blocks, and that it never shows the name.
# Usage: bash tests/private-push.sh
kit="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
fails=0
export AGENT_KIT_HOME="$tmp/home" GIT_CONFIG_GLOBAL="$tmp/gitconfig" GIT_CONFIG_SYSTEM=/dev/null CLIENT_NAMES="Acme-App, wile_e"
mkdir "$AGENT_KIT_HOME"
git config --global user.name t; git config --global user.email t@t; git config --global init.defaultBranch main
ok() { if eval "$2"; then echo "PASS  $1"; else echo "FAIL  $1"; echo "$out" | head -5; fails=$((fails + 1)); fi; }

git init -q --bare "$tmp/o.git"; git clone -q "$tmp/o.git" "$tmp/w" 2>/dev/null; cd "$tmp/w" || exit 1
cp -R "$kit/.githooks" .; echo "acme app was here before" > old.md; git add -A; git commit -qm start; git push -q origin HEAD:main
git config core.hooksPath .githooks; git fetch -q
start="$(git rev-parse HEAD)"
# try <what> <blocked|sent> <branch>: pushes HEAD, then goes back to the start
try() {
  out="$(git push origin "HEAD:refs/heads/$3" 2>&1)"; code=$?
  there="$(git ls-remote origin "refs/heads/$3")"
  if [ "$2" = sent ]; then ok "$1" '[ $code = 0 ] && [ -n "$there" ]'
  else ok "$1" '[ $code != 0 ] && [ -z "$there" ] && ! grep -v "HEAD\|refs/heads\|To \|error:" <<<"$out" | grep -qi "acme\|wile"'; fi
  git checkout -q --detach "$start"; git clean -qfd
}
c() { git add -A; git commit -qm "${1:-Change}"; }

echo fine > a.md; c; try "clean work is sent, although an old file has a name" sent clean
echo "For ACME APP" > a.md; c; try "a name in a file" blocked b1
echo fine > a.md; c "Fix acmeapp"; try "a name in a commit message" blocked b2
echo x > wile-e.md; c; try "a name in a file name" blocked b3
echo "acme-app" > a.md; c; echo fine > a.md; c; try "a name that a later commit removed" blocked b4
echo fine > a.md; c; try "a name in the branch name" blocked acme-app
echo "CL-1 Something private" > a.md; c; try "checklist text" blocked b5
echo x > checklist.md; c; try "a checklist file" blocked b6
echo "G-1 Something private" > a.md; c; try "general checklist text" blocked b10
echo x > general-checklist-private.md; c; try "the general checklist file" blocked b11
echo "wile e" >> old.md; c; try "one more line in a file that already had a name" blocked b7
unset CLIENT_NAMES
echo fine2 > a.md; c; try "no CLIENT_NAMES" blocked b8
echo 'CLIENT_NAMES="Acme-App"' > "$AGENT_KIT_HOME/secrets.env"
echo fine3 > a.md; c; try "names from secrets.env" sent clean2
echo "acme app" > a.md; c; try "a name listed in secrets.env" blocked b9
out="$(git push origin :clean2 2>&1)"; ok "deleting a branch" '[ $? = 0 ] && [ -z "$(git ls-remote origin refs/heads/clean2)" ]'

[ "$fails" = 0 ] && echo "All passed." || echo "$fails failed."
exit "$fails"
