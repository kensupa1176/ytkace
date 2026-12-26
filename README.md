# The weights of SCNet

What YTKACE takes songs apart with. It isn't in the app; the app fetches it from here, by commit, the first time a song is taken apart.

[SCNet](https://github.com/starrytong/SCNet) is a network that finds four parts in a song: drums, bass, other and vocals. These are its published weights by way of `SCNet_fp32.mlpackage` from simopa71/preso-stems, a Core ML conversion.

## `SCNet_int8.bin`

What the app uses now. The network is worked out by YTKACE's own code (`Tweak/Features/Downloads/StemNetwork.mm` in `main`), and this holds its tables in the order that comes to them. All numbers are little-endian:

- `YTKSCN01`, the number of tables (`uint32`), and a zero (`uint32`);
- for each table: whether it holds whole numbers (`uint32`), its rows and columns (`uint32` each), and a zero (`uint32`); if it does, one Float32 scale for each row; the numbers, Float32 or signed 8-bit, row by row; and zeros up to the next 16 bytes.

The 99 largest tables are kept in 8 bits, everything else in Float32.

| Bytes | SHA-256 |
| --- | --- |
| 10901648 | `0657e22b44ae6a6b8ab6e963ef82231fa26e8aab912cea01f41ad292a7193cd4` |

## `SCNet_int8.mlpackage`

The same weights inside the Core ML conversion, for the build of 26 December 2026 that ran it with Core ML. Nothing newer uses it.

## Licence

SCNet is by Weinan Tong and the other authors of *SCNet: Sparse Compression Network for Music Source Separation*, and is under the MIT licence in `LICENSE`, trained weights included. It was trained on MUSDB18-HQ, which is itself licensed for research and education.
