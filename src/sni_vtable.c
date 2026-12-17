#define _GNU_SOURCE
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <systemd/sd-bus.h>

typedef void (*zita_sni_activate_cb)(void *userdata);

typedef struct zita_sni {
    sd_bus *bus;
    sd_bus_slot *vtable_slot;
    sd_bus_slot *watch_slot;
    const uint8_t *icon_argb_be;
    int32_t icon_width;
    int32_t icon_height;
    const char *tooltip_desc;
    zita_sni_activate_cb on_activate;
    void *userdata;
} zita_sni_t;

static void register_with_watcher(zita_sni_t *sni) {
    if (!sni || !sni->bus) return;
    /* Asynchronous call so startup never blocks if StatusNotifierWatcher is absent. */
    (void)sd_bus_call_method_async(
        sni->bus,
        NULL,
        "org.kde.StatusNotifierWatcher",
        "/StatusNotifierWatcher",
        "org.kde.StatusNotifierWatcher",
        "RegisterStatusNotifierItem",
        NULL,
        NULL,
        "s",
        "/StatusNotifierItem"
    );
}

static int on_name_owner_changed(sd_bus_message *m, void *userdata, sd_bus_error *ret_error) {
    (void)ret_error;
    zita_sni_t *sni = (zita_sni_t *)userdata;
    const char *name = NULL;
    const char *old_owner = NULL;
    const char *new_owner = NULL;
    if (sd_bus_message_read(m, "sss", &name, &old_owner, &new_owner) < 0) {
        return 0;
    }
    if (name && strcmp(name, "org.kde.StatusNotifierWatcher") == 0 && new_owner && new_owner[0] != '\0') {
        register_with_watcher(sni);
    }
    return 0;
}

static int prop_category(sd_bus *bus, const char *path, const char *iface, const char *prop,
                         sd_bus_message *reply, void *userdata, sd_bus_error *err) {
    (void)bus; (void)path; (void)iface; (void)prop; (void)userdata; (void)err;
    return sd_bus_message_append(reply, "s", "ApplicationStatus");
}

static int prop_id(sd_bus *bus, const char *path, const char *iface, const char *prop,
                   sd_bus_message *reply, void *userdata, sd_bus_error *err) {
    (void)bus; (void)path; (void)iface; (void)prop; (void)userdata; (void)err;
    return sd_bus_message_append(reply, "s", "zita");
}

static int prop_title(sd_bus *bus, const char *path, const char *iface, const char *prop,
                      sd_bus_message *reply, void *userdata, sd_bus_error *err) {
    (void)bus; (void)path; (void)iface; (void)prop; (void)userdata; (void)err;
    return sd_bus_message_append(reply, "s", "Zita IME");
}

static int prop_status(sd_bus *bus, const char *path, const char *iface, const char *prop,
                       sd_bus_message *reply, void *userdata, sd_bus_error *err) {
    (void)bus; (void)path; (void)iface; (void)prop; (void)userdata; (void)err;
    return sd_bus_message_append(reply, "s", "Active");
}

static int prop_item_is_menu(sd_bus *bus, const char *path, const char *iface, const char *prop,
                             sd_bus_message *reply, void *userdata, sd_bus_error *err) {
    (void)bus; (void)path; (void)iface; (void)prop; (void)userdata; (void)err;
    int b = 0;
    return sd_bus_message_append(reply, "b", b);
}

static int prop_icon_name(sd_bus *bus, const char *path, const char *iface, const char *prop,
                          sd_bus_message *reply, void *userdata, sd_bus_error *err) {
    (void)bus; (void)path; (void)iface; (void)prop; (void)userdata; (void)err;
    return sd_bus_message_append(reply, "s", "");
}

static int prop_icon_pixmap(sd_bus *bus, const char *path, const char *iface, const char *prop,
                            sd_bus_message *reply, void *userdata, sd_bus_error *err) {
    (void)bus; (void)path; (void)iface; (void)prop; (void)err;
    zita_sni_t *sni = (zita_sni_t *)userdata;
    int r = sd_bus_message_open_container(reply, 'a', "(iiay)");
    if (r < 0) return r;

    if (sni->icon_argb_be && sni->icon_width > 0 && sni->icon_height > 0) {
        r = sd_bus_message_open_container(reply, 'r', "iiay");
        if (r < 0) return r;
        r = sd_bus_message_append(reply, "ii", sni->icon_width, sni->icon_height);
        if (r < 0) return r;
        size_t nbytes = (size_t)sni->icon_width * (size_t)sni->icon_height * 4;
        r = sd_bus_message_append_array(reply, 'y', sni->icon_argb_be, nbytes);
        if (r < 0) return r;
        r = sd_bus_message_close_container(reply);
        if (r < 0) return r;
    }

    return sd_bus_message_close_container(reply);
}

