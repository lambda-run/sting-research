"""
# minagent-pony offline tests

pony_test suite for the pure primitives (UPGRADE.md): `Compact`
(F5/§7/R7.2), `Edit` (F6), `PathEscapes` (R7.1), `Backoff` (R7.3), and
`Sse` (R9.STREAM/R7.5). No network. Build and run:

```sh
corral run -- ponyc -Dopenssl_3.0.x test -o bin && bin/test
```
"""
