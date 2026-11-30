# vysh patch to window_manager 0.5.2

Upstream: https://pub.dev/packages/window_manager/versions/0.5.2 (MIT; LICENSE included).
Linux: retain the global button-press emission hook ID and remove it on dispose.
Disconnect per-window callbacks and release the registrar. Without this cleanup,
closing a child Flutter engine leaves a callback pointing at a disposed plugin;
subsequent mouse input can crash the entire multi-window process.
macOS: destroy closes only this plugin's window instead of calling NSApp.terminate,
which would kill all sessions when returning a detached tab; _mainWindow is weak
and its delegate is cleared on destroy so closed child engines can deallocate.
Windows: destroy posts WM_CLOSE to its own HWND instead of WM_QUIT to the shared
message loop; IsWindows11OrGreater uses RtlGetVersion (>= 22000 instead of the
inverted < 22000 check); hidden/frameless title bar mode suppresses DefWindowProc
caption button hit-testing (HTCLOSE/HTMAXBUTTON/HTMINBUTTON) and cancels Win32
non-client hover before close/hide/minimize/move so desktop #32774 tooltips cannot
remain stuck on screen after the window hides or the process exits.
The Dart API is unchanged.