static int prop_tooltip(sd_bus *bus, const char *path, const char *iface, const char *prop,
                        sd_bus_message *reply, void *userdata, sd_bus_error *err) {
    (void)bus; (void)path; (void)iface; (void)prop; (void)err;
    zita_sni_t *sni = (zita_sni_t *)userdata;
    const char *desc = sni->tooltip_desc ? sni->tooltip_desc : "";
    int r = sd_bus_message_open_container(reply, 'r', "sa(iiay)ss");
    if (r < 0) return r;
    r = sd_bus_message_append(reply, "s", "");
    if (r < 0) return r;
    r = sd_bus_message_open_container(reply, 'a', "(iiay)");
    if (r < 0) return r;
    r = sd_bus_message_close_container(reply);
    if (r < 0) return r;
    r = sd_bus_message_append(reply, "ss", "Zita IME", desc);
    if (r < 0) return r;
    return sd_bus_message_close_container(reply);
}

static int method_activate(sd_bus_message *m, void *userdata, sd_bus_error *err) {
    (void)err;
    zita_sni_t *sni = (zita_sni_t *)userdata;
    int32_t x = 0, y = 0;
    (void)sd_bus_message_read(m, "ii", &x, &y);
    if (sni->on_activate) {
        sni->on_activate(sni->userdata);
    }
    return sd_bus_reply_method_return(m, "");
}

static int method_noop(sd_bus_message *m, void *userdata, sd_bus_error *err) {
    (void)userdata; (void)err;
    return sd_bus_reply_method_return(m, "");
}

static const sd_bus_vtable sni_vtable[] = {
    SD_BUS_VTABLE_START(0),
    SD_BUS_PROPERTY("Category", "s", prop_category, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Id", "s", prop_id, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Title", "s", prop_title, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("Status", "s", prop_status, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("ItemIsMenu", "b", prop_item_is_menu, 0, SD_BUS_VTABLE_PROPERTY_CONST),
    SD_BUS_PROPERTY("IconName", "s", prop_icon_name, 0, 0),
    SD_BUS_PROPERTY("IconPixmap", "a(iiay)", prop_icon_pixmap, 0, 0),
    SD_BUS_PROPERTY("ToolTip", "(sa(iiay)ss)", prop_tooltip, 0, 0),
    SD_BUS_METHOD("Activate", "ii", "", method_activate, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("SecondaryActivate", "ii", "", method_noop, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("ContextMenu", "ii", "", method_noop, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("Scroll", "is", "", method_noop, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_SIGNAL("NewIcon", "", 0),
    SD_BUS_SIGNAL("NewToolTip", "", 0),
    SD_BUS_VTABLE_END,
};

zita_sni_t *zita_sni_init(
    const uint8_t *icon_argb_be,
    int32_t icon_width,
    int32_t icon_height,
    const char *tooltip_desc,
    zita_sni_activate_cb on_activate,
    void *userdata
) {
    zita_sni_t *sni = (zita_sni_t *)calloc(1, sizeof(zita_sni_t));
    if (!sni) return NULL;

    sni->icon_argb_be = icon_argb_be;
    sni->icon_width = icon_width;
    sni->icon_height = icon_height;
    sni->tooltip_desc = tooltip_desc;
    sni->on_activate = on_activate;
    sni->userdata = userdata;

    int r = sd_bus_open_user(&sni->bus);
    if (r < 0) {
        free(sni);
        return NULL;
    }

    r = sd_bus_add_object_vtable(
        sni->bus,
        &sni->vtable_slot,
        "/StatusNotifierItem",
        "org.kde.StatusNotifierItem",
        sni_vtable,
        sni
    );
    if (r < 0) {
        sd_bus_unref(sni->bus);
        free(sni);
        return NULL;
    }

    (void)sd_bus_match_signal(
        sni->bus,
        &sni->watch_slot,
        "org.freedesktop.DBus",
        "/org/freedesktop/DBus",
        "org.freedesktop.DBus",
        "NameOwnerChanged",
        on_name_owner_changed,
        sni
    );

    register_with_watcher(sni);
    (void)sd_bus_flush(sni->bus);
    return sni;
}

int zita_sni_get_fd(zita_sni_t *sni) {
    if (!sni || !sni->bus) return -1;
    return sd_bus_get_fd(sni->bus);
}

void zita_sni_process(zita_sni_t *sni) {
    if (!sni || !sni->bus) return;
    while (sd_bus_process(sni->bus, NULL) > 0) {}
    (void)sd_bus_flush(sni->bus);
}

void zita_sni_update(
    zita_sni_t *sni,
    const uint8_t *icon_argb_be,
    int32_t icon_width,
    int32_t icon_height,
    const char *tooltip_desc
) {
    if (!sni || !sni->bus) return;
    sni->icon_argb_be = icon_argb_be;
    sni->icon_width = icon_width;
    sni->icon_height = icon_height;
    sni->tooltip_desc = tooltip_desc;

    (void)sd_bus_emit_signal(sni->bus, "/StatusNotifierItem", "org.kde.StatusNotifierItem", "NewIcon", "");
    (void)sd_bus_emit_signal(sni->bus, "/StatusNotifierItem", "org.kde.StatusNotifierItem", "NewToolTip", "");
    (void)sd_bus_flush(sni->bus);
}

void zita_sni_fini(zita_sni_t *sni) {
    if (!sni) return;
    if (sni->watch_slot) sd_bus_slot_unref(sni->watch_slot);
    if (sni->vtable_slot) sd_bus_slot_unref(sni->vtable_slot);
    if (sni->bus) sd_bus_flush_close_unref(sni->bus);
    free(sni);
}
