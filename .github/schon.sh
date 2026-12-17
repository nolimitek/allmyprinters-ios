#!/bin/sh
# Hat der Teil $1 für genau diesen Code schon bestanden? (Zweig ci-ok; verglichen wird alles außer .github, 17.12.2026)
C=$(git show origin/ci-ok:LAUF.txt 2>/dev/null | sed -n 's/^commit //p')
[ -n "$C" ] && git cat-file -e "origin/ci-ok:ok-$1" 2>/dev/null && git cat-file -e "$C^{commit}" 2>/dev/null && git diff --quiet "$C" HEAD -- . ':(exclude).github'
