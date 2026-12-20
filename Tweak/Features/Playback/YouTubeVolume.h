#import <Foundation/Foundation.h>

// YouTube-only volume, 1.0 = 100%. Doesn't touch the phone's volume.
double YTKACEYouTubeVolume(void);
double YTKACEYouTubeVolumeMax(void);
void YTKACESetYouTubeVolume(double level);
void YTKACEInstallYouTubeVolumeHooks(void);

// The renderer multiplies the PCM we hand it, so anything above 100% clips
// there. With the clipping guard on (YTKACESafeBoostKey), the renderer is held
// to 1.0 and the rest is multiplied into the decoded audio instead, in front of
// the limiter. These two split the level between the two places, and always
// multiply back to it, so no one applies the same boost twice.
//
// What the sample-buffer renderer is given. YouTube's AVPlayer fallback keeps
// the whole level: nothing decodes its audio for it.
double YTKACEYouTubeVolumeForRenderer(void);
// What the decoded PCM is multiplied by first, 1.0 while the renderer carries
// the whole level.
double YTKACEYouTubeVolumePCMBoost(void);
