#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 swiv
#
# fixlibass.py v3 — route emoji, symbols and variation selectors in libass's
# CoreText font fallback to Noto Emoji. Run from the libass source root
# (build-ffmpeg-macos.sh does this with LIBASS_EMOJI=1).
#
# This is the original v1 logic (everything from U+2000 up goes to Noto
# Emoji, unconditionally), with one change: CJK text is left to CoreText's
# normal fallback, because Noto Emoji has no CJK glyphs.
#
# Debugging: run mpv or ffmpeg with LIBASS_SHIELD_DEBUG=1 in the environment
# to print every character that still goes to CoreText's own fallback.

import os
import sys

path = "libass/ass_coretext.c"
marker = "CoreText Master Variation Shield Engine v3"

if not os.path.exists(path):
    print(f"❌ Error: Could not find {path}. Run from the libass source root.")
    sys.exit(1)

with open(path, "r") as f:
    pristine_code = f.read()

if marker in pristine_code:
    print("✅ File already patched (v3).")
    sys.exit(0)
if "CoreText Master Variation Shield Engine" in pristine_code:
    print("❌ Error: file carries an older patch; start from a clean libass tree.")
    sys.exit(1)

injection_header = """/*
 * CoreText Master Variation Shield Engine v3
 * Catches emoji, symbols and Variation Selectors (everything from U+2000 up,
 * as in v1) and routes them to Noto Emoji to preserve emoji pairs. CJK text
 * is left to CoreText's normal fallback.
 */
#include "config.h"
#include <stdio.h>
#include <stdlib.h>
#include <CoreFoundation/CoreFoundation.h>
#include <CoreText/CoreText.h>

/* first UTF-16 unit: Chinese, Japanese, Korean */
static inline int shield_is_cjk(UniChar ch) {
    return (ch >= 0x2E80 && ch <= 0x9FFF)   /* radicals, kana, CJK symbols, ideographs */
        || (ch >= 0xAC00 && ch <= 0xD7AF)   /* Hangul syllables */
        || (ch >= 0xD840 && ch <= 0xD87F)   /* lead surrogates of CJK extensions B..F */
        || (ch >= 0xF900 && ch <= 0xFAFF)   /* CJK compatibility ideographs */
        || (ch >= 0xFF00 && ch <= 0xFFEF);  /* fullwidth / halfwidth forms */
}

static inline CTFontRef safe_ctfont_create_for_string_override(CTFontRef current_font,
                                                               CFStringRef string,
                                                               CFRange range) {
    if (string && CFStringGetLength(string) > 0) {
        UniChar ch = CFStringGetCharacterAtIndex(string, 0);

        if (ch >= 0x2000 && !shield_is_cjk(ch)) {
            CFStringRef fallback_name = CFSTR("Noto Emoji");
            CTFontRef emoji_font = CTFontCreateWithName(fallback_name, CTFontGetSize(current_font), NULL);
            if (emoji_font) return emoji_font;

            fallback_name = CFSTR("NotoEmoji-Regular");
            emoji_font = CTFontCreateWithName(fallback_name, CTFontGetSize(current_font), NULL);
            if (emoji_font) return emoji_font;
        }

        if (getenv("LIBASS_SHIELD_DEBUG")) {
            CFIndex n = CFStringGetLength(string);
            fprintf(stderr, "libass shield: CoreText fallback for U+%04X", (unsigned) ch);
            if (n > 1)
                fprintf(stderr, " U+%04X", (unsigned) CFStringGetCharacterAtIndex(string, 1));
            fprintf(stderr, "\\n");
        }
    }

    return CTFontCreateForString(current_font, string, range);
}

#define CTFontCreateForString safe_ctfont_create_for_string_override
/* Original libass file implementation begins below */
"""

with open(path, "w") as f:
    f.write(injection_header + pristine_code)

print("✅ Success! Emoji fallback filter (v3) applied.")
