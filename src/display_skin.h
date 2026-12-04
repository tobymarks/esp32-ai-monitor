#pragma once

#include <stdint.h>
#include <string.h>

// Persisted in NVS. Keep existing numbers stable when adding a skin.
enum DisplaySkin : uint8_t {
    SKIN_CLASSIC = 0,
    SKIN_NEON_COAST = 1,
    SKIN_OFFICE_98 = 2,
};

constexpr const char *DISPLAY_SKIN_IDS[] = {"classic", "neon-coast", "office-98"};
constexpr size_t DISPLAY_SKIN_COUNT = sizeof(DISPLAY_SKIN_IDS) / sizeof(DISPLAY_SKIN_IDS[0]);

inline DisplaySkin display_skin_from_storage(uint8_t value) {
    return value < DISPLAY_SKIN_COUNT ? static_cast<DisplaySkin>(value) : SKIN_CLASSIC;
}

inline bool display_skin_parse(const char *id, DisplaySkin &result) {
    if (!id) return false;
    for (size_t i = 0; i < DISPLAY_SKIN_COUNT; ++i) {
        if (strcmp(id, DISPLAY_SKIN_IDS[i]) == 0) {
            result = static_cast<DisplaySkin>(i);
            return true;
        }
    }
    return false;
}
