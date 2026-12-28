/* lumen-idle: what lumen-power needs of a Wayland compositor, that Python
   can't ask for itself: whether somebody is there (ext-idle-notify), the
   monitors' power (wlr-output-power-management) and a black screen
   (layer-shell).

   It reads commands from its standard input, one in each line:

   watch ID MS...   tell when nobody touched anything for MS milliseconds;
                    these take the place of the ones before
   blank            cover the monitors in black, without a pointer
   dark             turn them off

   and writes: "ready" once, "idle ID MS" when that time went by, "active ID
   MS" when somebody is there again.

   Nobody has to tell it to undo the last two: it does as soon as somebody is
   there, or for another watch, and does neither if somebody came meanwhile.
   It ends when its input does. Then the black goes with it, and monitors
   that are off come on when somebody touches something: the compositor sees
   to that. Exits with 3 without a compositor, or once that is gone, and with
   4 if that one can't tell when nobody is there. */

#define _GNU_SOURCE
#include <errno.h>
#include <poll.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include <wayland-client.h>

#include "ext-idle-notify-v1-client-protocol.h"
#include "wlr-layer-shell-unstable-v1-client-protocol.h"
#include "wlr-output-power-management-unstable-v1-client-protocol.h"

#define MAX_WATCHES 8

enum { GONE = 3, NO_IDLE = 4 };

typedef struct {
    struct wl_list link;
    uint32_t name;
    struct wl_output *wl;
    /* its black cover, or NULL */
    struct wl_surface *surface;
    struct zwlr_layer_surface_v1 *layer;
    struct zwlr_output_power_v1 *power; /* only during a command */
} Output;

typedef struct {
    struct ext_idle_notification_v1 *wl;
    uint32_t ms;
    bool idle;
} Watch;

static struct wl_display *display;
static struct wl_compositor *compositor;
static struct wl_shm *shm;
static struct wl_seat *seat;
static struct wl_pointer *pointer;
static struct ext_idle_notifier_v1 *notifier;
static struct zwlr_output_power_manager_v1 *powers;
static struct zwlr_layer_shell_v1 *layers;
static struct wl_list outputs;
static Watch watches[MAX_WATCHES];
static char watch_id[32];
static bool blank, dark;
static bool wake;               /* undo them */

static void gone(void)
{
    fprintf(stderr, "lumen-idle: no compositor\n");
    exit(GONE);
}

/* whether somebody is there */

static void idled(void *data, struct ext_idle_notification_v1 *n)
{
    ((Watch*)data)->idle = true;
    printf("idle %s %u\n", watch_id, ((Watch*)data)->ms);
}
static void resumed(void *data, struct ext_idle_notification_v1 *n)
{
    ((Watch*)data)->idle = false;
    wake = true;
    printf("active %s %u\n", watch_id, ((Watch*)data)->ms);
}
static const struct ext_idle_notification_v1_listener watch_listener = {
    idled, resumed
};

static bool nobody(void)
{
    for (int i = 0; i < MAX_WATCHES; ++i)
        if (watches[i].idle) return true;
    return false;
}

static void watch(char *times)
{
    char *word = strsep(&times, " ");
    int i;

    snprintf(watch_id, sizeof(watch_id), "%s", word ? word : "");
    wake = true;
    for (i = 0; i < MAX_WATCHES; ++i)
        if (watches[i].wl) {
            ext_idle_notification_v1_destroy(watches[i].wl);
            watches[i].wl = NULL;
            watches[i].idle = false;
        }
    for (i = 0; i < MAX_WATCHES && (word = strsep(&times, " ")); ++i) {
        const unsigned long ms = strtoul(word, NULL, 10);

        /* none is a time of 0, which would be idle at once */
        if (!ms || ms > UINT32_MAX) continue;
        watches[i].ms = ms;
        watches[i].wl =
            ext_idle_notifier_v1_get_idle_notification(notifier, ms, seat);
        ext_idle_notification_v1_add_listener(watches[i].wl, &watch_listener,
                                              &watches[i]);
    }
}

/* the monitors' power */

static void power_mode(void *data, struct zwlr_output_power_v1 *p,
                       uint32_t mode) {}
static void power_failed(void *data, struct zwlr_output_power_v1 *p)
{
    fprintf(stderr, "lumen-idle: another program has a monitor's power\n");
}
static const struct zwlr_output_power_v1_listener power_listener = {
    power_mode, power_failed
};

