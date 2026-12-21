#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// The model behind the stem separation, and the fetching of it.
//
// It is SCNet, by Weinan Tong and the other authors of "SCNet: Sparse
// Compression Network for Music Source Separation", as converted to Core ML
// by simopa71/preso-stems on Hugging Face. It is not shipped in the build: the
// first use fetches the three files a .mlpackage is made of, checks them, and
// compiles them on the device into the .mlmodelc that Core ML loads.
//
// Two conversions of the one network are published and
// YTKACEStemModelUsesExact picks between them. They differ in precision and in
// nothing else, so all of the below holds for both:
//   - the input feature is called "spec", the output "stems";
//   - "spec" is [1, 4, 2049, 476]: the planes in the order
//     [L_re, L_im, R_re, R_im], flat index ((plane * 2049) + bin) * 476 + frame;
//   - "stems" is [1, 16, 2049, 476]: the same four planes for each of four
//     parts, in the order drums, bass, other, vocals, so part p plane c is
//     plane p * 4 + c;
//   - the element type follows the precision, Float16 for the light conversion
//     and Float32 for the exact one, in and out both;
//   - every part comes out of the model, so none of them is the mix minus
//     another, and 2049 bins means the Nyquist bin is carried as well;
//   - both are specification version 8, which is iOS 16, and nothing below
//     that is offered.
//
// YTKACEStemModelReady, YTKACEStemModelBytes, YTKACEStemModelUsesExact,
// YTKACESetStemModelUsesExact, YTKACEFetchStemModel and YTKACERemoveStemModel
// are declared in StemSeparator.h and implemented here.

// The compiled .mlmodelc to hand to +[MLModel modelWithContentsOfURL:...] for
// the precision chosen right now, or nil while it isn't on disk. One stat, so
// it is cheap to ask.
FOUNDATION_EXPORT NSURL *_Nullable YTKACEStemModelURL(void);

// YES while a fetch is running. A second YTKACEFetchStemModel joins that one
// rather than starting another, so this is only for showing the state. Named
// away from "Fetching" because the settings page keeps a flag of its own under
// that name.
FOUNDATION_EXPORT BOOL YTKACEStemModelFetchRunning(void);

// What the model takes up on disk right now, for the setting that frees it;
// 0 when there is nothing there. Both precisions are counted, because
// YTKACERemoveStemModel frees both. YTKACEStemModelBytes is the download size
// of the one precision that is chosen, which is a different number.
FOUNDATION_EXPORT unsigned long long YTKACEStemModelDiskBytes(void);

// A compiled model that will not load any more (an iOS upgrade can leave one
// behind) is thrown away with YTKACERemoveStemModel and fetched again with
// YTKACEFetchStemModel; there is no separate repair.

NS_ASSUME_NONNULL_END
