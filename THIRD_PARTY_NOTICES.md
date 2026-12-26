# Third-Party Notices

YTKACE source is licensed under MIT. The following components and services have separate terms.

## FFmpeg

YTKACE statically links FFmpeg 8.1.2 for local media processing. It is built from the official release tarball by `Scripts/build-ffmpeg.sh`, without `--enable-gpl` and without `--enable-nonfree`, so the result is LGPL only. Licence texts ship in the repository at `Vendor/FFmpeg/COPYING.LGPLv2.1` and `COPYING.LGPLv3`. See https://ffmpeg.org/legal.html.

## SponsorBlock and DeArrow

SponsorBlock and DeArrow community data is provided by the SponsorBlock service under CC BY-NC-SA 4.0. See https://sponsor.ajay.app/. The shield image shipped in `YTKACE.bundle` is SponsorBlock's artwork, taken from the same site and used to mark the integration.

## AiSList

Hide AI Channels uses the AiSList blocklist and warnlist from [aisloplist.com](https://aisloplist.com), maintained by the AiSList community at [Override92/AiSList](https://github.com/Override92/AiSList) and licensed under [CC BY-NC 4.0](https://creativecommons.org/licenses/by-nc/4.0/). The lists are downloaded unmodified and only read to match channels in the feed and search. The list locations and the idea of matching channel handles in feed data came from the [Morphe](https://github.com/MorpheApp/morphe-patches) AiSList patch. No Morphe code is used.

## Return YouTube Dislike

Return YouTube Dislike counts on the watch page and in Shorts come from the [Return YouTube Dislike](https://www.returnyoutubedislike.com) API. Only the video ID is sent to fetch a count. With Submit Votes on, the video ID, the vote and a random ID made on the device are sent, after the proof-of-work puzzle the API requires. The vote client was written for YTKACE from the API's behaviour; no code from the [Return YouTube Dislike](https://github.com/Anarios/return-youtube-dislike) extension is used.

## SABR reference

The download path implements YouTube's SABR streaming protocol. It was written for YTKACE, developed against an iPad on iOS 16. Protocol understanding came in part from reading [LuanRT/googlevideo](https://github.com/LuanRT/googlevideo), an MIT-licensed library implementing UMP and SABR. No code from that project is included.

## YTPlaybackFix

The playback error recovery in `Tweak/Features/Playback/PlaybackFixHooks.mm` is adapted from [YTPlaybackFix](https://github.com/Mark02-2012/YTPlaybackFix) by Mark02, used under the MIT licence. It is his `Refresh.xm` method: intercept `handleError:` for playback error codes 14 and 0, send a `YTPlayerTapToRetryResponderEvent`, seek back to the last known position, and re-check after a second. The overall control flow is his. Changes here: the port off Logos to the runtime hooking used elsewhere, the preference gate and the logging; recovery now reloads only the player through `player:reloadWithContext:`, falling back to his retry event when that is unavailable, since the retry event reloads the whole watch page; the re-check waits three seconds instead of one, so a reload still in progress is not retried a second time; and the replay step was dropped because the selector no longer exists. The full licence text is reproduced in the header of that file.

MIT License, Copyright (c) 2026 Mark02.

## yt-dlp EJS challenge solver

`Resources/YTKACE.bundle/ejs/yt.solver.core.min.js` and `yt.solver.lib.min.js` are the JavaScript challenge solver from [yt-dlp/ejs](https://github.com/yt-dlp/ejs), built by its CI from main at commit 6ff3d801 (after release 0.8.0, which fails on newer YouTube players), used unmodified by `Tweak/Features/Playback/ChallengeSolver.mm` to compute the `n` parameter of TV client stream URLs from YouTube's player script. The solver is released under the Unlicense. The library bundle includes [meriyah](https://github.com/meriyah/meriyah) (ISC License, Copyright (c) 2019 and later, KFlash and others) and [astring](https://github.com/davidbonnet/astring) (MIT License, Copyright (c) 2015, David Bonnet); their licence texts are reproduced in the header of that file.

## TV client identifiers

`Tweak/Features/Streaming/TVClient.mm` requests streams as YouTube's TV client. The client name, version, device fields and user agent it sends, and the order of requests (a visitor ID from `/guide`, then `/player` with the player's signature timestamp), follow the values and approach published by the [Morphe](https://github.com/MorpheApp/morphe-patches) project. No Morphe code is used.

## visionOS client identifiers

`Tweak/Features/Streaming/HLSPlayback.mm` and `Tweak/Features/Downloads/DirectDownloader.mm` request streams as YouTube's visionOS client. The client name, version, device and OS fields and user agent they send are the values published by [yt-dlp](https://github.com/yt-dlp/yt-dlp), which is released under the Unlicense. No yt-dlp code is used.

## YTLiquidGlass

The Liquid Glass tab bar and top bar in `Tweak/Features/Navigation/TabBarHooks.mm` and `GlassChrome.mm` build on ideas from [YTLiquidGlass](https://github.com/UltraGeek0102/YTLiquidGlassEXTRA) by UltraGeek0102, used with permission: fading YouTube's own tab bar background instead of removing it, selecting tabs through the pivot bar controller, and placing glass behind the top right buttons, search bar and header buttons. The code here was written for YTKACE.

## LiquidLens

The tab bar selection lens uses UIKit's private `_UILiquidLensView`. How to create and drive it was learned from [Livsy90/LiquidLens](https://github.com/Livsy90/LiquidLens), a research demo released under the MIT licence. No code from that project is included.

## VolumeBoostYT

How to raise YouTube's volume past 100% in `Tweak/Features/Playback/YouTubeVolume.mm` was learned from [VolumeBoostYT](https://github.com/irum0320/VolumeBoostYT) by vasirakcalgux, released under the MIT licence. No code from that project is included.

## SCNet separation model

Separate Vocals and Backing, and Backing Track Only in the download menu, run `SCNet`, a Core ML conversion of a music source separation model that writes four parts: drums, bass, other and vocals. It isn't shipped in the build. The first time a song is taken apart, about 13 MB is fetched from the [`stem-model`](https://github.com/kensupa1176/ytkace/tree/stem-model) branch of this repository, checked, and compiled on the device. The conversion is `SCNet_fp32.mlpackage` from [simopa71/preso-stems](https://huggingface.co/simopa71/preso-stems), as it was published in December 2026; that page has since been taken down. The one change is that its larger weights are stored in 8 and 16 bits, which that branch's README describes. The files that are fetched have these SHA-256 sums:

- `Manifest.json`: `ec12c22b1fde29a7427e665c223d9f69fa5987f7759d6b61cf1d4a19a41d5dea`
- `Data/com.apple.CoreML/model.mlmodel`: `5ee0e9a754123d067e6dfa654e51bc816509c789cbc31adc7dea043a3b653b3b`
- `Data/com.apple.CoreML/weights/weight.bin`: `a9c181a16028618c05a212eed6897941a93540c3ef4b0e670cedc0ca209b843b`

Only the STFT around the model and the overlap-add that rebuilds the sound were written for YTKACE.

The model itself is **SCNet**, by **Weinan Tong** and the other authors of *SCNet: Sparse Compression Network for Music Source Separation*, published at [starrytong/SCNet](https://github.com/starrytong/SCNet) and trained on MUSDB18-HQ. Both the code and the trained weights are released under the MIT licence: asked about redistribution in [issue #35](https://github.com/starrytong/SCNet/issues/35) of that repository, the author stated that the trained weights are MIT as well and may be passed on, converted formats included, with attribution. The Core ML conversion is released under the MIT licence too. MUSDB18-HQ, the data the weights were trained on, is itself licensed for research and education.

> MIT License
>
> Copyright (c) 2024 starrytong
>
> Permission is hereby granted, free of charge, to any person obtaining a copy
> of this software and associated documentation files (the "Software"), to deal
> in the Software without restriction, including without limitation the rights
> to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
> copies of the Software, and to permit persons to whom the Software is
> furnished to do so, subject to the following conditions:
>
> The above copyright notice and this permission notice shall be included in all
> copies or substantial portions of the Software.
>
> THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
> IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
> FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
> AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
> LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
> OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
> SOFTWARE.

## Apple frameworks

YTKACE uses UIKit, AVFoundation and SF Symbols supplied by iOS. SF Symbols artwork is requested at runtime and is not included as a redistributed asset pack.
