#!/usr/bin/env bash
# Tests what applies the signed commits, in the container of `task test-ansible`,
# on a local repository with a small playbook, and with a local server in place of
# the dead man's switch. The keys are made here, and trusted by nothing else.
# Then the real playbook runs from that repository, through the installed service.
#
#   pull.sh held    without the age key, before and after a restart of the container
#   pull.sh key     once the age key is there, before another run of the playbook
#   pull.sh on      once the playbook ran with the age key and the token
#   pull.sh after   then once the container restarted
set -euo pipefail

mode="${1:-}"
if [[ "$mode" != held && "$mode" != key && "$mode" != on && "$mode" != after ]]; then
  echo "usage: pull.sh held|key|on|after" >&2
  exit 2
fi
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
trusted=/etc/ansible-pull
state=/var/lib/ansible-pull
# shellcheck source=ansible/test/expect.sh
source "$here/expect.sh"

# show <property> <unit>
show() { systemctl show --property "$1" --value "$2"; }

# never_started <unit>: not since the server started.
never_started() {
  diff <(echo loaded) <(show LoadState "$1") && diff <(echo inactive) <(show ActiveState "$1") &&
    diff <(echo 0) <(show InactiveExitTimestampMonotonic "$1")
}

# timer_runs: the path unit starts it, within 10 s.
timer_runs() {
  for _ in {1..100}; do
    if systemctl is-active ansible-pull.timer; then return; fi
    sleep 0.1
  done
  systemctl status ansible-pull.path ansible-pull.timer
  return 1
}

# hourly: two runs in a row are one hour apart, for the timer that systemd loaded.
hourly() {
  local calendar times
  calendar="$(show TimersCalendar ansible-pull.timer |
    sed -n 's/^{ OnCalendar=\(.*\) ; next_elapse=.*/\1/p')"
  TZ=UTC systemd-analyze calendar --iterations=2 "$calendar" | tee "$tmp/calendar"
  sed -n 's/^ *\(Next elapse\|Iteration #2\): //p' "$tmp/calendar" |
    date -u -f - +%s >"$tmp/times"
  mapfile -t times <"$tmp/times"
  diff <(echo 2) <(echo "${#times[@]}") && diff <(echo 3600) <(echo $((times[1] - times[0])))
}

case "$mode" in
  held)
    expect "without the age key: systemd waits for it" 0 systemctl is-active ansible-pull.path
    for unit in ansible-pull.{timer,service}; do
      expect "without the age key: $unit never started" 0 never_started "$unit"
    done
    expect "only root opens what the server trusts, and what it applied" 0 \
      diff <(printf 'root 700\nroot 700\n') <(stat --format '%U %a' "$trusted" "$state")
    ;;
  key)
    expect "the age key appears: the timer starts, without Ansible" 0 timer_runs
    expect "the timer starts the service" 0 \
      diff <(echo ansible-pull.service) <(show Unit ansible-pull.timer)
    expect "the timer starts it every hour" 0 hourly
    ;;
  after)
    expect "with the age key, after a restart of the server: the timer runs" 0 timer_runs
    ;;
esac
if [[ "$mode" != on ]]; then
  finish "ansible-pull $mode"
  exit
fi

# From here on, only this test starts a run. The path unit first: it would start
# the timer again.
systemctl stop ansible-pull.path
systemctl stop ansible-pull.{timer,service}

# What the playbook of each commit writes: one line for a run of it.
ran="$tmp/ran"
# One line for each install of the collections.
collections="$tmp/collections"
# The address that test-ansible.sh gives to the playbook, and so to the service.
origin=/srv/ansible-pull.git
source="$tmp/source"
keys="$tmp/keys"
# One line for each call of the dead man's switch.
calls="$tmp/calls"
secret=invented-secret-address

