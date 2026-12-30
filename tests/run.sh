#!/bin/bash
# Runs node-check.sh against a fake kubectl and curl. Touches no cluster and sends nothing.
# Works in fresh temporary directories and leaves them for the system to clean up.
cd "$(dirname "$0")/.." || exit 1
# With BASH_ENV (cron uses it), a profile could reset PATH and bring the real kubectl and curl back.
unset BASH_ENV KUBECONFIG

bin=$(mktemp -d) || exit 1
cat > "$bin/kubectl" <<'K'
#!/bin/bash
echo "$*" >> "$T/kubectl.log"
case "$*" in
*"get nodes"*)
  [ -s "$T/api_down" ] && exit 1
  cat "$T/nodes"
  ;;
*taint*) [ ! -s "$T/taint_fails" ] ;;
esac
K
cat > "$bin/curl" <<'C'
#!/bin/bash
cat > "$T/curl_stdin"
case "$*" in
*pushover*)
  for a in "$@"; do
    case "$a" in message=*) echo "${a#message=}" >> "$T/sent" ;; esac
  done
  ;;
*transfer/Get*)
  echo "$OPENSSL_CONF" > "$T/openssl_conf"
  [ -s "$T/power" ] || exit 22
  echo "<g:PowerState>$(cat "$T/power")</g:PowerState>"
  ;;
*) exit 1 ;;
esac
C
chmod +x "$bin/kubectl" "$bin/curl"
for cmd in kubectl curl; do
  if [ "$(PATH="$bin:$PATH" bash -c "command -v $cmd")" != "$bin/$cmd" ]; then
    echo "the fake $cmd is not the one that would run: stopping"
    exit 1
  fi
done

fails=0
# A new fake home and cluster for each case.
new_case() {
  T=$(mktemp -d) || exit 1
  S="$T/.config/node-check"
  mkdir -p "$S/dry-run"
  touch "$T/sent" "$T/kubectl.log" "$T/power" "$T/api_down" "$T/taint_fails"
  cat > "$S/node-check.conf" <<'C'
pushover_token="t"
pushover_userkey="u"
power_recheck_seconds=0
amt_hosts="n1=192.0.2.1 n2=192.0.2.2"
amt_password="p"
C
}
# shellcheck disable=SC2059
nodes() { printf "$1" > "$T/nodes"; }
run() { HOME="$T" T="$T" PATH="$bin:$PATH" bash ./node-check.sh "${@:---all}" > "$T/out" 2>&1; }
down_long() { echo $(($(date +%s) - 1200)) > "$S/n1.down"; }
sent() { grep -c . "$T/sent"; }
tainted() { grep -q 'taint nodes n1 .*NoExecute' "$T/kubectl.log"; }
untainted() { grep -q 'taint nodes n1 .*out-of-service-$' "$T/kubectl.log"; }
ok() {
  if eval "$2"; then
    echo "ok   $1"
  else
    echo "FAIL $1"
    fails=$((fails + 1))
    sed 's/^/     /' "$T/out"
  fi
}
oos="node.kubernetes.io/out-of-service,node.kubernetes.io/out-of-service,"

new_case; nodes 'n1\tTrue\t\nn2\tTrue\t\n'; run
ok "healthy: nothing happens" '[ "$(sent)" -eq 0 ] && ! grep -q "taint nodes" "$T/kubectl.log"'

new_case; nodes 'n1\tTrue\tnode.kubernetes.io/unschedulable,\n'; run
ok "cordoned but Ready: no alert, no state" '[ "$(sent)" -eq 0 ] && [ ! -s "$S/n1.down" ]'

new_case; nodes 'n1\tUnknown\t\n'; echo 8 > "$T/power"; run; run
ok "just down: one alert, no taint" '[ "$(sent)" -eq 1 ] && ! tainted'

