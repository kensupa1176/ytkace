#import <UIKit/UIKit.h>

// Adds the hold-to-open-a-link gesture to the top bar's search button (once).
void YTKACEAttachOpenLink(UIView *searchButton);
// Opens a YouTube link in the app the way the held search button does: videos,
// playlists and channels as YouTube's own commands. `view` is where it starts.
void YTKACEOpenYouTubeLink(NSURL *URL, UIView *view);