# new_key <name> [<option of gpg>...]: makes a key, and writes its public part and
# its fingerprint. A subkey signs, as with a key whose primary part is kept away.
new_key() {
  local name="$1" expiry=never
  shift
  if [[ "$name" == expired ]]; then expiry=1y; fi
  local make=(gpg --batch --quiet --pinentry-mode loopback --passphrase '' "$@")
  "${make[@]}" --quick-generate-key "$name <$name@example.com>" ed25519 cert "$expiry"
  gpg --list-keys --with-colons "$name@example.com" |
    awk -F: '$1 == "fpr" && !found { print $10; found = 1 }' >"$tmp/$name.fingerprint"
  "${make[@]}" --quick-add-key "$(cat "$tmp/$name.fingerprint")" ed25519 sign "$expiry"
  gpg --armor --export "$name@example.com" >"$tmp/$name.asc"
}

# commit <label> <key, or unsigned> <parent, or none> [<text of the hashes>]: makes
# a commit whose playbook writes its label, and keeps its hash in ${hash[<label>]}.
declare -A hash
commit() {
  local label="$1" hashes="${4:-first}"
  {
    printf '%s\n' '- hosts: server' '  gather_facts: false' '  tasks:' "    - shell: echo $label >>$ran"
    # The playbook of this one runs, then fails.
    if [[ "$label" == broken ]]; then echo '    - fail:'; fi
  } >"$source/ansible/site.yml"
  echo "$hashes" >"$source/ansible/requirements.sha256"
  commit_files "$1" "$2" "$3"
}

# commit_files <label> <key, or unsigned> <parent, or none>: the same, with the
# files that $source has.
commit_files() {
  local label="$1" key="$2" parent="$3" tree options=()
  git -C "$source" add --all
  tree="$(git -C "$source" write-tree)"
  if [[ "$parent" != none ]]; then options+=(-p "${hash[$parent]}"); fi
  if [[ "$key" != unsigned ]]; then options+=("-S$key@example.com"); fi
  hash[$label]="$(git -C "$source" -c gpg.program="$tmp/gpg-$key" \
    commit-tree "${options[@]}" -m "$label" "$tree")"
}

push() { git -C "$source" push --quiet --force "$origin" "${hash[$1]}:refs/heads/main"; }

# trust <name of the key>: as the first-boot script will do.
trust() {
  cp "$tmp/$1.asc" "$trusted/signing-key.asc"
  cp "$tmp/$1.fingerprint" "$trusted/signing-key.fingerprint"
}

# Its output is in $tmp/last, and the one of every run in $tmp/outputs.
pull() {
  PATH="$tmp/watch:$PATH" CURL_CA_BUNDLE="$tmp/server.crt" no_proxy=localhost \
    /usr/local/sbin/ansible-pull-signed "$origin" ansible/inventory/example.yml 2>&1 |
    tee "$tmp/last" | tee -a "$tmp/outputs"
}

# What a refusal leaves as it was: no object of the commit stays on the disk.
traces() {
  cat "$ran" "$collections" "$state"/{commit,started} 2>&1 || true
  find "$state" | sort
}

# refused <reason>: the run fails, says why, and applies nothing.
refused() {
  local got=0 before
  before="$(traces)"
  pull >"$tmp/pull" 2>&1 || got=$?
  cat "$tmp/pull"
  diff <(echo 1) <(echo "$got") && diff <(echo "$before") <(traces) &&
    grep "^refused: .*$1.*\. Nothing was applied\.$" "$tmp/pull"
}

# applied <label>...: these playbooks ran since the last call, and the last one is recorded.
applied() {
  local got=0
  diff <(printf '%s\n' "$@") "$ran" && diff <(echo "${hash[${!#}]}") "$state/commit" || got=1
  : >"$ran"
  return "$got"
}

# called <number>: the calls of the dead man's switch since the last time.
called() {
  local got=0
  diff <(echo "$1") <(wc -l <"$calls") || got=1
  : >"$calls"
  return "$got"
}

# applied_and_says <text>: the run works, records its commit, and says this.
applied_and_says() {
  echo "${hash[hashes]}" >"$state/commit"
  pull && applied fixed && grep -F "$1" "$tmp/last"
}

