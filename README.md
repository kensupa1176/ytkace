# SCNet, with 8-bit weights

The model YTKACE takes songs apart with. It isn't in the app; the app fetches it from here, by commit, the first time a song is taken apart.

It is `SCNet_fp32.mlpackage` from simopa71/preso-stems, a Core ML conversion of [SCNet](https://github.com/starrytong/SCNet) that writes four parts: drums, bass, other and vocals. Only the way its weights are stored was changed, which takes it from 46 MB to 13 MB:

- the 99 largest weights of its `lstm`, `conv`, `conv_transpose` and `linear` layers are signed 8-bit numbers with one Float32 scale for each output channel (`constexpr_affine_dequantize`);
- the 8 other arrays of 2048 numbers or more are Float16 (`constexpr_cast`);
- the rest, and every other operation in the program, is as it was. The network still works in Float32.

| File | Bytes | SHA-256 |
| --- | --- | --- |
| `Manifest.json` | 617 | `ec12c22b1fde29a7427e665c223d9f69fa5987f7759d6b61cf1d4a19a41d5dea` |
| `Data/com.apple.CoreML/model.mlmodel` | 381513 | `5ee0e9a754123d067e6dfa654e51bc816509c789cbc31adc7dea043a3b653b3b` |
| `Data/com.apple.CoreML/weights/weight.bin` | 12454208 | `a9c181a16028618c05a212eed6897941a93540c3ef4b0e670cedc0ca209b843b` |

SCNet is by Weinan Tong and the other authors of *SCNet: Sparse Compression Network for Music Source Separation*, and is under the MIT licence in `LICENSE`, trained weights included. It was trained on MUSDB18-HQ, which is itself licensed for research and education.
