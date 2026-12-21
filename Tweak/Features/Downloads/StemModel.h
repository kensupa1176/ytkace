#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// The model behind the stem separation, and the fetching of it.
//
// It is UVR-MDX-NET-Inst_HQ_3 as converted to Core ML by gyoom/UVR-MDX-CoreML
// on Hugging Face. It is not shipped in the build: the first use fetches the
// three files a .mlpackage is made of, checks them, and compiles them on the
// device into the .mlmodelc that Core ML loads.
//
// What the separator needs to know about it, kept here beside the file:
//   - the input feature is called "input", the output "output";
//   - both are [1, 4, 3072, 256] fp16, the planes in the order
//     [L_re, L_im, R_re, R_im], flat index ((plane * 3072) + bin) * 256 + frame;
//   - the output is the backing track, so the voice is the mix minus it;
//   - fp16 in and out means iOS 16 or newer, and nothing below that is offered.
//
// YTKACEStemModelReady, YTKACEStemModelBytes, YTKACEFetchStemModel and
// YTKACERemoveStemModel are declared in StemSeparator.h and implemented here.

// The compiled .mlmodelc to hand to +[MLModel modelWithContentsOfURL:...],
// or nil while it isn't on disk. One stat, so it is cheap to ask.
FOUNDATION_EXPORT NSURL *_Nullable YTKACEStemModelURL(void);

// YES while a fetch is running. A second YTKACEFetchStemModel joins that one
// rather than starting another, so this is only for showing the state. Named
// away from "Fetching" because the settings page keeps a flag of its own under
// that name.
FOUNDATION_EXPORT BOOL YTKACEStemModelFetchRunning(void);

// What the model takes up on disk right now, for the setting that frees it;
// 0 when there is nothing there. YTKACEStemModelBytes is the download size,
// which is a different number.
FOUNDATION_EXPORT unsigned long long YTKACEStemModelDiskBytes(void);

// A compiled model that will not load any more (an iOS upgrade can leave one
// behind) is thrown away with YTKACERemoveStemModel and fetched again with
// YTKACEFetchStemModel; there is no separate repair.

NS_ASSUME_NONNULL_END