# The control: what is searched is not empty, and curl was watched.
address_hidden() {
  grep -q '^heartbeat: sent$' "$tmp/outputs" && grep -qx -- --config "$tmp/curl" || return 1
  ! grep -F "$secret" "$tmp/outputs" "$tmp/curl"
}

# service_runs: as the timer does. What it printed since this test began is in
# $tmp/journal.
service_runs() {
  local got=0
  systemctl start ansible-pull.service || got=$?
  journalctl --sync
  journalctl --unit ansible-pull.service --output cat \
    --since "@$(($(date +%s) - SECONDS))" | tee "$tmp/journal"
  return "$got"
}

# The recap of the real playbook.
without_change() {
  grep '^node .* ok=' "$tmp/journal" >"$tmp/recap" || return 1
  cat "$tmp/recap"
  ! grep -vE ' changed=0 .* failed=0 ' "$tmp/recap"
}

# The ones of the commit, in place of the stand-in of this test.
real_collections() {
  cmp "$here/../requirements.sha256" "$state/collections.sha256" &&
    test -d "$state/collections/ansible_collections/devsec/hardening"
}

installs() { diff <(echo "$1") <(wc -l <"$collections"); }

# pushed_meanwhile <label>: runs the script. This commit is pushed once the check is
# done, right before the real ansible-pull starts.
pushed_meanwhile() {
  cat >"$tmp/bin/ansible-pull" <<END
#!/usr/bin/env bash
set -e
git -C "$source" push --quiet --force "$origin" "${hash[$1]}:refs/heads/main"
exec /usr/bin/ansible-pull "\$@"
END
  chmod +x "$tmp/bin/ansible-pull"
  PATH="$tmp/bin:$PATH" pull && diff <(echo "${hash[$1]}") <(git -C "$origin" rev-parse main)
}

# killed: runs the script, which dies right before the real ansible-pull starts, as
# in a power cut while git writes: locks stay, and the objects are empty.
killed() {
  cat >"$tmp/bin/ansible-pull" <<'END'
#!/usr/bin/env bash
set -e
while (($# > 1)); do
  case "$1" in
    --url) repository="$2" ;;
    --directory) checkout="$2" ;;
  esac
  shift
done
touch "$repository/refs/heads/main.lock" "$checkout/.git/index.lock"
find "$repository/objects" "$checkout/.git/objects" -type f -exec truncate --size 0 {} +
kill -KILL "$PPID"
END
  chmod +x "$tmp/bin/ansible-pull"
  PATH="$tmp/bin:$PATH" pull
}

# whole_signature <name of the key> <status>: it signed while it was valid, and only
# this status of gpg is wrong.
whole_signature() {
  GNUPGHOME="$keys" git -C "$source" verify-commit --raw "${hash[$1]}" >"$tmp/raw" 2>&1 || true
  cat "$tmp/raw"
  grep -q "^\[GNUPG:\] $2 " "$tmp/raw" &&
    grep -q "^\[GNUPG:\] VALIDSIG .* $(cat "$tmp/$1.fingerprint")$" "$tmp/raw"
}

mkdir -m 0700 "$keys"
mkdir -p "$tmp/bin" "$tmp/watch" "$source"/{scripts,ansible/inventory}
touch "$ran" "$collections" "$calls"

# gpg-agent is there to sign only: the script has to work with the packages of the role.
apt-get install -y --no-install-recommends gpg-agent >"$tmp/out" 2>&1 || { cat "$tmp/out"; exit 1; }
(
  export GNUPGHOME="$keys"
  new_key maintainer
  new_key other
  new_key revoked
  new_key expired --faked-system-time 20240101T000000
) >"$tmp/out" 2>&1 || { cat "$tmp/out"; exit 1; }
for name in maintainer other revoked expired; do
  faked=
  if [[ "$name" == expired ]]; then faked='--faked-system-time 20240601T000000'; fi
  printf '#!/bin/sh\nexec gpg --homedir "%s" %s "$@"\n' "$keys" "$faked" >"$tmp/gpg-$name"
  chmod +x "$tmp/gpg-$name"
