// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#pragma once
#include <stddef.h>
#include <dlfcn.h>
#include "../../../../Vendor/MKXP/app_bridge.h"

// Load only for an RGSS session. Other runtimes carry their own SDL and Ruby
// cannot be initialized twice. Take signatures from the pinned engine header.
#define MKXP_FUNCTIONS(F) \
    F(run_app) F(setGamePath) F(setUserDataDirectory) F(setSharedFontsDirectory) F(setLauncherIdentity) \
    F(setConfigOverlayJSON) F(setNetworkEnabled) F(setActiveRubyVersion) \
    F(setCheatsEnabled) F(setGameControllerCaptureEnabled) F(injectKeyEvent) F(requestTerminate) \
    F(setTouchMouseEnabled) F(injectPointerEvent) \
    F(setInfoMessageCallback) F(signalInfoDismissed) F(setErrorMessageCallback) \
    F(signalErrorDismissed) F(setGameRectChangedCallback) F(getGameWindow) F(setDebugLogPath)

typedef struct {
#define MEMBER(name) __typeof__(mkxp_##name) * _Nonnull name;
    MKXP_FUNCTIONS(MEMBER)
#undef MEMBER
} ShioriMKXP;

static inline const ShioriMKXP * _Nullable shiori_mkxp_load(const char * _Nonnull path) {
    static ShioriMKXP api;
    void *image = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!image) return NULL;
#define LOAD(name) if (!(api.name = (__typeof__(api.name))dlsym(image, "mkxp_" #name))) return NULL;
    MKXP_FUNCTIONS(LOAD)
#undef LOAD
    return &api;
}
#undef MKXP_FUNCTIONS
