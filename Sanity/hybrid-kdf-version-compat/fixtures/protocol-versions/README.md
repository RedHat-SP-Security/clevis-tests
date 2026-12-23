# Frozen protocol-version fixtures (T4.2)

This directory holds frozen hybrid `tang-pqc` bindings used by the
`hybrid-kdf-version-compat` test (Tier 4, test case T4.2) as a
regression baseline: every build must still decrypt every committed
fixture to its expected plaintext. A binding that stops decrypting --
or decrypts to anything else -- means the KDF construction or the
protocol version dispatch changed, which is the highest-consequence
backward-compatibility failure of the PQC design: an existing binding
can generally not be transformed to another KDF after provisioning,
and a dispatch bug silently derives the wrong disk key.

## Layout

One directory per protocol version, e.g. `v1/`:

```
v1/
├── binding.jwe    # frozen compact JWE produced by clevis encrypt tang-pqc
├── expected.txt   # the exact plaintext binding.jwe must decrypt to
├── tang-db/       # sig.jwk, exc.jwk, kem.jwk -- the Tang key material
│                  # the binding was created against
└── metadata.json  # KDF construction constants, tang URL, software
                   # versions used at creation time
```

## Generating a fixture

Run `generate-fixture.sh` on a machine with the full PQC stack
(clevis with the `tang-pqc` pin, jose with ML-KEM-768, tang with
`/rec-kem`; e.g. with the internal PQC COPR repositories enabled):

```
$ ./generate-fixture.sh v1
```

The script creates the tang key material, binds against a local tang
serving those keys on the fixed port 45190, verifies the round trip,
and writes the four files above. Commit the resulting directory
**without further changes**.

The fixed port is not negotiable: the binding stores
`http://localhost:45190` in its protected header and the protected
header is the JWE AAD, so the URL (and therefore the port) can never
be rewritten after generation. The test serves the committed keys on
exactly that port when verifying the fixture.

## Policy

* Never modify or regenerate an existing fixture. A fixture that fails
  against a new build is a backward-compatibility regression to be
  investigated, not a fixture to be refreshed.
* Add a new fixture directory each time the protocol evolves (a new
  KEM algorithm, a new `kem_ver`, new KDF construction). Keep the old
  fixtures: mixed-version deployments carry old bindings, and all of
  them must stay recoverable.
* The test fails closed when this directory contains no committed
  fixture: the regression baseline is part of the test deliverable.