done
cat "$tmp"/{maintainer,other}.asc >"$tmp/both.asc"

export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
git init --quiet --bare --initial-branch=main "$origin"
git init --quiet --initial-branch=main "$source"
echo 'ansible/collections/' >"$source/.gitignore"
cp "$here/../../ansible.cfg" "$source/"
cat >"$source/ansible/inventory/example.yml" <<'YAML'
server:
  hosts:
    node:
      ansible_connection: local
YAML
# In place of the real one, which downloads them: it deletes the old ones too.
cat >"$source/scripts/collections.sh" <<END
cd "\$(dirname "\$0")/../ansible"
rm -rf collections
mkdir collections
echo "\$1" >>"$collections"
END

commit start maintainer none
commit good maintainer start
commit unsigned unsigned start
commit other other start
commit revoked revoked start
commit expired expired start
commit unrelated maintainer none
commit newer maintainer good
commit hashes maintainer newer second
commit late unsigned hashes second
commit broken maintainer hashes second
commit fixed maintainer broken second
# Each file is below the limit of a download, and all of them are above it.
mkdir "$source/big"
for part in {1..4}; do head -c 20M /dev/urandom >"$source/big/$part"; done
commit big unsigned start
rm -r "$source/big"

# The real playbook, last. Its inventory has what test-ansible.sh gives by hand.
rm -r "$source"/{ansible,scripts}
tar -c -C "$here/../.." --exclude=ansible/collections ansible.cfg ansible scripts |
  tar -x -C "$source"
cat >>"$source/ansible/inventory/example.yml" <<YAML
      molecule_yml: {driver: {name: docker}}
      cloudflared_releases: file:///srv/cloudflared
      ansible_pull_repository: $origin
YAML
commit_files real maintainer fixed

# Revoked once it signed, with the certificate that gpg made with the key. A colon
# in front of it keeps it from being used by mistake.
sed 's/^:-/-/' "$keys/openpgp-revocs.d/$(cat "$tmp/revoked.fingerprint").rev" |
  gpg --homedir "$keys" --batch --quiet --import
gpg --homedir "$keys" --armor --export revoked@example.com >"$tmp/revoked.asc"
apt-get purge -y gpg-agent >"$tmp/out" 2>&1 || { cat "$tmp/out"; exit 1; }

# The dead man's switch, over HTTPS and over HTTP. It answers what $tmp/answer says.
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 \
  -subj /CN=localhost -addext subjectAltName=DNS:localhost \
  -keyout "$tmp/server.key" -out "$tmp/server.crt" 2>"$tmp/out" || { cat "$tmp/out"; exit 1; }
cat >"$tmp/server.py" <<'PY'
import http.server, os, ssl, sys, threading

os.chdir(sys.argv[1])


