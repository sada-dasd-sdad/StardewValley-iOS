// Bridging header for SwiftUI overlay compiled into StardewValley.app
#import "SVOverlayBridge.h"
#import "../sdl_shim.h"
#import "../SVZipArchive.h"
#import "../SVArchiveExtractor.h"
#import "../SVDownloader.h"
// gl_shim.c export: live texture quality mode switch from the SwiftUI settings.
void sv_gl_set_texture_quality_mode(int mode);
