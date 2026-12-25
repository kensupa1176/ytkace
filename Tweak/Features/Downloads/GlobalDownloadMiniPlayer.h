#import <UIKit/UIKit.h>

void YTKACEInstallGlobalDownloadMiniPlayer(void);
// Whether a library file opens in the audio player: what is in Audio, and a part
// taken out of a video, which stays in its playlist's folder.
BOOL YTKACELibraryFileIsAudio(NSURL *URL);
CGRect YTKACEMiniPlayerTargetFrame(void);
// The mini player as it shows now (bar or card), or CGRectNull when hidden.
CGRect YTKACEMiniPlayerVisibleFrame(void);