class Switch(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        with open("calls", "a") as calls:
            calls.write(self.path + "\n")
        with open("answer") as answer:
            status = int(answer.read())
        self.send_response(status)
        if status == 302:
            self.send_header("Location", "/moved")
        self.send_header("Content-Length", "0")
        self.end_headers()

    def log_message(self, *args):
        pass


https, http_ = (http.server.ThreadingHTTPServer(("127.0.0.1", 0), Switch) for _ in range(2))
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain("server.crt", "server.key")
https.socket = context.wrap_socket(https.socket, server_side=True)
with open("ports.new", "w") as ports:
    print(https.server_port, http_.server_port, file=ports)
os.rename("ports.new", "ports")
threading.Thread(target=http_.serve_forever).start()
https.serve_forever()
PY
echo 200 >"$tmp/answer"
python3 -I "$tmp/server.py" "$tmp" &
server=$!
trap 'kill "$server" 2>/dev/null || true; rm -rf "$tmp"' EXIT
until [[ -e "$tmp/ports" ]]; do
  kill -0 "$server"
  sleep 0.1
done
read -r https_port http_port <"$tmp/ports"
# Notes what each curl is given, then starts the real one.
cat >"$tmp/watch/curl" <<END
#!/usr/bin/env bash
{ printf '%s\n' "\$@"; env; } >>"$tmp/curl"
exec /usr/bin/curl "\$@"
END
chmod +x "$tmp/watch/curl"
heartbeat="$trusted/heartbeat-url"
install -m 0600 /dev/null "$heartbeat"
echo "https://localhost:$https_port/$secret" >"$heartbeat"

push good
trust maintainer
expect "without a starting point: refused" 0 refused 'the last commit applied is missing'
echo "${hash[start]}" >"$state/commit"
rm "$trusted/signing-key.fingerprint"
expect "without a fingerprint: refused" 0 refused 'fingerprint of the signing key is missing'
tail -c 17 "$tmp/maintainer.fingerprint" >"$trusted/signing-key.fingerprint"
expect "a short key ID as the fingerprint: refused" 0 refused 'not 40 capital hex digits'
trust maintainer
rm "$trusted/signing-key.asc"
expect "without the signing key: refused" 0 refused 'the signing key is missing'
trust maintainer

push unsigned
expect "an unsigned commit: refused" 0 refused 'no valid signature'
push big
expect "a commit too big to download: refused" 0 refused 'main cannot be fetched'
push other
expect "a commit signed by another key: refused" 0 refused 'no valid signature'
cp "$tmp/both.asc" "$trusted/signing-key.asc"
expect "a commit signed by another key of the key file: refused" 0 refused 'no valid signature'
push expired
trust expired
expect "the commit of the expired key has its whole signature" 0 whole_signature expired EXPKEYSIG
expect "a commit signed by an expired key: refused" 0 refused 'no valid signature'
push revoked
trust revoked
expect "the commit of the revoked key has its whole signature" 0 whole_signature revoked REVKEYSIG
expect "a commit signed by a revoked key: refused" 0 refused 'no valid signature'
trust maintainer

push good
expect "a good commit: the run works" 0 pull
expect "a good commit: applied once, and recorded" 0 applied good
expect "a good commit: one heartbeat, and none for the refusals before it" 0 called 1
expect "a good commit: the collections are installed" 0 installs 1
expect "the same commit again: the run works" 0 pull
expect "the same commit again: applied again" 0 applied good
expect "the same commit again: one heartbeat" 0 called 1
expect "the same commit again: the collections are not installed again" 0 installs 1

push start
expect "an older signed commit forced onto main: refused" 0 refused 'does not descend from'
push unrelated
expect "a signed commit of a rewritten history: refused" 0 refused 'does not descend from'
expect "these refusals: no heartbeat" 0 called 0

push newer
expect "a signed push between the check and the run: the run works" 0 pushed_meanwhile hashes
expect "a signed push between the check and the run: only the checked commit is applied" 0 \
  applied newer
expect "a signed push between the check and the run: the next run works" 0 pull
expect "a signed push between the check and the run: the next run applies it" 0 applied hashes
expect "other hashes: the collections are installed once more" 0 installs 2
expect "an unsigned push between the check and the run: the run works" 0 pushed_meanwhile late
expect "an unsigned push between the check and the run: only the checked commit is applied" 0 \
  applied hashes
expect "an unsigned push between the check and the run: the next run is refused" 0 \
  refused 'no valid signature'

: >"$calls"
push broken
expect "a playbook that fails: the run fails" 2 pull
expect "a playbook that fails: it ran" 0 diff <(echo broken) "$ran"
expect "a playbook that fails: its commit is not recorded" 0 \
  diff <(echo "${hash[hashes]}") "$state/commit"
push hashes
expect "a playbook that fails, then the commit before it: refused" 0 refused 'does not descend from'
push newer
expect "a playbook that fails, then an older commit: refused" 0 refused 'does not descend from'
expect "a playbook that fails, and these refusals: no heartbeat" 0 called 0
: >"$ran"
push fixed
expect "a fix on top of it: the run works" 0 pull
expect "a fix on top of it: applied, and recorded" 0 applied fixed
expect "a fix on top of it: one heartbeat" 0 called 1

expect "a run is killed while git writes" 137 killed
expect "after a killed run: the next run works" 0 pull
expect "after a killed run: the next run applies the commit" 0 applied fixed
expect "after a killed run: one heartbeat" 0 called 1
expect "after a killed run: the collections are not installed again" 0 installs 2
expect "after a run: only the two commits and the collections stay" 0 \
  diff <(printf '%s\n' collections collections.sha256 commit started) <(ls "$state")
: >"$state/started"
expect "the last commit started is blank: refused" 0 refused 'started is not a full hash'
echo "${hash[fixed]}" >"$state/started"

echo 500 >"$tmp/answer"
expect "the heartbeat gets an error: the run works, and says so" 0 \
  applied_and_says 'heartbeat: the call failed, curl exit 22, HTTP status 500'
expect "the heartbeat gets an error: tried four times" 0 called 4
echo 302 >"$tmp/answer"
expect "the heartbeat gets a redirect: the run works, and says so" 0 \
  applied_and_says 'heartbeat: the call failed, curl exit 0, HTTP status 302'
expect "the heartbeat gets a redirect: not followed" 0 called 1
echo 200 >"$tmp/answer"
echo "http://localhost:$http_port/$secret" >"$heartbeat"
expect "a heartbeat without HTTPS: the run works, and says so" 0 \
  applied_and_says 'heartbeat: the call failed, curl exit 1'
expect "a heartbeat without HTTPS: no call" 0 called 0
echo ' ' >"$heartbeat"
expect "a blank address: the run works, and says so" 0 applied_and_says 'no heartbeat: '
rm "$heartbeat"
expect "no address: the run works, and says so" 0 applied_and_says 'no heartbeat: '
expect "no address, or a blank one: no call" 0 called 0
kill "$server"
wait "$server" || true
echo "https://localhost:$https_port/$secret" >"$heartbeat"
expect "the heartbeat gets no answer: the run works, and says so" 0 \
  applied_and_says 'heartbeat: the call failed, curl exit 7'
expect "the address is in no output, no command line and no environment" 0 address_hidden

# The service gets the proxy of this test, when there is one.
drop_in=/run/systemd/system/ansible-pull.service.d
mkdir -p "$drop_in"
{
  echo '[Service]'
  for name in {http,https,no}_proxy {HTTP,HTTPS,NO}_PROXY SSL_CERT_FILE; do
    # systemd reads %% as %.
    if [[ -n "${!name:-}" ]]; then echo "Environment=\"$name=${!name//%/%%}\""; fi
  done
} >"$drop_in/test.conf"
systemctl daemon-reload
rm "$heartbeat"
# As the playbook left it: a stopped one would be a change.
systemctl start ansible-pull.path
push real
before="$(show InvocationID cloudflared.service)"
expect "the real playbook, through the service: the run works" 0 service_runs
expect "the real playbook, through the service: it changes nothing" 0 without_change
expect "the real playbook, through the service: its commit is recorded" 0 \
  diff <(echo "${hash[real]}") "$state/commit"
expect "the real playbook, through the service: the pinned collections are installed" 0 \
  real_collections
expect "the real playbook, through the service: cloudflared is the same process" 0 \
  diff <(echo "$before") <(show InvocationID cloudflared.service)

# Without them, a later run is refused. No run starts while they go.
systemctl stop ansible-pull.path
systemctl stop ansible-pull.{timer,service}
rm "$trusted"/signing-key.{asc,fingerprint} "$state"/{commit,started}
rm -r "${state:?}"/{collections,collections.sha256} "$origin" "$drop_in"
systemctl daemon-reload
systemctl start ansible-pull.path

finish ansible-pull
