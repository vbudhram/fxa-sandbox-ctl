#!/usr/bin/env bash
# Offline check for verify.sh's 123done row: it runs jest on the related tests, so a fix's new test counts.
#   bash skills/fxa-verify/123done.check.sh
set -u
fail=0
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
add() { dir="$2" cmd="$3"; }; pre="" r="oauth.js oauth.test.js" p=packages/123done
row="$(grep -A2 '^    packages/123done)' "$(dirname "$0")/verify.sh" | grep -m1 'add ')"
eval "${row% ;;}"
check "123done runs jest on the related tests, in the package" "packages/123done|npx jest --passWithNoTests --findRelatedTests oauth.js oauth.test.js" "$dir|$cmd"
exit "$fail"
