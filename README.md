# Node Check

This Bash script alerts when a Kubernetes node is not Ready. If the node stays down **and its power is confirmed off**, it
adds the `node.kubernetes.io/out-of-service` taint, so Kubernetes deletes the node's pods and detaches its volumes. Without
that, pods with Ceph RWO volumes stay stuck, see
[Rook: Ceph CSI common issues](https://rook.io/docs/rook/v1.9/Troubleshooting/ceph-csi-common-issues/#rbd-commands).

Why the power check: a node can be NotReady because of a network or kubelet fault while it is still running and writing.
Tainting it then lets its volumes attach elsewhere, which can corrupt data. When the power state is on or unknown, the script
only alerts.

This script was modeled from https://github.com/reefland

## Behavior

| Situation | What happens |
|---|---|
| Node cordoned but Ready | Nothing |
| Node not Ready | Alert, repeated every `node_state_retry_min` minutes |
| Down longer than `node_state_failed_threshold`, power off (seen twice) | Taint and alert |
| Down longer than that, power on or unknown | Alert only |
| Node Ready again | Taint removed, retried on every run until it works |
| Taint was added by hand | Left alone, with an alert |
| API doesn't answer `api_failed_threshold` times in a row | Alert, no node is touched |

## Prerequisites

* `kubectl` with a kubeconfig that may list, get and patch nodes
* `curl`

## Configuration

The default location is `$HOME/.config/node-check/node-check.conf`; use `--config` for another file. See
[examples/node-check.conf](examples/node-check.conf). It can hold secrets, so `chmod 600` it.

The file is sourced by the script, so these functions can be replaced in it: `__send_notification()`,
`__node_power_state()` (prints `on`, `off` or `unknown`; the default asks Intel AMT), `__node_failed_payload()` and
`__node_recover_payload()` (must return non-zero on failure).

### Intel AMT

* Put `amt_password` in **single quotes**: in double quotes bash changes a password that contains `$`.
* `--power <node>` prints the reason when the state is `unknown`.
* To pin the key of a self-signed certificate, get its hash and compare it with what you expect:

  ```shell
  openssl s_client -legacy_server_connect -connect <amt-address>:16993 </dev/null 2>/dev/null |
    openssl x509 -pubkey -noout | openssl pkey -pubin -outform der | openssl dgst -sha256 -binary | base64
  ```

### Upgrading from 0.20

* **Without AMT settings (or your own `__node_power_state()`) nodes are no longer tainted**, only alerted on.
* If your config file contains its own copy of a payload function, that copy still replaces the new one: compare them.
* `host_state_*` settings from the old example never worked; use `node_state_*`.

## Installation

```shell
sudo install node-check.sh /usr/local/bin
```

Run `node-check.sh --all` every minute from a systemd timer or cron. Run it in **one place only** per cluster.

Check the setup first; none of these changes anything in the cluster:

```shell
node-check.sh --list
node-check.sh --power <node>
node-check.sh --dry-run --all
```

## Tests

```shell
tests/run.sh
```

Uses a fake `kubectl` and `curl`: no cluster is touched and nothing is sent.
