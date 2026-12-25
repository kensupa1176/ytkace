#import <CoreML/CoreML.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// The model behind the stem separation, and making it ready to run.
//
// It is SCNet, by Weinan Tong and the other authors of "SCNet: Sparse
// Compression Network for Music Source Separation", as converted to Core ML by
// simopa71/preso-stems (see THIRD_PARTY_NOTICES.md). It used to be fetched from
// there on first use; that page is gone, so the package is shipped in
// YTKACE.bundle/Stem, byte for byte as it was published. The first separation
// compiles it on the iPhone into the .mlmodelc that Core ML loads.
//
// What StemSeparator.mm counts on:
//   - the input feature is called "spec", the output "stems", both Float32;
//   - "spec" is [1, 4, 2049, 476]: the planes in the order
//     [L_re, L_im, R_re, R_im], flat index ((plane * 2049) + bin) * 476 + frame;
//   - "stems" is [1, 16, 2049, 476]: the same four planes for each of four
//     parts, in the order drums, bass, other, vocals, so part p plane c is
//     plane p * 4 + c;
//   - every part comes out of the model, so none of them is the mix minus
//     another, and 2049 bins means the Nyquist bin is carried as well;
//   - it is specification version 8, which is iOS 17.
//
// A lighter Float16 conversion was published beside it and isn't used. Six of
// the network's normalisations square values past what Float16 holds, and where
// the hardware keeps to that range the voice stays in the backing track.

// The model, compiled first if that hasn't been done yet, or nil with a line to
// show in `message`. It takes seconds, so not on the main queue, and only one
// at a time.
FOUNDATION_EXPORT MLModel *_Nullable YTKACELoadStemModel(
    MLComputeUnits units, NSString *_Nullable *_Nonnull message) API_AVAILABLE(ios(17.0));

NS_ASSUME_NONNULL_END
