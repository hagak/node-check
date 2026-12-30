#!/bin/bash
# NAME: node-check.sh
#
# DESCRIPTION:
# Checks the Ready condition of every node in a Kubernetes cluster and alerts when one is down. A node that stays down
# is fenced with the node.kubernetes.io/out-of-service taint, but ONLY after its power is confirmed off: that taint lets
# its volumes attach to another node, which can corrupt data if the node is in fact still running.
#

AUTHOR="Jeffrey Gordon"
RELDATE="12/30/2026"
VERSION="0.31"
##############################################################################

taint_key="node.kubernetes.io/out-of-service"
taint_value="nodeshutdown"

### [ Routines ] #############################################################

# ---[ Usage Statement ]------------------------------------------------------
__usage() {
  echo "
  ${0##*/} | Version: ${VERSION} | ${RELDATE} | ${AUTHOR}

  Check nodes Ready status in k8s.
  ----------------------------------------------------------------------------

  Alerts when a node is not Ready. After node_state_failed_threshold minutes
  the node is tainted out-of-service, if its power is confirmed off.

  -c, --config      : Full path and name of configuration file.
  -n, --dry-run     : Print taints and notifications instead of doing them.
  -a, --all         : Process all nodes.
  -p, --power       : Show the power state of a single node (on, off, unknown).
  -r, --recover     : Remove the out-of-service taint from a single node.
  -l, --list        : List nodes and their state.
  -h, --help        : This usage statement.
  -v, --version     : Return script version.

  ${0##*/} [-c <path/name.config>] [-n] [-a | -l | -p <node> | -r <node>]

  Default configuration file: ${configfile}
  "
}

# ---[ Error Handler ]--------------------------------------------------------
# Write error messages to STDERR.

__error_message() {
  echo "[$(date "$timestamp_format")]: $*" >&2
}

# ---[ How to handle notifications ]------------------------------------------
# This is a user defined area of how to handle notifications in the script.
# You can copy & paste this into your configuration file and change it there.

__send_notification() {
  local message="$1"
  [[ -z "$message" ]] && return 0

  if [[ "$dry_run" == "true" ]]; then
    echo "-- DRY RUN notification: ${message}"
    return 0
  fi

  if [[ -n "$webhook" && "$webhook" != "not_defined" ]]; then
    if curl -sf --max-time 20 -X POST -H 'Content-type: application/json' --data '{"text":"'"$message"'"}' "$webhook" > /dev/null; then
      echo "-- -- Notification sent (${message})"
    else
      __error_message "error: webhook notification failed (${message})"
    fi
  fi

  if [[ -n "$pushover_token" ]]; then
    __send_pushover "$message"
  fi
}

# The credentials go to curl on stdin, so they don't show up in the process list.
__send_pushover() {
  local message="$1"
  if printf 'form-string = "token=%s"\nform-string = "user=%s"\n' "$pushover_token" "$pushover_userkey" |
    curl -sf --max-time 20 -K - --form-string "message=$message" https://api.pushover.net/1/messages.json > /dev/null; then
    echo "-- -- Pushover sent (${message})"
  else
    __error_message "error: Pushover notification failed (${message})"
  fi
}

# ---[ kubectl wrapper ]------------------------------------------------------
__kubectl() {
  kubectl --context "$context" --request-timeout=15s "$@"
}

# ---[ Node list ]------------------------------------------------------------
# One line per node: name, Ready condition (True, False, Unknown), taint keys.
# The condition is used, not the STATUS column of `kubectl get nodes`: that shows a cordoned, healthy node as
# "Ready,SchedulingDisabled".

__get_nodes() {
  __kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.conditions[?(@.type=="Ready")].status}{"\t"}{range .spec.taints[*]}{.key}{","}{end}{"\n"}{end}'
}

# ---[ Power state of a node ]------------------------------------------------
# Prints on, off or unknown. Only "off" allows fencing, so print unknown for anything uncertain (no answer, login
# failed, asleep). Copy it into your configuration file and change it there for IPMI or anything else.
#
# This version asks Intel AMT over WS-Management. Needs amt_hosts, amt_user and amt_password in the configuration.

__node_power_state() {
  local node="$1" host="" entry reply state
  for entry in $amt_hosts; do
    [[ "${entry%%=*}" == "$node" ]] && host="${entry#*=}"
  done
  if [[ -z "$host" || -z "$amt_password" ]]; then
    __error_message "power state of $node: no amt_hosts entry or no amt_password in the configuration"
    echo "unknown"
    return 0
  fi

  if ! reply=$(__amt_get_power "$host"); then
    __error_message "power state of $node: request to AMT at $host failed (401 = login refused)"
    echo "unknown"
    return 0
  fi
  state=$(echo "$reply" | tr -d '\r\n' | sed -n 's/.*<[A-Za-z0-9]*:PowerState>\([0-9]*\)<.*/\1/p')

  # CIM PowerState: 2 = on, 6 = off (hard), 8 = off (soft). The rest is sleep, hibernate or a transition.
  case "$state" in
  2) echo "on" ;;
  6 | 8) echo "off" ;;
  *)
    __error_message "power state of $node: AMT reports '${state:-nothing}', which is neither on nor off"
    echo "unknown"
    ;;
  esac
}

