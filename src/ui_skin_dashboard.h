#ifndef UI_SKIN_DASHBOARD_H
#define UI_SKIN_DASHBOARD_H

#include <lvgl.h>
#include "api_common.h"

// Header controls, touch handling and the screen lifecycle are shared with Classic.
lv_color_t ui_skin_header_ink();
lv_color_t ui_skin_text_ink();
void ui_skin_create_backdrop(lv_obj_t *screen);
void ui_skin_create_limits(lv_obj_t *screen);
void ui_skin_update_limits(const MonitorState &state);
void ui_skin_style_clock(lv_obj_t *screen, bool standby);

#endif
