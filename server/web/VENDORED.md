# Vendored files

## qrcode.js

Renders console pairing codes, which contain vault keys, so it must match a known upstream release exactly.

| | |
| --- | --- |
| Project | [kazuhikoarase/qrcode-generator](https://github.com/kazuhikoarase/qrcode-generator) (Kazuhiko Arase, MIT licence; the header in the file is unchanged) |
| Release | npm `qrcode-generator@2.0.4`, file `dist/qrcode.js`, upstream commit `83b7e8fe3fddd3b0368dbafd6ce56995bd25e3c8` (npm `gitHead`) |
| Tarball | `https://registry.npmjs.org/qrcode-generator/-/qrcode-generator-2.0.4.tgz`, integrity `sha512-mZSiP6RnbHl4xL2Ap5HfkjLnmxfKcPWpWe/c+5XxCuetEenqmNFf1FH/ftXPCtFG5/TDobjsjz6sSNL0Sr8Z9g==` |
| SHA-256 of `qrcode.js` | `79ec86f82856005b1c887905cfccfcfbec3821ca61c7fd5a952faa5f778f791c` |

The file is byte-identical to `package/dist/qrcode.js` in that tarball. `cargo test -p cairn-server vendored` fails if the file changes without this record.

To update, download the new release's tarball from the npm registry, check its integrity against `npm view qrcode-generator@VERSION dist.integrity`, review the diff against the current file, copy `dist/qrcode.js` unchanged, and update this table and `QRCODE_SHA256` in `server/src/web.rs` together.
