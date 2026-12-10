# Sign broker: several instances on one YubiHSM

Design note. Nothing here is built yet.

## Why

Each signer instance has an HSM of its own ([README.md](README.md)). That keeps instances apart but needs one device per instance. The current deployments are pilots whose trust domains overlap, so a shared device is an acceptable trade for them: a fault in the broker or on the device can affect every instance that uses it, and the instances' keys are backed up together.

A broker also removes costs that every workflow run pays today: opening a session (ECDH handshake and authentication, with at most 16 sessions on the device) and draining the audit log.

## Model

```mermaid
flowchart LR
    R1["Runner: instance A"] -->|socket| B["sign broker"]
    R2["Runner: instance B"] -->|socket| B
    B -->|"session per tenant"| H["YubiHSM 2"]
    H --- D1["domain 3: key and auth key A"]
    H --- D2["domain 4: key and auth key B"]
```

- One daemon owns the USB device. Nothing else on the host opens it.
- Each tenant (instance) has its own **domain**, its own signing key, and its own operational auth key whose only capability is `sign-ecdsa`. The device enforces the separation: an auth key cannot see keys in another domain, whatever the broker does.
- The broker keeps one long-lived session per tenant and a queue per tenant. Requests are signed in order. It does not combine requests: one operation at a time is what the device does, and the saving is in not opening sessions.
- The broker drains the audit log itself and stops signing, loudly, if it cannot.

## Caller access

The broker maps a caller to exactly one tenant and refuses everything else.

- Local runners: a Unix socket per tenant, owned by the instance's group (`hsm-<name>`). The caller is the OS user of the runner, as today.
- Remote callers, if ever needed: mTLS or an Actions OIDC token checked against repository, workflow and ref.
- Per tenant: the key labels and algorithms allowed, a rate limit, and a log line per signature (tenant, key label, digest, time).

## Interface

A PKCS#11 module that forwards to the broker, so `tsl-tool` and `siros-wrpac-tool` run unchanged with `PKCS11_URI` pointing at it. Object IDs and PINs keep their meaning inside a tenant (`<auth key id><password>`); the module passes them to the broker, which checks them against the tenant's configuration.

## Ceremony and backup

- Per tenant, as for a single instance: domain, signing key (`exportable-under-wrap`), operational auth key, and a wrapped export. The admin credential is used only for the ceremony and kept offline.
- The wrap key and the wrapped exports cover all tenants on the device, so a second device holds all of them or none.
- Device loss takes every tenant's signing down at once. The trust anchor of each tenant is unchanged after a restore from the wrapped exports.

## Changes to the host rules

- `assignments.conf` says an HSM belongs to exactly one instance. A shared device needs a line per tenant, or a new column for the broker, and `signer-host.sh` must accept several instances on one serial only when the HSM is marked shared. That is a reviewed change, like any other change to an assignment.
- The APTITUDE assignment of serial 0034332292 stays until its owners agree to share it.

## Build order

1. Broker with a fake signer, the socket interface, tenant mapping and tests.
2. YubiHSM backend through the same library the tools use; audit drain.
3. PKCS#11 forwarding module; run `tsl-tool` against it with a throwaway tenant.
4. Host integration in `signer-host.sh` (one broker unit, per-tenant sockets).
5. First real tenant on a spare device or after a wipe, never on a device in service.

## Not decided

- Which instances share which device.
- Whether remote callers are needed at all.
