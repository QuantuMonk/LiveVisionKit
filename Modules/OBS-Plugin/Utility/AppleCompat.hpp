// Force-included on macOS to resolve Objective-C / OpenCV macro conflicts.
// The Objective-C runtime defines 'NO' as a macro in <objc/objc.h>, which
// conflicts with OpenCV's stitching module enum values. We include the
// Objective-C header first to consume its include guard, then undef the
// conflicting macro so OpenCV headers compile cleanly.
#ifdef __APPLE__
    #include <objc/objc.h>
    #ifdef NO
        #undef NO
    #endif
#endif