# The login goes to curl on stdin, so it doesn't show up in the process list. In a curl config, \ and " are escaped.
# OperationTimeout: AMT 16 answers "timed out" at once when it is 15 seconds; 60 works.
__amt_get_power() {
  local host="$1" login="${amt_user}:${amt_password}"
  local ns="http://schemas.xmlsoap.org/ws/2004"
  login=$(printf '%s' "$login" | sed 's/[\\"]/\\&/g')
  (
    [[ -n "$amt_openssl_conf" ]] && export OPENSSL_CONF="$amt_openssl_conf"
    # amt_curl_options is split into words on purpose.
    # shellcheck disable=SC2086
    printf 'user = "%s"\n' "$login" |
      curl -sSf --max-time 20 -K - --digest $amt_curl_options \
        -H 'Content-Type: application/soap+xml;charset=UTF-8' \
        --data "<?xml version=\"1.0\" encoding=\"utf-8\"?><Envelope xmlns=\"http://www.w3.org/2003/05/soap-envelope\" xmlns:a=\"${ns}/08/addressing\" xmlns:w=\"http://schemas.dmtf.org/wbem/wsman/1/wsman.xsd\"><Header><a:Action>${ns}/09/transfer/Get</a:Action><a:To>/wsman</a:To><w:ResourceURI>http://schemas.dmtf.org/wbem/wscim/1/cim-schema/2/CIM_AssociatedPowerManagementService</w:ResourceURI><a:MessageID>1</a:MessageID><a:ReplyTo><a:Address>${ns}/08/addressing/role/anonymous</a:Address></a:ReplyTo><w:OperationTimeout>PT60S</w:OperationTimeout></Header><Body></Body></Envelope>" \
        "${amt_scheme}://${host}:${amt_port}/wsman"
  )
}

# Off must be seen twice, so a node that is just power cycling isn't fenced.
__confirmed_off() {
  local node="$1"
  [[ "$(__node_power_state "$node")" == "off" ]] || return 1
  sleep "$power_recheck_seconds"
  [[ "$(__node_power_state "$node")" == "off" ]]
}

# ---[ What to do when node recovers ]----------------------------------------
# This is user defined area of what to do when a node is recovered. It must return non-zero if it failed; it is then
# tried again on the next run.

__node_recover_payload() {
  local node="$1"
  echo "-- Attempting untaint of node: $node"
  if [[ "$dry_run" == "true" ]]; then
    echo "-- DRY RUN: remove taint ${taint_key} from $node"
    return 0
  fi
  # Without an effect this removes both the NoExecute and the NoSchedule taint.
  __kubectl taint nodes "$node" "${taint_key}-"
}

# ---[ What to do when node unavailable or failed ]---------------------------
# This is user defined area of what to do if a node stays down. It is only called when the power is confirmed off.
# Kubernetes then deletes the pods and detaches the volumes by itself. It must return non-zero if it failed.

__node_failed_payload() {
  local node="$1"
  echo "-- Attempting fence of node: $node"
  if [[ "$dry_run" == "true" ]]; then
    echo "-- DRY RUN: add taint ${taint_key} to $node"
    return 0
  fi
  __kubectl taint nodes "$node" "${taint_key}=${taint_value}:NoExecute" "${taint_key}=${taint_value}:NoSchedule" --overwrite=true
}