static void power(bool on)
{
    Output *o;

    dark = !on;
    if (!powers) return;
    wl_list_for_each(o, &outputs, link) {
        o->power = zwlr_output_power_manager_v1_get_output_power(powers,
                                                                 o->wl);
        zwlr_output_power_v1_add_listener(o->power, &power_listener, NULL);
        zwlr_output_power_v1_set_mode(o->power, on ?
                                      ZWLR_OUTPUT_POWER_V1_MODE_ON :
                                      ZWLR_OUTPUT_POWER_V1_MODE_OFF);
    }
    if (wl_display_roundtrip(display) < 0) gone();
    /* only one client can have it, and others may want to */
    wl_list_for_each(o, &outputs, link) {
        if (o->power) zwlr_output_power_v1_destroy(o->power);
        o->power = NULL;
    }
}

/* the black screen */

static void uncover(Output *o)
{
    if (!o->layer) return;
    zwlr_layer_surface_v1_destroy(o->layer);
    wl_surface_destroy(o->surface);
    o->layer = NULL;
    o->surface = NULL;
}

static void layer_configure(void *data, struct zwlr_layer_surface_v1 *l,
                            uint32_t serial, uint32_t w, uint32_t h)
{
    Output *o = data;
    const size_t size = (size_t)w * h * 4;
    int fd = memfd_create("lumen-idle", MFD_CLOEXEC);
    struct wl_shm_pool *pool;
    struct wl_buffer *b;

    zwlr_layer_surface_v1_ack_configure(l, serial);
    /* a new file is all zeros: black */
    if (size && size <= INT32_MAX && fd >= 0 && !ftruncate(fd, size)) {
        pool = wl_shm_create_pool(shm, fd, size);
        b = wl_shm_pool_create_buffer(pool, 0, w, h, w * 4,
                                      WL_SHM_FORMAT_XRGB8888);
        wl_shm_pool_destroy(pool);
        wl_surface_attach(o->surface, b, 0, 0);
        wl_surface_damage(o->surface, 0, 0, w, h);
        wl_surface_commit(o->surface);
        wl_buffer_destroy(b);
    }
    if (fd >= 0) close(fd);
}
static void layer_closed(void *data, struct zwlr_layer_surface_v1 *l)
{
    uncover(data);
}
static const struct zwlr_layer_surface_v1_listener layer_listener = {
    layer_configure, layer_closed
};

static void cover(Output *o)
{
    if (o->layer || !layers || !compositor || !shm) return;
    o->surface = wl_compositor_create_surface(compositor);
    o->layer = zwlr_layer_shell_v1_get_layer_surface(layers, o->surface,
        o->wl, ZWLR_LAYER_SHELL_V1_LAYER_OVERLAY, "lumen-blank");
    zwlr_layer_surface_v1_add_listener(o->layer, &layer_listener, o);
    zwlr_layer_surface_v1_set_anchor(o->layer,
        ZWLR_LAYER_SURFACE_V1_ANCHOR_TOP | ZWLR_LAYER_SURFACE_V1_ANCHOR_LEFT |
        ZWLR_LAYER_SURFACE_V1_ANCHOR_RIGHT |
        ZWLR_LAYER_SURFACE_V1_ANCHOR_BOTTOM);
    /* over the panels too */
    zwlr_layer_surface_v1_set_exclusive_zone(o->layer, -1);
    wl_surface_commit(o->surface);
}

static void set_blank(bool on)
{
    Output *o;

    blank = on;
    wl_list_for_each(o, &outputs, link)
        if (on) cover(o);
        else uncover(o);
}

/* the pointer is hidden over the black, and a click there is only that */
static void ptr_enter(void *data, struct wl_pointer *p, uint32_t serial,
                      struct wl_surface *s, wl_fixed_t x, wl_fixed_t y)
{
    wl_pointer_set_cursor(p, serial, NULL, 0, 0);
}
static void ptr_leave(void *data, struct wl_pointer *p, uint32_t serial,
                      struct wl_surface *s) {}
static void ptr_motion(void *data, struct wl_pointer *p, uint32_t time,
                       wl_fixed_t x, wl_fixed_t y) {}
static void ptr_button(void *data, struct wl_pointer *p, uint32_t serial,
                       uint32_t time, uint32_t button, uint32_t state) {}
static void ptr_axis(void *data, struct wl_pointer *p, uint32_t time,
                     uint32_t axis, wl_fixed_t value) {}
static const struct wl_pointer_listener ptr_listener = {
    .enter = ptr_enter, .leave = ptr_leave, .motion = ptr_motion,
    .button = ptr_button, .axis = ptr_axis
};

