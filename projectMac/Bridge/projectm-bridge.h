// libprojectM's C API. No GL headers here: every GL and EGL call lives in the SceneGL module
// (its own ANGLE module map), because in this target AppKit pulls in Apple's OpenGL headers.
#include <projectM-4/core.h>
#include <projectM-4/render_opengl.h>
#include <projectM-4/audio.h>
#include <projectM-4/parameters.h>
#include <projectM-4/playlist.h>