# ---[ State files ]----------------------------------------------------------
# <node>.down     epoch seconds since when the node is down
# <node>.fenced   this script tainted the node, so this script may remove the taint
# <name>.alerted  its age limits how often the same alert is sent
# An empty file means the same as no file: state is cleared by emptying files, this script never deletes anything.

__set_state() {
  date +%s > "${statedir}/$1"
}

__clear_state() {
  local name
  for name in "$@"; do
    if [[ -s "${statedir}/${name}" ]]; then
      : > "${statedir}/${name}"
    fi
  done
}

# Succeeds when an alert is due, and records that it was sent.
__alert_due() {
  local file="${statedir}/$1.alerted"
  if [[ -s "$file" && -z "$(find "$file" -mmin "+${node_state_retry_min}")" ]]; then
    return 1
  fi
  __set_state "$1.alerted"
}

__down_seconds() {
  echo $(($(date +%s) - $(cat "${statedir}/$1.down")))
}

# ---[ The API doesn't answer ]-----------------------------------------------
# Without a node list nothing is known about the nodes: alert, never fence.

__api_failed() {
  local count=0
  [[ -s "${statedir}/api.failures" ]] && count=$(cat "${statedir}/api.failures")
  count=$((count + 1))
  echo "$count" > "${statedir}/api.failures"
  __error_message "error: no node list from cluster $context (failed runs: $count)"
  if [[ "$count" -ge "$api_failed_threshold" ]] && __alert_due "api"; then
    __send_notification "ERROR: cannot get nodes of cluster $context, API down? Nodes are not being checked."
  fi
}

__api_ok() {
  __clear_state "api.failures"
  if [[ -s "${statedir}/api.alerted" ]]; then
    __clear_state "api.alerted"
    __send_notification "API of cluster $context answers again."
  fi
}

# ---[ A single node ]--------------------------------------------------------

__node_is_down() {
  local node="$1" taints="$2" down_seconds
  [[ -s "${statedir}/${node}.down" ]] || __set_state "${node}.down"
  down_seconds=$(__down_seconds "$node")

  if __alert_due "$node"; then
    __send_notification "ERROR: $node is not Ready (down for $((down_seconds / 60)) min)."
  fi

  # Already fenced, by this script or by hand.
  if [[ ",$taints" == *",${taint_key},"* ]]; then
    echo "-- Node $node is down and already tainted"
    return 0
  fi

  if [[ "$down_seconds" -le $((node_state_failed_threshold * 60)) ]]; then
    echo "-- Node $node down for ${down_seconds}s, threshold is ${node_state_failed_threshold} min"
    return 0
  fi

  if ! __confirmed_off "$node"; then
    echo "-- Node $node reached the threshold, but its power is not confirmed off: not fencing"
    if __alert_due "${node}.nofence"; then
      __send_notification "$node is down but NOT confirmed powered off, so it was not fenced. Check it; if it is off, taint it by hand."
    fi
    return 0
  fi

  if __node_failed_payload "$node"; then
    __set_state "${node}.fenced"
    __send_notification "$node is powered off: tainted out-of-service so its pods can move."
  elif __alert_due "${node}.fencefail"; then
    __send_notification "FAILED to taint $node."
  fi
}

__node_is_ready() {
  local node="$1" taints="$2"
  [[ -s "${statedir}/${node}.down" ]] || return 0

  if [[ ",$taints" == *",${taint_key},"* ]]; then
    if [[ -s "${statedir}/${node}.fenced" ]]; then
      if ! __node_recover_payload "$node"; then
        # Keep the state: the next run tries again.
        if __alert_due "${node}.untaintfail"; then
          __send_notification "FAILED to remove the out-of-service taint from $node, will retry."
        fi
        return 0
      fi
    else
      __send_notification "$node is back, but has an out-of-service taint this script did not add. Remove it by hand."
    fi
  fi

  __clear_state "${node}.down" "${node}.fenced" "${node}.alerted" "${node}.nofence.alerted" \
    "${node}.fencefail.alerted" "${node}.untaintfail.alerted"
  __send_notification "$node is now back on-line."
}

# ---[ Primary Monitoring Loop ]----------------------------------------------