static void seat_caps(void *data, struct wl_seat *s, uint32_t caps)
{
    if (pointer || !(caps & WL_SEAT_CAPABILITY_POINTER)) return;
    pointer = wl_seat_get_pointer(s);
    wl_pointer_add_listener(pointer, &ptr_listener, NULL);
}
static const struct wl_seat_listener seat_listener = {
    .capabilities = seat_caps
};

/* what there is */

static void global(void *data, struct wl_registry *r, uint32_t name,
                   const char *interface, uint32_t version)
{
    if (!strcmp(interface, wl_compositor_interface.name))
        compositor = wl_registry_bind(r, name, &wl_compositor_interface, 1);
    else if (!strcmp(interface, wl_shm_interface.name))
        shm = wl_registry_bind(r, name, &wl_shm_interface, 1);
    else if (!strcmp(interface, wl_seat_interface.name) && !seat) {
        seat = wl_registry_bind(r, name, &wl_seat_interface, 1);
        wl_seat_add_listener(seat, &seat_listener, NULL);
    } else if (!strcmp(interface, ext_idle_notifier_v1_interface.name))
        notifier = wl_registry_bind(r, name, &ext_idle_notifier_v1_interface,
                                    1);
    else if (!strcmp(interface, zwlr_output_power_manager_v1_interface.name))
        powers = wl_registry_bind(r, name,
                                  &zwlr_output_power_manager_v1_interface, 1);
    else if (!strcmp(interface, zwlr_layer_shell_v1_interface.name))
        layers = wl_registry_bind(r, name, &zwlr_layer_shell_v1_interface, 1);
    else if (!strcmp(interface, wl_output_interface.name)) {
        Output *o = calloc(1, sizeof(*o));

        if (!o) abort();
        o->name = name;
        o->wl = wl_registry_bind(r, name, &wl_output_interface, 1);
        wl_list_insert(&outputs, &o->link);
        if (blank) cover(o);
    }
}
static void global_remove(void *data, struct wl_registry *r, uint32_t name)
{
    Output *o, *next;

    wl_list_for_each_safe(o, next, &outputs, link)
        if (o->name == name) {
            uncover(o);
            if (o->power) zwlr_output_power_v1_destroy(o->power);
            wl_output_destroy(o->wl);
            wl_list_remove(&o->link);
            free(o);
        }
}
static const struct wl_registry_listener registry_listener = {
    global, global_remove
};

/* the commands */

static void command(char *line)
{
    char *what = strsep(&line, " ");

    if (!strcmp(what, "watch")) watch(line);
    /* asked for when nobody was there, but somebody may be by now */
    else if (!nobody()) return;
    else if (!strcmp(what, "blank")) set_blank(true);
    else if (!strcmp(what, "dark")) power(false);
}

/*! Does the commands that came; false when there won't be more. */
static bool commands(void)
{
    static char text[1024];
    static size_t used;
    const ssize_t n = read(0, text + used, sizeof(text) - 1 - used);
    char *line = text, *end;

    if (n < 0 && errno == EINTR) return true;
    if (n <= 0) return false;
    used += n;
    text[used] = '\0';
    while ((end = strchr(line, '\n'))) {
        *end = '\0';
        command(line);
        line = end + 1;
    }
    used = strlen(line);
    memmove(text, line, used + 1);
    return used < sizeof(text) - 1;
}

int main(void)
{
    struct pollfd fds[2] = { { .events = POLLIN }, { .events = POLLIN } };

    setvbuf(stdout, NULL, _IOLBF, 0);
    wl_list_init(&outputs);
    if (!(display = wl_display_connect(NULL))) gone();
    wl_registry_add_listener(wl_display_get_registry(display),
                             &registry_listener, NULL);
    if (wl_display_roundtrip(display) < 0) gone();
    if (!notifier || !seat) {
        fprintf(stderr, "lumen-idle: the compositor has no idle "
                "notifications\n");
        return NO_IDLE;
    }
    if (!powers)
        fprintf(stderr, "lumen-idle: the compositor can't turn monitors "
                "off\n");
    printf("ready\n");

    fds[0].fd = 0;
    fds[1].fd = wl_display_get_fd(display);
    for (;;) {
        if (wl_display_dispatch_pending(display) < 0) gone();
        if (wake) {
            wake = false;
            if (blank) set_blank(false);
            if (dark) power(true);
            /* that may have heard more */
            continue;
        }
        if (wl_display_flush(display) < 0 && errno != EAGAIN) gone();
        if (poll(fds, 2, -1) < 0) {
            if (errno == EINTR) continue;
            return 1;
        }
        if (fds[1].revents && wl_display_dispatch(display) < 0) gone();
        if (fds[0].revents && !commands()) break;
    }
    wl_display_disconnect(display);
    return 0;
}
