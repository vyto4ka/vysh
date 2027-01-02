#include <stddef.h>
#include "flutter_pty.h"

struct PtyHandle
{
    int unused;
};

FFI_PLUGIN_EXPORT PtyHandle *pty_create(PtyOptions *options)
{
    (void)options;
    return NULL;
}

FFI_PLUGIN_EXPORT void pty_write(PtyHandle *handle, char *buffer, int length)
{
    (void)handle;
    (void)buffer;
    (void)length;
}

FFI_PLUGIN_EXPORT void pty_ack_read(PtyHandle *handle)
{
    (void)handle;
}

FFI_PLUGIN_EXPORT int pty_resize(PtyHandle *handle, int rows, int cols)
{
    (void)handle;
    (void)rows;
    (void)cols;
    return -1;
}

FFI_PLUGIN_EXPORT int pty_getpid(PtyHandle *handle)
{
    (void)handle;
    return -1;
}

FFI_PLUGIN_EXPORT char *pty_error(void)
{
    return "PTY is not supported on iOS";
}