__process_all_nodes() {
  local nodes node ready taints
  if ! nodes=$(__get_nodes) || [[ -z "$nodes" ]]; then
    __api_failed
    return 1
  fi
  __api_ok

  while IFS=$'\t' read -r node ready taints; do
    [[ -z "$node" ]] && continue
    if [[ "$ready" == "True" ]]; then
      __node_is_ready "$node" "$taints" < /dev/null
    else
      __node_is_down "$node" "$taints" < /dev/null
    fi
  done <<< "$nodes"
}

# --- [ List Nodes ]----------------------------------------------------------

__list_nodes() {
  local nodes node ready taints state
  nodes=$(__get_nodes) || return 1
  while IFS=$'\t' read -r node ready taints; do
    [[ -z "$node" ]] && continue
    state=""
    [[ -s "${statedir}/${node}.down" ]] && state=" [ down for $(($(__down_seconds "$node") / 60)) min ]"
    echo "${node} Ready=${ready} taints=${taints:-none}${state}"
  done <<< "$nodes"
}

# --- [ Load Configuration File ]---------------------------------------------
__load_config_file() {
  echo "-- ${0##*/} v${VERSION}: Loading configuration file: $configfile"
  if [[ -f "$configfile" ]]; then
    # shellcheck source=/dev/null
    source "$configfile"
  else
    __error_message "error: configuration file not found."
  fi
  if [[ -n "${host_state_retry_min:-}${host_state_failed_threshold:-}" ]]; then
    __error_message "warning: host_state_* settings are ignored, rename them to node_state_*"
  fi
}

# --- [ Define Constants / Default Values ]-----------------------------------
timestamp_format="+%Y-%m-%dT%H:%M:%S%z" # 2023-09-25T12:56:02-0400

# Default values, use the config file to override these!
configdir="$HOME/.config/node-check"
configfile="${configdir}/node-check.conf"
context="main"
node_state_retry_min="59"        # minutes between repeats of the same alert
node_state_failed_threshold="10" # minutes down before fencing is considered
api_failed_threshold="3"         # failed runs in a row before alerting
power_recheck_seconds="10"       # wait between the two power checks
webhook="not_defined"
pushover_token=""
pushover_userkey=""
amt_hosts=""                     # "node1=address1 node2=address2"
amt_user="admin"
amt_password=""
amt_scheme="https"               # http for AMT without TLS
amt_port="16993"                 # 16992 without TLS
amt_curl_options=""              # e.g. "--cacert /path/ca.pem", or -k with --pinnedpubkey
amt_openssl_conf=""              # OpenSSL config used for AMT only, see examples/amt-openssl.cnf

# --- [ Process Argument List ]-----------------------------------------------
dry_run="false"
action=""
target=""
while [ "$#" -gt 0 ]; do
  case "$1" in
  -a | --all) action="all" ;;
  -l | --list) action="list" ;;
  -n | --dry-run) dry_run="true" ;;
  -c | --config | -p | --power | -r | --recover)
    if [[ -z "${2:-}" ]]; then
      __error_message "error: option '$1' needs a value"
      exit 2
    fi
    case "$1" in
    -c | --config) configfile="$2" ;;
    -p | --power) action="power"; target="$2" ;;
    -r | --recover) action="recover"; target="$2" ;;
    esac
    shift
    ;;
  -h | --help)
    __usage
    exit 0
    ;;
  -v | --version)
    echo "$VERSION"
    exit 0
    ;;
  *)
    __error_message "Invalid option '$1'. Use --help to see the valid options"
    exit 2
    ;;
  esac
  shift
done

if [[ -z "$action" ]]; then
  __usage
  exit 1
fi

for util in kubectl curl; do
  command -v "$util" > /dev/null || { __error_message "error: the utility '$util' is required to be installed."; exit 1; }
done

__load_config_file

# A dry run keeps its own state, so it can't disturb the real one.
statedir="$configdir"
[[ "$dry_run" == "true" ]] && statedir="${configdir}/dry-run"
if ! mkdir -p "$statedir"; then
  __error_message "error: unable to create state directory: ${statedir}"
  exit 2
fi

case "$action" in
all) __process_all_nodes ;;
list) __list_nodes ;;
power) __node_power_state "$target" ;;
recover) __node_recover_payload "$target" ;;
esac
