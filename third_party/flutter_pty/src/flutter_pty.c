#include "flutter_pty.h"

#include "include/dart_api_dl.c"

#if _WIN32
#include "flutter_pty_win.c"
#elif defined(__APPLE__)
#include <TargetConditionals.h>
#if defined(TARGET_OS_IPHONE) && TARGET_OS_IPHONE && !(defined(TARGET_OS_MACCATALYST) && TARGET_OS_MACCATALYST)
#include "flutter_pty_ios.c"
#else
#include "forkpty.c"
#include "flutter_pty_unix.c"
#endif
#else
#include "forkpty.c"
#include "flutter_pty_unix.c"
#endif