new_case; nodes 'n1\tUnknown\t\n'; echo 8 > "$T/power"; down_long; run
ok "past threshold, off: tainted" 'tainted && [ -s "$S/n1.fenced" ]'

new_case; nodes 'n1\tUnknown\t\n'; echo 2 > "$T/power"; down_long; run
ok "past threshold, still on: alert only" '! tainted && grep -q "NOT confirmed" "$T/sent"'

new_case; nodes 'n1\tUnknown\t\n'; down_long; run
ok "past threshold, AMT silent: alert only" '! tainted && grep -q "NOT confirmed" "$T/sent"'

new_case; nodes 'n1\tFalse\t\n'; echo 4 > "$T/power"; down_long; run
ok "past threshold, asleep: alert only" '! tainted && grep -q "NOT confirmed" "$T/sent"'

new_case; nodes "n1\tUnknown\t$oos\n"; echo 8 > "$T/power"; down_long; run
ok "already tainted: not tainted again" '! tainted'

new_case; nodes "n1\tTrue\t$oos\n"; down_long; echo 1 > "$S/n1.fenced"; run
ok "back: untainted, state cleared" 'untainted && [ ! -s "$S/n1.down" ] && [ ! -s "$S/n1.fenced" ]'

new_case; nodes "n1\tTrue\t$oos\n"; down_long; echo 1 > "$S/n1.fenced"; echo 1 > "$T/taint_fails"; run
ok "untaint fails: state kept" '[ -s "$S/n1.fenced" ] && [ -s "$S/n1.down" ]'
: > "$T/taint_fails"; : > "$T/kubectl.log"; run
ok "untaint retried on the next run" 'untainted && [ ! -s "$S/n1.fenced" ]'

new_case; nodes "n1\tTrue\t$oos\n"; down_long; run
ok "taint added by hand: left alone" '! untainted && grep -q "by hand" "$T/sent"'

new_case; nodes ''; echo 1 > "$T/api_down"; run; run
ok "API down twice: no alert yet" '[ "$(sent)" -eq 0 ]'
run; run
ok "API down: one alert from the 3rd run, no taint" '[ "$(sent)" -eq 1 ] && ! grep -q "taint nodes" "$T/kubectl.log"'
: > "$T/api_down"; nodes 'n1\tTrue\t\n'; run
ok "API back: alert, count cleared" 'grep -q "answers again" "$T/sent" && [ ! -s "$S/api.failures" ]'

new_case; nodes 'n1\tUnknown\t\n'; echo 8 > "$T/power"; run
echo $(($(date +%s) - 1200)) > "$S/n1.down"; nodes 'n1\tTrue\t\n'; run
nodes 'n1\tUnknown\t\n'; run
ok "second outage soon after the first: alerts again" '[ "$(sent)" -eq 3 ] && ! tainted'

new_case; nodes 'n1\tUnknown\t\n'; echo 8 > "$T/power"; echo 1 > "$S/dry-run/n1.down"; run --dry-run --all
ok "dry run: no taint, nothing sent, real state untouched" \
  '! tainted && [ "$(sent)" -eq 0 ] && [ ! -s "$S/n1.down" ] && grep -q "DRY RUN: add taint" "$T/out"'

new_case; echo 2 > "$T/power"; cat >> "$S/node-check.conf" <<'C'
amt_password='a$b"c\d'
amt_openssl_conf="/x/amt.cnf"
C
run --power n1
ok "--power: on, password quoted for curl, own OpenSSL config" \
  'grep -qx on "$T/out" && grep -qxF "user = \"admin:a\$b\\\"c\\\\d\"" "$T/curl_stdin" && grep -qx /x/amt.cnf "$T/openssl_conf"'

new_case; run --power n1
ok "--power: unknown gives the reason" 'grep -qx unknown "$T/out" && grep -q "request to AMT" "$T/out"'

echo
if [ "$fails" -eq 0 ]; then echo "all passed"; else echo "$fails failed"; exit 1; fi
