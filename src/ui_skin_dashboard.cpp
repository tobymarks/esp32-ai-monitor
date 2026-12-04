#include "ui_skin_dashboard.h"
#include "config_store.h"
#include "localization.h"
#include "providers.h"
#include "ui_common.h"

#include <stdio.h>
#include <string.h>

namespace {

struct Palette {
    uint32_t background, surface, ink, secondary, track, first, second, warning;
};

constexpr Palette coast_night = {0x211431, 0x44234D, 0xFFF4E5, 0xDDC5DB, 0x503455, 0xFF98A7, 0x82E0D3, 0xFFB756};
constexpr Palette coast_day   = {0xFFF2E5, 0x78385C, 0x301C3A, 0x62445B, 0xE2C9CE, 0xA72E62, 0x14766F, 0xA3450A};
constexpr Palette office_day  = {0x207873, 0xD4D0C8, 0x191B20, 0x3E4045, 0xF5F3E9, 0x203C80, 0x203C80, 0x94440B};
constexpr Palette office_night= {0x143B3D, 0x373D49, 0xF2F1E9, 0xD1D1D6, 0x252A33, 0x8FAAFF, 0x8FAAFF, 0xFFBF65};

bool office() { return g_config.skin == SKIN_OFFICE_98; }
bool square() { return SCREEN_WIDTH == SCREEN_HEIGHT; }
const Palette &colors() {
    const bool light = g_config.theme == THEME_LIGHT;
    if (office()) return light ? office_day : office_night;
    return light ? coast_day : coast_night;
}

int header_height() { return square() ? 52 : 36; }
int sky_height() { return square() ? 114 : SCREEN_WIDTH < SCREEN_HEIGHT ? 83 : 62; }
int footer_top() { return SCREEN_HEIGHT - (square() ? 44 : 26); }

// The skyline and window chrome use a single draw callback so their many
// small shapes never occupy a permanent LVGL widget or an image buffer.
void fill(lv_layer_t *layer, int x, int y, int w, int h, uint32_t rgb, int radius = 0) {
    if (w <= 0 || h <= 0) return;
    lv_area_t area = {x, y, x + w - 1, y + h - 1};
    lv_draw_fill_dsc_t dsc;
    lv_draw_fill_dsc_init(&dsc);
    dsc.color = lv_color_hex(rgb);
    dsc.radius = radius;
    lv_draw_fill(layer, &dsc, &area);
}

void gradient(lv_layer_t *layer, int x, int y, int w, int h, uint32_t from, uint32_t to,
              lv_grad_dir_t direction, int radius = 0) {
    lv_draw_rect_dsc_t dsc;
    lv_draw_rect_dsc_init(&dsc);
    dsc.bg_opa = LV_OPA_COVER;
    dsc.bg_grad.dir = direction;
    dsc.bg_grad.stops[0].opa = LV_OPA_COVER;
    dsc.bg_grad.stops[1].opa = LV_OPA_COVER;
    dsc.bg_grad.stops[0].color = lv_color_hex(from);
    dsc.bg_grad.stops[1].color = lv_color_hex(to);
    dsc.radius = radius;
    const lv_area_t area = {x, y, x + w - 1, y + h - 1};
    lv_draw_rect(layer, &dsc, &area);
}

void bevel(lv_layer_t *layer, int x, int y, int w, int h, bool inset) {
    const bool light = g_config.theme == THEME_LIGHT;
    const uint32_t shine = light ? 0xFFFDF3 : 0x78808B;
    const uint32_t shade = light ? 0x65655F : 0x181C24;
    const uint32_t top = inset ? shade : shine;
    const uint32_t bottom = inset ? shine : shade;
    fill(layer, x, y, w, 2, top);
    fill(layer, x, y, 2, h, top);
    fill(layer, x + w - 2, y + 2, 2, h - 2, bottom);
    fill(layer, x + 2, y + h - 2, w - 2, 2, bottom);
}

void draw_backdrop(lv_event_t *event) {
    lv_layer_t *layer = lv_event_get_layer(event);
    lv_area_t area;
    lv_obj_get_coords(lv_event_get_target_obj(event), &area);
    const int x = area.x1, y = area.y1, w = SCREEN_WIDTH, h = SCREEN_HEIGHT;
    const auto &p = colors();
    if (office()) {
        fill(layer, x + 3, y + 3, w - 6, h - 6, p.surface);
        bevel(layer, x + 3, y + 3, w - 6, h - 6, false);
        gradient(layer, x + 6, y + 6, w - 12, header_height() - 7, 0x132A68, 0x3E6598, LV_GRAD_DIR_HOR);
        bevel(layer, x + 8, y + footer_top() - 1, w - 16, h - footer_top() - 6, true);
        return;
    }

    const int sky = sky_height();
    const int disc = sky - header_height() + 6;
    const int sun_x = x + w * 4 / 5 - disc / 2;
    const int sun_y = y + sky - disc;
    fill(layer, x, y, w, sky, p.surface);
    gradient(layer, x, y, w, sky * 2 / 3, 0x292041, p.surface, LV_GRAD_DIR_VER);
    gradient(layer, sun_x, sun_y, disc, disc, 0xFFE0A0, 0xFF8599, LV_GRAD_DIR_VER, disc / 2);
    for (int i = 0; i < 3; ++i)
        fill(layer, sun_x, sun_y + disc / 2 + i * (disc / 9), disc, 1 + i, p.surface);
    // Pixel silhouettes, in proportional coordinates on all three panels.
    constexpr uint8_t skyline[] = {7, 12, 12, 6, 8, 18, 11, 6, 9, 5, 8, 15, 23, 16, 5, 9, 19, 13, 7, 10, 5, 11, 16, 8};
    constexpr int n = sizeof(skyline);
    for (int i = 0; i < n; ++i) {
        const int left = w * i / n, right = w * (i + 1) / n;
        const int roof = sky * skyline[i] / 100;
        fill(layer, x + left, y + sky - roof, right - left, roof, 0x33203F);
        if (skyline[i] >= 16) {
            fill(layer, x + left + 2, y + sky - roof - 2, (right - left) / 2, 2, 0x33203F);
            fill(layer, x + left + 3, y + sky - roof + 2, 2, 1, 0xB67489);
        }
    }
    fill(layer, x, y + sky, w, square() ? 3 : 2, p.first);
    fill(layer, x + 12, y + footer_top(), w - 24, 1, p.track);
}

lv_obj_t *label(lv_obj_t *parent, const lv_font_t *font, uint32_t rgb) {
    lv_obj_t *obj = lv_label_create(parent);
    lv_label_set_text_static(obj, "");
    lv_obj_set_style_text_font(obj, font, 0);
    lv_obj_set_style_text_color(obj, lv_color_hex(rgb), 0);
    lv_label_set_long_mode(obj, LV_LABEL_LONG_DOT);
    return obj;
}

void visible(lv_obj_t *obj, bool show) {
    if (show) lv_obj_remove_flag(obj, LV_OBJ_FLAG_HIDDEN);
    else lv_obj_add_flag(obj, LV_OBJ_FLAG_HIDDEN);
}

struct Meter {
    lv_obj_t *group, *name, *number, *reset, *gauge;
    int percent, tick_x;
    uint32_t color;
};

Meter meters[3];
lv_obj_t *mode_label, *pace_label, *notice_label, *summary[2];
int layout_count;

void draw_gauge(lv_event_t *event) {
    const Meter &m = *static_cast<Meter *>(lv_event_get_user_data(event));
    lv_layer_t *layer = lv_event_get_layer(event);
    lv_area_t area;
    lv_obj_get_coords(m.gauge, &area);
    const int x = area.x1, y = area.y1;
    const int w = lv_area_get_width(&area), h = lv_area_get_height(&area);
    const auto &p = colors();
    const int inset = office() ? 3 : 0;
    const int width = w - 2 * inset;
    const int filled = (width * m.percent + 50) / 100;
    fill(layer, x, y, w, h, p.track);
    if (office()) {
        bevel(layer, x, y, w, h, true);
        const int step = square() ? 12 : 9;
        for (int pos = 0; pos < filled; pos += step) {
            const int remaining = filled - pos;
            fill(layer, x + inset + pos, y + inset, remaining < step - 2 ? remaining : step - 2,
                 h - 2 * inset, m.color);
        }
    } else {
        fill(layer, x, y, filled, h, m.color);
    }
    if (m.tick_x >= 0) {
        const int tick = x + inset + m.tick_x;
        fill(layer, tick, y, 2, h, p.ink);
    }
}

lv_obj_t *plain_object(lv_obj_t *parent) {
    lv_obj_t *obj = lv_obj_create(parent);
    lv_obj_remove_style_all(obj);
    lv_obj_remove_flag(obj, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_remove_flag(obj, LV_OBJ_FLAG_CLICKABLE);
    return obj;
}

void position(lv_obj_t *obj, int x, int y, int width) {
    lv_obj_set_pos(obj, x, y);
    lv_obj_set_width(obj, width);
}

// Reflow only when the number of visible rows changes. A single limit on
// the square monitor leaves space for the same forecast and budget as Classic.
void layout(int count) {
    if (count == layout_count) return;
    layout_count = count;
    const bool big = square();
    const bool details = big && count == 1;
    const int margin = big ? 24 : 14;
    const int width = SCREEN_WIDTH - 2 * margin;
    const int top = (office() ? header_height() : sky_height()) + (big ? 12 : 4);
    const int bottom = footer_top() - (details ? 108 : 4);
    const int row_h = count ? (bottom - top) / count : 0;
    const bool compact = row_h < 65;
    const lv_font_t *number_font = big || count == 1 ? &font_ui_48 : compact ? &font_ui_20 : &font_ui_36;
    const lv_font_t *name_font = big ? &font_ui_24 : &font_ui_16;
    const int number_h = lv_font_get_line_height(number_font);
    const int reset_h = lv_font_get_line_height(big ? &font_ui_20 : &font_ui_12);
    const int gauge_h = office() ? (big ? 22 : 13) : (big ? 11 : 6);
    const int gap = big ? 5 : 2;
    const int number_w = big ? 145 : count == 1 ? 128 : compact ? 61 : 103;
    for (int i = 0; i < 3; ++i) {
        auto &m = meters[i];
        visible(m.group, i < count);
        if (i >= count) continue;
        lv_obj_set_pos(m.group, margin, top + i * row_h);
        lv_obj_set_size(m.group, width, row_h);
        int start = (row_h - number_h - gauge_h - reset_h - 2 * gap) / 2;
        if (start < 0) start = 0;
        lv_obj_set_style_text_font(m.number, number_font, 0);
        position(m.number, width - number_w, start, number_w);
        const int name_h = lv_font_get_line_height(name_font);
        position(m.name, 0, start + (number_h - name_h) / 2, width - number_w);
        lv_obj_set_height(m.name, name_h);
        const int bar_y = start + number_h + gap;
        lv_obj_set_pos(m.gauge, 0, bar_y);
        lv_obj_set_size(m.gauge, width, gauge_h);
        position(m.reset, 0, bar_y + gauge_h + gap, width);
    }
    for (int i = 0; i < 2; ++i) {
        visible(summary[i], details);
        if (details) position(summary[i], margin + i * (width / 2 + 4), bottom + 8, width / 2 - 4);
    }
    position(notice_label, margin, top + (bottom - top) / 4, width);
    visible(notice_label, count == 0);
}

struct Limit {
    const char *name;
    float fraction;
    time_t reset;
    uint32_t minutes;
};

Limit limit_at(const MonitorState &state, int index) {
    const auto &u = state.usage;
    if (u.row_count) {
        const char *title = u.row_title[index][0] ? u.row_title[index]
            : default_row_title_for_provider(state.provider, index);
        return {L_row_title(title), u.row_utilization[index], u.row_reset_epoch[index], u.row_window_minutes[index]};
    }
    if (index == 0)
        return {L(STR_SESSION), u.five_hour_utilization, u.five_hour_reset_epoch, u.five_hour_window_minutes};
    return {L(STR_WEEKLY), u.seven_day_utilization, u.seven_day_reset_epoch, u.seven_day_window_minutes};
}

} // namespace

lv_color_t ui_skin_header_ink() { return lv_color_hex(0xFFF8EE); }
lv_color_t ui_skin_text_ink() { return lv_color_hex(colors().ink); }

void ui_skin_create_backdrop(lv_obj_t *screen) {
    lv_obj_set_style_bg_color(screen, lv_color_hex(colors().background), 0);
    lv_obj_t *backdrop = plain_object(screen);
    lv_obj_set_size(backdrop, SCREEN_WIDTH, SCREEN_HEIGHT);
    lv_obj_add_event_cb(backdrop, draw_backdrop, LV_EVENT_DRAW_MAIN, nullptr);
}

void ui_skin_style_clock(lv_obj_t *screen, bool standby) {
    ui_skin_create_backdrop(screen);
    lv_obj_t *title = label(screen, square() ? &font_ui_24 : &font_ui_16, 0xFFF8EE);
    lv_label_set_text_static(title, standby ? "Standby" : g_language == LANG_DE ? "Uhr" : "Clock");
    lv_obj_align(title, LV_ALIGN_TOP_MID, 0, (header_height() - lv_font_get_line_height(lv_obj_get_style_text_font(title, LV_PART_MAIN))) / 2);
}

void ui_skin_create_limits(lv_obj_t *screen) {
    const auto &p = colors();
    layout_count = -1;
    for (auto &m : meters) {
        m = {};
        m.group = plain_object(screen);
        m.name = label(m.group, square() ? &font_ui_24 : &font_ui_16, p.ink);
        m.number = label(m.group, &font_ui_36, p.ink);
        lv_obj_set_style_text_align(m.number, LV_TEXT_ALIGN_RIGHT, 0);
        m.reset = label(m.group, square() ? &font_ui_20 : &font_ui_12, p.secondary);
        m.gauge = plain_object(m.group);
        m.tick_x = -1;
        lv_obj_add_event_cb(m.gauge, draw_gauge, LV_EVENT_DRAW_MAIN, &m);
    }
    const int inset = square() ? 24 : 14;
    const int footer_y = footer_top() + (square() ? 5 : 1);
    mode_label = label(screen, square() ? &font_ui_20 : &font_ui_12, p.secondary);
    position(mode_label, inset, footer_y, SCREEN_WIDTH / 2 - inset);
    pace_label = label(screen, square() ? &font_ui_16 : &font_ui_12, p.secondary);
    position(pace_label, SCREEN_WIDTH / 3, footer_y + (square() ? 2 : 0), SCREEN_WIDTH * 2 / 3 - inset);
    lv_obj_set_style_text_align(pace_label, LV_TEXT_ALIGN_RIGHT, 0);

    notice_label = label(screen, square() ? &font_ui_24 : &font_ui_16, p.ink);
    lv_label_set_long_mode(notice_label, LV_LABEL_LONG_WRAP);
    for (auto &s : summary) s = label(screen, &font_ui_16, p.ink);
}

void ui_skin_update_limits(const MonitorState &state) {
    const auto &u = state.usage;
    const auto &p = colors();
    const bool de = g_language == LANG_DE;
    const int count = u.valid ? (u.row_count ? (u.row_count > 3 ? 3 : u.row_count) : 2) : 0;
    layout(count);
    if (!count) {
        lv_label_set_text(notice_label, u.error[0] ? u.error : L(STR_WAITING));
        lv_obj_set_style_text_color(notice_label, lv_color_hex(u.notice_only ? p.ink : p.warning), 0);
        lv_label_set_text_static(mode_label, "");
        lv_label_set_text_static(pace_label, "");
        return;
    }

    lv_label_set_text_static(mode_label, u.shows_remaining ? (de ? "Verbleibend" : "Remaining") : (de ? "Verbraucht" : "Used"));
    char pace[64] = "";
    uint32_t longest = 0;
    for (int i = 0; i < count; ++i) {
        auto &m = meters[i];
        const Limit metric = limit_at(state, i);
        const float elapsed = window_elapsed(metric.reset, metric.minutes);
        const float used = used_fraction(metric.fraction, u.shows_remaining);
        const float marker = pace_position(elapsed, u.shows_remaining);
        const int width = SCREEN_WIDTH - 2 * (square() ? 24 : 14) - (office() ? 6 : 0);
        const int tick = marker < 0 ? -1 : (int)(marker * (width - 2) + 0.5f);
        const bool warning = (int)(used * 100 + 0.5f) >= 90;
        const uint32_t color = warning ? p.warning : (i % 2 ? p.second : p.first);
        const int percent = (int)(metric.fraction * 100 + 0.5f);
        const int bounded = percent < 0 ? 0 : percent > 100 ? 100 : percent;
        if (bounded != m.percent || tick != m.tick_x || color != m.color) {
            m.percent = bounded;
            m.tick_x = tick;
            m.color = color;
            lv_obj_invalidate(m.gauge);
        }
        lv_label_set_text(m.name, metric.name);
        char value[8];
        format_percentage(metric.fraction, value, sizeof(value));
        lv_label_set_text(m.number, value);
        char when[24], duration[32], reset[80];
        format_reset_short(metric.reset, when, sizeof(when));
        format_reset_compact(metric.reset, duration, sizeof(duration));
        if (metric.reset > 0) snprintf(reset, sizeof(reset), "Reset  %s  " LV_SYMBOL_BULLET "  %s", when, duration);
        else snprintf(reset, sizeof(reset), "Reset  --");
        lv_label_set_text(m.reset, reset);

        if (square() && metric.minutes > longest && elapsed >= 0) {
            longest = metric.minutes;
            snprintf(pace, sizeof(pace), "%s  " LV_SYMBOL_BULLET "  %d%% %s",
                     L(used <= elapsed ? STR_ON_PACE : STR_TOO_FAST), (int)(elapsed * 100 + 0.5f),
                     de ? "der Zeit" : "elapsed");
        }
        if (square() && count == 1) {
            const UsageSummary entries[] = {usage_forecast(used, elapsed, metric.minutes), usage_daily_budget(used, metric.reset)};
            for (int j = 0; j < 2; ++j) {
                char detail[112];
                snprintf(detail, sizeof(detail), "%s\n%s\n%s", L(j == 0 ? STR_FORECAST : STR_DAILY_BUDGET), entries[j].value, entries[j].caption);
                lv_label_set_text(summary[j], detail);
            }
        }
    }
    lv_label_set_text(pace_label, pace);
}
