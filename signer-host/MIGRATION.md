# Moving the SIROS trust lists to a YubiHSM key

Today `trust.siros.org` is signed on the runner `signer-1` with a SoftHSM2 token (`DEFAULT_SIGNING_MODE=softhsm`). The target is the signer instance `siros-trust-lists` on the signer host `carol`, with a private key on a YubiHSM of its own (see [README.md](README.md)).

## What changes for consumers

The YubiHSM key is a new key, so the trust anchor changes: `certs/root-signer.pem`, which the site publishes as `root-signer.pem`, is a new certificate. Everything that pins the current certificate (trust configuration of go-trust and of the verifiers and wallets that use the SIROS lists) has to accept the new one. tsl-tool signs with one key per run, so the lists cannot carry two signatures during a transition; the transition is a coordinated cutover.

## Plan

1. **Inventory** who pins `https://trust.siros.org/root-signer.pem`, and agree a date for the cutover with them.
2. **Second HSM.** Attach a YubiHSM for this instance (the instance has an HSM of its own; `signer-host.sh list-hsm` shows the serial). The first YubiHSM of `carol`, serial 0034332292, is assigned to the APTITUDE instance and is not used here (see [HSM assignments](README.md#hsm-assignments)); add the new serial to `assignments.conf`.
3. **Instance.** `sudo ./signer-host.sh add siros-trust-lists --hsm-serial <serial> --repo sirosfoundation/trust-lists --runner-token <token>`.
4. **Ceremony** on that HSM, as for the other instances. The new root certificate is written to `certs/root-signer.pem` on a branch.
5. **Secrets and workflow.** Add the `YUBIHSM_*` secrets. In `publish.yml`, `reissue-signing-cert.yml` and the `runs-on` of the build job use `[self-hosted, Linux, X64, signer, siros-trust-lists]` for the non-dev modes.
6. **Publish the old and the new anchor side by side** for the transition: keep the current certificate as `root-signer-previous.pem` on the site and announce the new one.
7. **Cutover.** Merge the branch, run `Publish Trust Lists` by hand with `signing_mode` set to `yubihsm`, check that the site and `status.json` are healthy and that a consumer that trusts the new anchor validates the lists, then set `DEFAULT_SIGNING_MODE` to `yubihsm`.
8. **Rollback.** Set `DEFAULT_SIGNING_MODE` back to `softhsm`, restore the previous `certs/root-signer.pem` and run the workflow; `signer-1` stays registered until the first week has passed.
9. **Retire** `signer-1` and its SoftHSM token afterwards.

The ceremony and the cutover need the people who hold the admin password and the rights to change the consumers' trust configuration; they are not part of the script.
