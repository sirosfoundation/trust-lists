# Signer host with several independent signers

`signer-host.sh` turns one Linux host with YubiHSMs into several independent signers. A signer is an *instance*:

| | |
| --- | --- |
| HSM | its own YubiHSM, selected by serial number, and its own root certificate |
| User | its own system user `sg-<name>` (not root) in its own group `hsm-<name>` |
| Runner | its own GitHub Actions runner, registered to one repository, with the labels `signer` and `<name>` |
| PKCS#11 | its own `YUBIHSM_PKCS11_CONF` in `/etc/signers/<name>/`, with a connector URL of the form `yhusb://serial=<serial>` |

Instances share only the host. A udev rule per instance gives the USB device of the HSM to the group of that instance and to nobody else, so the runner of one instance cannot open the HSM of another. The PKCS#11 module talks to the device over USB, so no connector daemon is needed (Ubuntu 26.04 has no `yubihsm-connector` package).

## HSM assignments

Every HSM belongs to exactly one instance. The assignment is recorded in [`assignments.conf`](assignments.conf), which is committed next to the script, and in `/etc/signers/assignments.conf` on the host. `add` refuses a conflicting assignment: an HSM that belongs to another instance, and an instance that belongs to another HSM. Nothing in the script reassigns an HSM.

| HSM serial | Instance | Repository | Assigned |
| --- | --- | --- | --- |
| 0034332292 | `aptitude-trust-lists` | APTITUDE-Consortium/aptitude-trust-lists | 2026-11-30, by leifj (the first YubiHSM on `carol`) |

The HSM holds the signing key and the root certificate of its instance, so it is never lent to another instance. To reassign one:

1. Remove the instance (`remove <name>`), destroy the keys, the auth keys and the certificate on the HSM (factory reset), and record the wipe.
2. Run `unassign <serial> --confirm-hsm-wiped` on the host.
3. Change the line in `assignments.conf` in a pull request, with the reason.

A new instance uses an HSM that has no line yet, and its line is added to `assignments.conf` with the instance.

## Commands

```sh
./signer-host.sh list-hsm                          # attached YubiHSMs and the instance each belongs to
sudo ./signer-host.sh packages                     # yubihsm-shell, yubihsm-pkcs11, opensc, jq, curl
sudo ./signer-host.sh add <name> --hsm-serial <serial> --repo <owner/repo> \
     [--labels a,b] [--runner-token <token>]       # token: gh api -X POST repos/<owner/repo>/actions/runners/registration-token --jq .token
./signer-host.sh status [<name>]
./signer-host.sh assignments                       # which HSM belongs to which instance
sudo ./signer-host.sh remove <name> [--purge]
sudo ./signer-host.sh unassign <serial> --confirm-hsm-wiped
```

`--dry-run` prints the steps and changes nothing. One HSM belongs to one instance; `add` refuses a serial that another instance uses. The runner service gets a hardening drop-in (`NoNewPrivileges`, `PrivateTmp`, `ProtectHome`, `ProtectSystem=full`).

A workflow selects the instance by label:

```yaml
runs-on: [self-hosted, Linux, X64, signer, <name>]
```

## Per instance

1. `signer-host.sh add` as above.
2. Key ceremony on the HSM of the instance: an admin auth key replaces the factory key, a P-256 signing key, an operational auth key that can only sign and read the certificate, a ceremony key that is deleted afterwards, and the root certificate created with `tsl-tool -selfsign-cert` through PKCS#11. The steps for the APTITUDE trust lists are in [aptitude-trust-lists `docs/signing.md`](https://github.com/APTITUDE-Consortium/aptitude-trust-lists/blob/main/docs/signing.md); the registrar instances of `wrpac-ca-workflows` use `docs/hsm-ceremony.md`. Check the argument order of `yubihsm-shell` for the installed version before typing.
3. The repository secrets `YUBIHSM_PKCS11_MODULE`, `YUBIHSM_PIN`, `YUBIHSM_TOKEN_LABEL`, `YUBIHSM_KEY_LABEL`, `YUBIHSM_CERT_LABEL` and `YUBIHSM_KEY_ID`, and the variable `DEFAULT_SIGNING_MODE=yubihsm`.

Each instance has a root certificate of its own, which is the trust anchor that its repository publishes.

## Host

Ubuntu 26.04 with `yubihsm-shell` 2.7 and `yubihsm-pkcs11` 2.7. Release binaries of tsl-tool have to run on the CPU of the host (the signer `carol` has no AVX2, so only x86-64-baseline binaries run; tsl-tool v0.8.4 and later are built for that).
