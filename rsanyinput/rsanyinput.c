// libRSAnyInput.dylib
// Lets Rocksmith 2014 (macOS) use any CoreAudio input device, not only USB /
// Real Tone Cable devices. Loaded by the game executable at launch.
//
// Standalone audio fix: no dependency on any other mod. If another mod's dylib
// (e.g. libRSBypass.dylib) is also loaded by the executable, the two coexist;
// this library neither requires nor touches it.
//
// Config: RSAnyInput.ini in the game folder (next to Rocksmith.ini).
// Log:    ~/Library/Logs/RSAnyInput.log
#include <CoreAudio/CoreAudio.h>
#include <AudioToolbox/AudioToolbox.h>
#include <IOKit/IOKitLib.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach-o/dyld.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>
#include <libgen.h>
#include <limits.h>
#include <math.h>
#include <stddef.h>

#define RTC_NAME "Rocksmith USB Guitar Adapter"

// ---------------------------------------------------------------- config
static struct {
    int  enabled;          // master switch for all spoofing
    int  trace;            // 0 = off, 1 = audio device queries, 2 = everything
    char device[256];      // substring of the input device name; empty = system default input
    int  spoof_transport;  // report the chosen device as USB
    int  spoof_name;       // report the chosen device as "Rocksmith USB Guitar Adapter"
    int  device_first;     // put the chosen device first in the device list
    int  hide_others;      // report other input devices as non-USB so they are not picked
    int  sample_rate;      // set the chosen device to this rate at startup (0 = leave as is)
    int  resampler;        // 1 = Apple AudioConverter (high quality), 0 = Hermite (fallback)
    char output[256];      // substring of the output device name for the game; empty = system default output
    int  input_channel;    // 1-based input channel given to the game as mono; 0 = all channels
    int  fallback_default; // when no external interface: 0 = stay silent, 1 = use system default input
} cfg = { 1, 1, "", 1, 1, 1, 1, 48000, 1, "", 0, 0 };

static FILE *g_log;
static long g_logged;
static pthread_mutex_t g_mx = PTHREAD_MUTEX_INITIALIZER;

static void lg(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void lg(const char *fmt, ...) {
    pthread_mutex_lock(&g_mx);
    if (!g_log) {
        char p[PATH_MAX];
        if (getenv("RSANYINPUT_LOG")) strlcpy(p, getenv("RSANYINPUT_LOG"), sizeof p);   // for tests
        else snprintf(p, sizeof p, "%s/Library/Logs/RSAnyInput.log", getenv("HOME") ? getenv("HOME") : "/tmp");
        g_log = fopen(p, "w");
    }
    if (g_log && g_logged < 200000) {
        g_logged++;
        va_list ap; va_start(ap, fmt); vfprintf(g_log, fmt, ap); va_end(ap);
        fputc('\n', g_log); fflush(g_log);
    }
    pthread_mutex_unlock(&g_mx);
}
#define TR(lvl, ...) do { if (cfg.trace >= (lvl)) lg(__VA_ARGS__); } while (0)

static char *trim(char *s) {
    while (*s == ' ' || *s == '\t') s++;
    char *e = s + strlen(s);
    while (e > s && (e[-1] == ' ' || e[-1] == '\t' || e[-1] == '\r' || e[-1] == '\n')) *--e = 0;
    return s;
}

static void load_config(void) {
    char exe[PATH_MAX]; uint32_t n = sizeof exe;
    if (_NSGetExecutablePath(exe, &n) != 0) return;
    char real[PATH_MAX]; if (!realpath(exe, real)) strlcpy(real, exe, sizeof real);
    // .../Rocksmith2014/Rocksmith2014.app/Contents/MacOS/Rocksmith2014 -> .../Rocksmith2014
    char *p = real;
    for (int i = 0; i < 4; i++) { char *s = strrchr(p, '/'); if (s) *s = 0; }
    char ini[PATH_MAX]; snprintf(ini, sizeof ini, "%s/RSAnyInput.ini", p);
    if (getenv("RSANYINPUT_INI")) strlcpy(ini, getenv("RSANYINPUT_INI"), sizeof ini);       // for tests
    FILE *f = fopen(ini, "r");
    if (!f) { lg("config: %s not found, using defaults", ini); return; }
    char line[512];
    while (fgets(line, sizeof line, f)) {
        char *l = trim(line);
        if (!*l || *l == '#' || *l == ';' || *l == '[') continue;
        char *eq = strchr(l, '='); if (!eq) continue;
        *eq = 0; char *k = trim(l), *v = trim(eq + 1);
        int iv = atoi(v);
        if (!strcasecmp(k, "Enabled")) cfg.enabled = iv;
        else if (!strcasecmp(k, "Trace")) cfg.trace = iv;
        else if (!strcasecmp(k, "Device")) strlcpy(cfg.device, v, sizeof cfg.device);
        else if (!strcasecmp(k, "SpoofTransport")) cfg.spoof_transport = iv;
        else if (!strcasecmp(k, "SpoofName")) cfg.spoof_name = iv;
        else if (!strcasecmp(k, "DeviceFirst")) cfg.device_first = iv;
        else if (!strcasecmp(k, "HideOtherInputs")) cfg.hide_others = iv;
        else if (!strcasecmp(k, "SampleRate")) cfg.sample_rate = iv;
        else if (!strcasecmp(k, "InputChannel")) cfg.input_channel = iv < 0 ? 0 : iv;
        else if (!strcasecmp(k, "OutputDevice")) strlcpy(cfg.output, v, sizeof cfg.output);
        else if (!strcasecmp(k, "Resampler")) cfg.resampler = strcasecmp(v, "hermite") != 0;
        else if (!strcasecmp(k, "Fallback")) cfg.fallback_default = (*v == 'd' || *v == 'D' || *v == '1' || *v == 'p' || *v == 'P');
    }
    fclose(f);
    lg("config: %s Enabled=%d Trace=%d Device='%s' SpoofTransport=%d SpoofName=%d DeviceFirst=%d HideOtherInputs=%d SampleRate=%d",
       ini, cfg.enabled, cfg.trace, cfg.device, cfg.spoof_transport, cfg.spoof_name, cfg.device_first, cfg.hide_others, cfg.sample_rate);
    lg("config: Resampler=%s OutputDevice='%s' InputChannel=%d Fallback=%s", cfg.resampler ? "apple" : "hermite", cfg.output, cfg.input_channel, cfg.fallback_default ? "default" : "silent");
}

// ---------------------------------------------------------------- helpers
// Calls from inside this image are not interposed, so these reach the real CoreAudio.
static void fcc(UInt32 v, char out[5]) {
    for (int i = 0; i < 4; i++) { char c = (v >> (24 - 8 * i)) & 0xff; out[i] = (c < 32 || c > 126) ? '?' : c; }
    out[4] = 0;
}

static int dev_name(AudioObjectID d, char *buf, size_t n) {
    AudioObjectPropertyAddress a = { kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    CFStringRef s = NULL; UInt32 sz = sizeof s;
    buf[0] = 0;
    if (AudioObjectGetPropertyData(d, &a, 0, NULL, &sz, &s) != 0 || !s) return 0;
    CFStringGetCString(s, buf, n, kCFStringEncodingUTF8); CFRelease(s);
    return 1;
}

static UInt32 input_channels(AudioObjectID d) {
    AudioObjectPropertyAddress a = { kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyScopeInput, kAudioObjectPropertyElementMain };
    UInt32 sz = 0;
    if (AudioObjectGetPropertyDataSize(d, &a, 0, NULL, &sz) != 0 || sz == 0) return 0;
    AudioBufferList *bl = malloc(sz); UInt32 ch = 0;
    if (bl && AudioObjectGetPropertyData(d, &a, 0, NULL, &sz, bl) == 0)
        for (UInt32 i = 0; i < bl->mNumberBuffers; i++) ch += bl->mBuffers[i].mNumberChannels;
    free(bl);
    return ch;
}

static void (*g_rs_dev_reset)(AudioObjectID);

static int is_device(AudioObjectID d) {
    AudioObjectPropertyAddress a = { kAudioObjectPropertyClass, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    AudioClassID c = 0; UInt32 sz = sizeof c;
    if (AudioObjectGetPropertyData(d, &a, 0, NULL, &sz, &c) != 0) return 0;
    return c == kAudioDeviceClassID || c == kAudioAggregateDeviceClassID || c == kAudioSubDeviceClassID;
}

static int dev_uid(AudioObjectID d, char *buf, size_t n) {
    AudioObjectPropertyAddress a = { kAudioDevicePropertyDeviceUID, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    CFStringRef s = NULL; UInt32 sz = sizeof s;
    buf[0] = 0;
    if (AudioObjectGetPropertyData(d, &a, 0, NULL, &sz, &s) != 0 || !s) return 0;
    CFStringGetCString(s, buf, n, kCFStringEncodingUTF8); CFRelease(s);
    return buf[0] != 0;
}

// Find an input device by UID (exact) or by name (substring). Returns 0 if none.
static AudioObjectID find_input(const char *uid, const char *name) {
    AudioObjectPropertyAddress a = { kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    UInt32 sz = 0; AudioObjectID found = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &a, 0, NULL, &sz) != 0 || !sz) return 0;
    AudioObjectID *ids = malloc(sz);
    if (ids && AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, &sz, ids) == 0)
        for (UInt32 i = 0; i < sz / sizeof *ids && !found; i++) {
            char buf[512];
            int match = uid ? (dev_uid(ids[i], buf, sizeof buf) && !strcmp(buf, uid))
                            : (dev_name(ids[i], buf, sizeof buf) && strcasestr(buf, name) != NULL);
            if (match && input_channels(ids[i]) > 0) found = ids[i];
        }
    free(ids);
    return found;
}

static UInt32 dev_transport(AudioObjectID d) {
    AudioObjectPropertyAddress a = { kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    UInt32 t = 0, sz = sizeof t;
    if (AudioObjectGetPropertyData(d, &a, 0, NULL, &sz, &t) != 0) return 0;
    return t;
}

// Auto-pick the guitar interface when no Device= is configured: an *external*
// input device, USB preferred, skipping the built-in mic, virtual devices
// (Teams, BlackHole, Soundflower) and aggregates. Returns 0 if none is present.
// True only for transports that are real external audio interfaces. This is an
// allow-list on purpose: everything else is rejected, so the auto-detection can
// never pick the built-in mic, the headphone-jack mic (built-in), AirPods or any
// Bluetooth headset mic, virtual devices or aggregates. USB covers almost every
// guitar interface; the others are pro/legacy interfaces.
static int is_external_interface(UInt32 tr) {
    return tr == kAudioDeviceTransportTypeUSB
        || tr == kAudioDeviceTransportTypeThunderbolt
        || tr == kAudioDeviceTransportTypeFireWire
        || tr == kAudioDeviceTransportTypePCI
        || tr == kAudioDeviceTransportTypeAVB;
}

static AudioObjectID auto_detect_input(void) {
    AudioObjectPropertyAddress a = { kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    UInt32 sz = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &a, 0, NULL, &sz) != 0 || !sz) return 0;
    AudioObjectID *ids = malloc(sz);
    AudioObjectID best = 0; int best_score = -1;
    if (ids && AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, &sz, ids) == 0)
        for (UInt32 i = 0; i < sz / sizeof *ids; i++) {
            AudioObjectID d = ids[i];
            if (input_channels(d) == 0) continue;                 // outputs-only: skip
            UInt32 tr = dev_transport(d);
            if (!is_external_interface(tr)) continue;             // not a real external interface: skip
            int score = (tr == kAudioDeviceTransportTypeUSB) ? 2 : 1;  // USB first, other external next
            if (score > best_score) { best_score = score; best = d; }  // first of the best score wins (stable)
        }
    free(ids);
    return best;
}

static UInt32 output_channels(AudioObjectID d) {
    AudioObjectPropertyAddress a = { kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyScopeOutput, kAudioObjectPropertyElementMain };
    UInt32 sz = 0, ch = 0;
    if (AudioObjectGetPropertyDataSize(d, &a, 0, NULL, &sz) != 0 || !sz) return 0;
    AudioBufferList *bl = malloc(sz);
    if (bl && AudioObjectGetPropertyData(d, &a, 0, NULL, &sz, bl) == 0)
        for (UInt32 i = 0; i < bl->mNumberBuffers; i++) ch += bl->mBuffers[i].mNumberChannels;
    free(bl);
    return ch;
}

// Output device chosen in the config (by name substring), 0 = not configured / not connected.
static AudioObjectID chosen_output(void) {
    if (!cfg.output[0]) return 0;
    AudioObjectPropertyAddress a = { kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    UInt32 sz = 0; AudioObjectID found = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &a, 0, NULL, &sz) != 0 || !sz) return 0;
    AudioObjectID *ids = malloc(sz);
    if (ids && AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, &sz, ids) == 0)
        for (UInt32 i = 0; i < sz / sizeof *ids && !found; i++) {
            char nm[256];
            if (dev_name(ids[i], nm, sizeof nm) && strcasestr(nm, cfg.output) && output_channels(ids[i]) > 0) found = ids[i];
        }
    free(ids);
    return found;
}

// The input device the game should treat as the Real Tone Cable.
// The chosen device is locked by its UID: while it is present, no other device
// takes its place (that made the game see two cables), and a brief unplug/replug
// with the same UID is recognised again. Only if it stays gone for more than 3 s
// is the lock released and detection re-run, so a changed UID or a swapped card
// is picked up. Re-detection only ever accepts a real external interface.
static AudioObjectID target_device(void) {
    static AudioObjectID cached; static int resolved; static CFAbsoluteTime when;
    static char locked_uid[512]; static CFAbsoluteTime gone_since;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (resolved && now - when < 1.0) return cached;
    resolved = 1; when = now;

    AudioObjectID found = 0;
    if (locked_uid[0]) {
        found = find_input(locked_uid, NULL);
        if (found) {
            gone_since = 0;   // present again: clear the missing-timer
        } else {
            // Locked device not present. Keep waiting silently for a short while
            // (a brief disconnect, or it coming back with the SAME uid). But if it
            // stays gone past RELOCK_SECS, release the lock and re-detect below, so a
            // changed UID or a swapped card is picked up. Re-detection still only
            // accepts real external interfaces (never the mic / AirPods / headset).
            if (!gone_since) gone_since = now;
            else if (now - gone_since > 3.0) {   // RELOCK_SECS
                lg("target: locked device gone > 3s; releasing lock and re-detecting");
                locked_uid[0] = 0; gone_since = 0;
            }
        }
    }
    if (!locked_uid[0]) {
        if (cfg.device[0]) {
            found = find_input(NULL, cfg.device);   // manual override by name
        } else {
            found = auto_detect_input();             // Device= empty: auto-pick the external interface
            if (found) {
                char nm[256]; dev_name(found, nm, sizeof nm);
                lg("auto: detected external input interface id=%u '%s'", found, nm);
            } else if (cfg.fallback_default) {
                // opt-in old behavior: use the macOS default input (may be the mic)
                AudioObjectPropertyAddress a = { kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
                UInt32 sz = sizeof found;
                AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, &sz, &found);
                if (found && input_channels(found) == 0) found = 0;
                if (found) lg("auto: no external interface; Fallback=default -> system default input id=%u", found);
            }
        }
        if (found && dev_uid(found, locked_uid, sizeof locked_uid)) {
            lg("target locked: uid '%s'", locked_uid);
            gone_since = 0;
        } else if (!found) {
            // No usable guitar input. Stay silent: the game shows its own "connect
            // your cable" screen, and the mic is never presented as the cable, so
            // there is no feedback. Detection keeps running every call, so plugging
            // in an interface later is picked up automatically.
            if (cfg.device[0])
                lg("target: no input matching '%s'; staying silent (no mic fallback), waiting for it", cfg.device);
            else
                lg("target: no external interface; staying silent (no mic fallback). Set Fallback=default to use the macOS default input.");
        }
    }
    if (found != cached) {
        if (found) { char nm[256]; dev_name(found, nm, sizeof nm); lg("target input device: id=%u '%s' (%u input channels)", found, nm, input_channels(found)); }
        else lg("target input device disconnected (was id=%u); waiting for it to come back", cached);
        if (g_rs_dev_reset) g_rs_dev_reset(cached);
    }
    cached = found;
    return found;
}

// ---------------------------------------------------------------- CoreAudio hooks
static void describe(const AudioObjectPropertyAddress *a, UInt32 sz, const void *data, char *val, size_t n) {
    val[0] = 0;
    if (!data) return;
    UInt32 s = a->mSelector;
    if (sz == sizeof(CFStringRef) && (s == kAudioObjectPropertyName || s == kAudioObjectPropertyManufacturer ||
        s == kAudioDevicePropertyDeviceUID || s == kAudioDevicePropertyModelUID || s == kAudioObjectPropertyModelName)) {
        CFStringRef str = *(CFStringRef *)data;
        if (str && CFGetTypeID(str) == CFStringGetTypeID()) CFStringGetCString(str, val, n, kCFStringEncodingUTF8);
    } else if (s == kAudioDevicePropertyStreamConfiguration) {
        const AudioBufferList *bl = data; int o = snprintf(val, n, "nbuf=%u", bl->mNumberBuffers);
        for (UInt32 i = 0; i < bl->mNumberBuffers && o < (int)n - 16; i++) o += snprintf(val + o, n - o, " ch%u", bl->mBuffers[i].mNumberChannels);
    } else if (s == kAudioHardwarePropertyDevices || s == kAudioObjectPropertyOwnedObjects || s == kAudioDevicePropertyStreams) {
        int o = 0;
        for (UInt32 i = 0; i < sz / 4 && o < (int)n - 12; i++) o += snprintf(val + o, n - o, "%u ", ((const UInt32 *)data)[i]);
    } else if (s == kAudioDevicePropertyDeviceName) {
        snprintf(val, n, "%.*s", (int)sz, (const char *)data);
    } else if (sz == 4) {
        char f[5]; fcc(*(const UInt32 *)data, f); snprintf(val, n, "%u '%s'", *(const UInt32 *)data, f);
    } else if (sz == 8 && (s == kAudioDevicePropertyNominalSampleRate || s == kAudioDevicePropertyActualSampleRate)) {
        snprintf(val, n, "%g", *(const Float64 *)data);
    } else snprintf(val, n, "<%u bytes>", sz);
}

// ---------------------------------------------------------------- audio pipeline
// Rocksmith only accepts a guitar input running at 48 kHz. For the chosen device we
//  1. pick channels: InputChannel=N gives the game one mono channel (like the real
//     cable); otherwise the device layout is kept (max 8 channels / 4 buffers);
//  2. convert the rate with Apple's AudioConverter when the device cannot run at 48 kHz;
//  3. hand the game blocks in the layout it was told about.
#define GAME_RATE   48000.0
#define MAX_STREAMS 4
#define MAX_W       8          // channels presented to the game
#define MAX_REAL    64         // real channels tracked for the level meter
#define HIST        3
#define FIFO_FRAMES 16384
#define SCRATCH_FRAMES 8192

static AudioObjectID g_rs_dev;        // device being wrapped (0 = none)
static int           g_rs_convert;    // rate conversion needed
static Float64       g_rs_rate;       // its real rate
static UInt32        g_real_nbuf, g_real_ch[MAX_REAL], g_real_total;
static UInt32        g_pres_nbuf, g_pres_ch[MAX_STREAMS], g_pres_w;
static UInt8         g_map_buf[MAX_W], g_map_off[MAX_W];   // presented channel -> (real buffer, channel)

static void rs_dev_reset(AudioObjectID old) { if (old && g_rs_dev == old) g_rs_dev = 0; }
__attribute__((constructor(101))) static void rs_reset_init(void) { g_rs_dev_reset = rs_dev_reset; }

static int rate_supported(AudioObjectID d, Float64 want) {
    AudioObjectPropertyAddress a = { kAudioDevicePropertyAvailableNominalSampleRates, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    UInt32 sz = 0;
    if (AudioObjectGetPropertyDataSize(d, &a, 0, NULL, &sz) != 0 || !sz) return 1;  // unknown: assume yes
    AudioValueRange *v = malloc(sz); int ok = 0;
    if (v && AudioObjectGetPropertyData(d, &a, 0, NULL, &sz, v) == 0)
        for (UInt32 i = 0; i < sz / sizeof *v; i++) if (want >= v[i].mMinimum - 0.5 && want <= v[i].mMaximum + 0.5) ok = 1;
    free(v);
    return ok;
}

// Compute the presented layout from a real layout (exposed for tests).
static void rs_plan_layout(UInt32 nbuf, const UInt32 *ch) {
    g_real_nbuf = nbuf > MAX_REAL ? MAX_REAL : nbuf; g_real_total = 0;
    for (UInt32 b = 0; b < g_real_nbuf; b++) { g_real_ch[b] = ch[b]; g_real_total += ch[b]; }
    g_pres_nbuf = 0; g_pres_w = 0;
    if (cfg.input_channel > 0) {
        UInt32 want = (UInt32)cfg.input_channel;
        if (want > g_real_total) {
            lg("InputChannel=%u but the device has only %u input channel(s): using channel 1", want, g_real_total);
            want = 1;
        }
        UInt32 idx = want - 1, b = 0;
        while (b < g_real_nbuf && idx >= g_real_ch[b]) idx -= g_real_ch[b++];
        g_map_buf[0] = b; g_map_off[0] = idx;
        g_pres_nbuf = 1; g_pres_ch[0] = 1; g_pres_w = 1;
        lg("input layout: %u channel(s) in %u buffer(s); game gets channel %u only (mono)", g_real_total, g_real_nbuf, want);
        return;
    }
    for (UInt32 b = 0; b < g_real_nbuf && g_pres_nbuf < MAX_STREAMS && g_pres_w < MAX_W; b++) {
        UInt32 n = 0;
        for (UInt32 k = 0; k < g_real_ch[b] && g_pres_w < MAX_W; k++, n++) { g_map_buf[g_pres_w] = b; g_map_off[g_pres_w] = k; g_pres_w++; }
        if (n) g_pres_ch[g_pres_nbuf++] = n;
    }
    if (g_pres_w < g_real_total)
        lg("input layout: device has %u channels in %u buffers; only the first %u are passed to the game (limit). Use InputChannel=N to pick the guitar input.",
           g_real_total, g_real_nbuf, g_pres_w);
    else lg("input layout: %u channel(s) in %u buffer(s), passed as is", g_real_total, g_real_nbuf);
}

// Decide whether `d` (the chosen input) must be wrapped. Called before the game opens it.
static int rs_check(AudioObjectID d) {
    if (!cfg.enabled || !d || d != target_device()) return 0;
    if (g_rs_dev == d) return 1;

    AudioObjectPropertyAddress sc = { kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyScopeInput, kAudioObjectPropertyElementMain };
    UInt32 bsz = 0, nbuf = 0, ch[MAX_REAL];
    if (AudioObjectGetPropertyDataSize(d, &sc, 0, NULL, &bsz) == 0 && bsz) {
        AudioBufferList *bl = malloc(bsz);
        if (bl && AudioObjectGetPropertyData(d, &sc, 0, NULL, &bsz, bl) == 0)
            for (UInt32 i = 0; i < bl->mNumberBuffers && nbuf < MAX_REAL; i++) ch[nbuf++] = bl->mBuffers[i].mNumberChannels;
        free(bl);
    }
    if (!nbuf) return 0;

    int convert = !rate_supported(d, GAME_RATE);
    UInt32 total = 0; for (UInt32 i = 0; i < nbuf; i++) total += ch[i];
    int reshape = cfg.input_channel > 0 || nbuf > MAX_STREAMS || total > MAX_W;
    if (!convert && !reshape) return 0;

    Float64 cur = GAME_RATE;
    if (convert) {
        AudioObjectPropertyAddress a = { kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        UInt32 s8 = sizeof cur;
        if (AudioObjectGetPropertyData(d, &a, 0, NULL, &s8, &cur) != 0 || cur <= 0) return 0;
        lg("device %u cannot run at %g Hz (runs at %g): converting %g -> %g in real time", d, GAME_RATE, cur, cur, GAME_RATE);
    }
    rs_plan_layout(nbuf, ch);
    g_rs_convert = convert; g_rs_rate = cur; g_rs_dev = d;
    return 1;
}

typedef struct {
    AudioObjectID      dev;
    AudioDeviceIOProc  proc;      // the game's IOProc
    void              *client;
    AudioDeviceIOProcID id;
    AudioDeviceIOProcID game_id;  // reserved
    // layout (copied at creation)
    UInt32             w, pres_nbuf, pres_ch[MAX_STREAMS];
    UInt8              map_buf[MAX_W], map_off[MAX_W];
    // conversion
    int                convert;
    double             step, pos;               // Hermite fallback
    float              hist[HIST * MAX_W];
    AudioConverterRef  conv;                    // Apple converter (NULL = Hermite / passthrough)
    const float       *cur_data;
    UInt32             cur_frames;
    // buffers (preallocated)
    float             *gather;                  // (HIST + frames) x w, interleaved
    float             *fifo;                    // frames x w, interleaved
    float             *deint[MAX_STREAMS];      // per presented buffer, for multi-buffer delivery
    UInt32             fifo_n;
    Float64            out_sample_time;
    // stats
    unsigned long      calls, delivered;
    float              peak[MAX_REAL];
} RSConv;

#define RS_NODATA 0x72736e64 /* 'rsnd': no more input in this callback */

static OSStatus conv_input(AudioConverterRef ac, UInt32 *ioPackets, AudioBufferList *io,
                           AudioStreamPacketDescription **desc, void *ud) {
    RSConv *c = ud;
    if (!c->cur_frames) { *ioPackets = 0; return RS_NODATA; }
    UInt32 n = c->cur_frames < *ioPackets ? c->cur_frames : *ioPackets;
    io->mNumberBuffers = 1;
    io->mBuffers[0].mNumberChannels = c->w;
    io->mBuffers[0].mData = (void *)c->cur_data;
    io->mBuffers[0].mDataByteSize = n * c->w * sizeof(float);
    c->cur_data += n * c->w; c->cur_frames -= n;
    *ioPackets = n;
    return 0;
}

// Non-realtime: create the Apple sample-rate converter for `ch` interleaved float channels.
static int rs_conv_setup(RSConv *c, UInt32 ch, Float64 in_rate) {
    AudioStreamBasicDescription f = {0};
    f.mFormatID = kAudioFormatLinearPCM;
    f.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    f.mBitsPerChannel = 32; f.mChannelsPerFrame = ch; f.mFramesPerPacket = 1;
    f.mBytesPerFrame = f.mBytesPerPacket = 4 * ch;
    AudioStreamBasicDescription in = f, out = f;
    in.mSampleRate = in_rate; out.mSampleRate = GAME_RATE;
    AudioConverterRef ac = NULL;
    OSStatus e = AudioConverterNew(&in, &out, &ac);
    if (e || !ac) { lg("converter: AudioConverterNew failed (%d), using Hermite", (int)e); return 0; }
    UInt32 v = kAudioConverterSampleRateConverterComplexity_Normal;
    AudioConverterSetProperty(ac, kAudioConverterSampleRateConverterComplexity, sizeof v, &v);
    v = kAudioConverterQuality_Max;
    AudioConverterSetProperty(ac, kAudioConverterSampleRateConverterQuality, sizeof v, &v);
    v = kConverterPrimeMethod_None;   // lowest latency
    AudioConverterSetProperty(ac, kAudioConverterPrimeMethod, sizeof v, &v);
    c->conv = ac;
    return 1;
}

// Non-realtime: build a converter context from the current plan (g_pres_*, g_rs_*).
static RSConv *rs_conv_new(AudioObjectID d, AudioDeviceIOProc p, void *cd) {
    RSConv *c = calloc(1, sizeof *c);
    if (!c) return NULL;
    c->dev = d; c->proc = p; c->client = cd;
    c->w = g_pres_w; c->pres_nbuf = g_pres_nbuf;
    memcpy(c->pres_ch, g_pres_ch, sizeof c->pres_ch);
    memcpy(c->map_buf, g_map_buf, sizeof c->map_buf);
    memcpy(c->map_off, g_map_off, sizeof c->map_off);
    c->convert = g_rs_convert;
    c->step = g_rs_rate / GAME_RATE; c->pos = 1.0;
    c->gather = calloc((size_t)(SCRATCH_FRAMES + HIST) * MAX_W, sizeof(float));
    c->fifo = calloc((size_t)FIFO_FRAMES * MAX_W, sizeof(float));
    for (int s = 0; s < MAX_STREAMS; s++) c->deint[s] = calloc((size_t)SCRATCH_FRAMES * MAX_W, sizeof(float));
    if (c->convert && cfg.resampler) rs_conv_setup(c, c->w, g_rs_rate);
    return c;
}

static void rs_conv_free(RSConv *c) {
    if (!c) return;
    if (c->conv) AudioConverterDispose(c->conv);
    free(c->gather); free(c->fifo);
    for (int s = 0; s < MAX_STREAMS; s++) free(c->deint[s]);
    free(c);
}

static RSConv *g_conv[8];

static inline float hermite(float xm1, float x0, float x1, float x2, float t) {
    float c1 = 0.5f * (x1 - xm1);
    float c2 = xm1 - 2.5f * x0 + 2.0f * x1 - 0.5f * x2;
    float c3 = 0.5f * (x2 - xm1) + 1.5f * (x0 - x1);
    return ((c3 * t + c2) * t + c1) * t + x0;
}

static OSStatus rs_ioproc(AudioObjectID dev, const AudioTimeStamp *now, const AudioBufferList *in,
                          const AudioTimeStamp *inTime, AudioBufferList *out, const AudioTimeStamp *outTime, void *ctx) {
    RSConv *c = ctx;
    c->calls++;
    if (!in || in->mNumberBuffers == 0 || !in->mBuffers[0].mNumberChannels) return 0;

    UInt32 nin = in->mBuffers[0].mDataByteSize / (sizeof(float) * in->mBuffers[0].mNumberChannels);
    if (nin == 0) return 0;
    if (nin > SCRATCH_FRAMES) nin = SCRATCH_FRAMES;
    const UInt32 W = c->w;

    // level meter on every real channel (used to find the guitar input)
    for (UInt32 b = 0, g = 0; b < in->mNumberBuffers; b++) {
        UInt32 C = in->mBuffers[b].mNumberChannels; const float *src = in->mBuffers[b].mData;
        for (UInt32 k = 0; k < C; k++, g++) {
            if (g >= MAX_REAL || !src) continue;
            float pk = c->peak[g];
            for (UInt32 i = 0; i < nin; i++) { float v = src[i * C + k]; if (v < 0) v = -v; if (v > pk) pk = v; }
            c->peak[g] = pk;
        }
    }

    // 1. gather the presented channels into one interleaved block (after HIST frames of history)
    float *g = c->gather + HIST * W;
    for (UInt32 j = 0; j < W; j++) {
        UInt32 b = c->map_buf[j], k = c->map_off[j];
        const float *src = NULL; UInt32 C = 1;
        if (b < in->mNumberBuffers && k < in->mBuffers[b].mNumberChannels && in->mBuffers[b].mData) {
            src = in->mBuffers[b].mData; C = in->mBuffers[b].mNumberChannels;
            if (in->mBuffers[b].mDataByteSize < nin * C * sizeof(float)) src = NULL;
        }
        if (src) for (UInt32 i = 0; i < nin; i++) g[i * W + j] = src[i * C + k];
        else     for (UInt32 i = 0; i < nin; i++) g[i * W + j] = 0.0f;
    }

    // 2. convert (or pass through) into the fifo
    UInt32 space = FIFO_FRAMES - c->fifo_n;
    if (!c->convert) {
        UInt32 n = nin < space ? nin : space;
        memcpy(c->fifo + c->fifo_n * W, g, n * W * sizeof(float));
        c->fifo_n += n;
    } else if (c->conv) {
        c->cur_data = g; c->cur_frames = nin;
        AudioBufferList ob;
        ob.mNumberBuffers = 1; ob.mBuffers[0].mNumberChannels = W;
        ob.mBuffers[0].mDataByteSize = space * W * sizeof(float);
        ob.mBuffers[0].mData = c->fifo + c->fifo_n * W;
        UInt32 pk = space;
        AudioConverterFillComplexBuffer(c->conv, conv_input, c, &pk, &ob, NULL);
        c->fifo_n += pk;
    } else {   // Hermite fallback
        float *sc = c->gather;
        memcpy(sc, c->hist, HIST * W * sizeof(float));
        UInt32 L = HIST + nin, o = c->fifo_n; double p = c->pos;
        while ((UInt32)p + 2 < L && o < FIFO_FRAMES) {
            UInt32 i = (UInt32)p; float t = (float)(p - i);
            for (UInt32 k = 0; k < W; k++)
                c->fifo[o * W + k] = hermite(sc[(i - 1) * W + k], sc[i * W + k], sc[(i + 1) * W + k], sc[(i + 2) * W + k], t);
            o++; p += c->step;
        }
        c->fifo_n = o;
        memcpy(c->hist, sc + (L - HIST) * W, HIST * W * sizeof(float));
        c->pos = p - (L - HIST);
    }

    // 3. hand the game blocks of the same size the device uses, in the presented layout
    UInt32 chunk = nin, off = 0;
    AudioBufferList *abl = (AudioBufferList *)alloca(sizeof(AudioBufferList) + MAX_STREAMS * sizeof(AudioBuffer));
    while (c->fifo_n - off >= chunk) {
        const float *blk = c->fifo + off * W;
        abl->mNumberBuffers = c->pres_nbuf;
        if (c->pres_nbuf == 1) {
            abl->mBuffers[0].mNumberChannels = W;
            abl->mBuffers[0].mDataByteSize = chunk * W * sizeof(float);
            abl->mBuffers[0].mData = (void *)blk;
        } else {
            for (UInt32 s = 0, j0 = 0; s < c->pres_nbuf; j0 += c->pres_ch[s], s++) {
                UInt32 C = c->pres_ch[s]; float *dst = c->deint[s];
                for (UInt32 i = 0; i < chunk; i++)
                    for (UInt32 k = 0; k < C; k++) dst[i * C + k] = blk[i * W + j0 + k];
                abl->mBuffers[s].mNumberChannels = C;
                abl->mBuffers[s].mDataByteSize = chunk * C * sizeof(float);
                abl->mBuffers[s].mData = dst;
            }
        }
        AudioTimeStamp ts = inTime ? *inTime : (AudioTimeStamp){0};
        ts.mSampleTime = c->out_sample_time;
        ts.mRateScalar = 1.0;
        ts.mFlags |= kAudioTimeStampSampleTimeValid;
        c->proc(dev, now, abl, &ts, out, outTime, c->client);
        c->out_sample_time += chunk;
        off += chunk;
        c->delivered++;
    }
    if (off) {
        memmove(c->fifo, c->fifo + off * W, (c->fifo_n - off) * W * sizeof(float));
        c->fifo_n -= off;
    }
    return 0;
}

// Presented AudioBufferList for kAudioDevicePropertyStreamConfiguration (input scope).
static UInt32 pres_abl_size(void) { return (UInt32)(offsetof(AudioBufferList, mBuffers) + g_pres_nbuf * sizeof(AudioBuffer)); }
static int is_input_layout_query(AudioObjectID obj, const AudioObjectPropertyAddress *a) {
    return cfg.enabled && obj && a->mSelector == kAudioDevicePropertyStreamConfiguration &&
           a->mScope == kAudioDevicePropertyScopeInput && obj == target_device() && rs_check(obj);
}

static OSStatus my_GetPropertyData(AudioObjectID obj, const AudioObjectPropertyAddress *a,
                                   UInt32 qsz, const void *q, UInt32 *sz, void *data) {
    UInt32 cap = sz ? *sz : 0;
    if (is_input_layout_query(obj, a)) {
        UInt32 need = pres_abl_size();
        if (!sz || !data || *sz < need) return kAudioHardwareBadPropertySizeError;
        AudioBufferList *bl = data;
        bl->mNumberBuffers = g_pres_nbuf;
        for (UInt32 i = 0; i < g_pres_nbuf; i++) { bl->mBuffers[i].mNumberChannels = g_pres_ch[i]; bl->mBuffers[i].mDataByteSize = 0; bl->mBuffers[i].mData = NULL; }
        *sz = need;
        if (cfg.trace) { char d[64]; describe(a, need, data, d, sizeof d); lg("Get obj=%u sel='slay' scope='inpt' -> r=0 %s [presented layout]", obj, d); }
        return 0;
    }
    OSStatus r = AudioObjectGetPropertyData(obj, a, qsz, q, sz, data);
    const char *tag = "";

    if (cfg.enabled && r == 0 && data && sz && obj && obj == target_device()) rs_check(obj);
    if (cfg.enabled && r == 0 && data && sz && obj == g_rs_dev && obj) {
        UInt32 s = a->mSelector;
        if (g_rs_convert && (s == kAudioDevicePropertyNominalSampleRate || s == kAudioDevicePropertyActualSampleRate) && *sz == sizeof(Float64)) {
            *(Float64 *)data = GAME_RATE; tag = " [converted rate]";
        } else if ((s == kAudioDevicePropertyStreamFormat || s == kAudioStreamPropertyPhysicalFormat) && *sz >= sizeof(AudioStreamBasicDescription)) {
            AudioStreamBasicDescription *f = data;
            if (g_rs_convert) { f->mSampleRate = GAME_RATE; tag = " [converted rate]"; }
            if (a->mScope == kAudioDevicePropertyScopeInput && f->mChannelsPerFrame && g_pres_nbuf && f->mChannelsPerFrame != g_pres_ch[0]) {
                UInt32 per = f->mBytesPerFrame / f->mChannelsPerFrame;
                f->mChannelsPerFrame = g_pres_ch[0];
                if (per) { f->mBytesPerFrame = per * g_pres_ch[0]; f->mBytesPerPacket = f->mBytesPerFrame * (f->mFramesPerPacket ? f->mFramesPerPacket : 1); }
                tag = g_rs_convert ? " [converted rate, presented channels]" : " [presented channels]";
            }
        } else if (g_rs_convert && s == kAudioDevicePropertyAvailableNominalSampleRates && *sz >= sizeof(AudioValueRange)) {
            AudioValueRange *v = data; v[0].mMinimum = v[0].mMaximum = GAME_RATE; *sz = sizeof *v; tag = " [converted rate]";
        }
    }
    if (cfg.enabled && r == 0 && data && sz) {
        UInt32 s = a->mSelector;
        if (s == kAudioDevicePropertyTransportType && *sz == 4 && is_device(obj)) {
            AudioObjectID t = target_device();
            UInt32 *tt = data;
            if (obj == t && cfg.spoof_transport) { *tt = kAudioDeviceTransportTypeUSB; tag = " [spoofed USB]"; }
            else if (obj != t && cfg.hide_others && *tt == kAudioDeviceTransportTypeUSB && input_channels(obj) > 0) {
                *tt = kAudioDeviceTransportTypeVirtual; tag = " [hidden: not the chosen input]";
            }
        } else if (s == kAudioObjectPropertyName && *sz == sizeof(CFStringRef) && cfg.spoof_name && obj != target_device() &&
                   *(CFStringRef *)data && CFGetTypeID(*(CFStringRef *)data) == CFStringGetTypeID() &&
                   CFStringFind(*(CFStringRef *)data, CFSTR("Rocksmith"), kCFCompareCaseInsensitive).location != kCFNotFound) {
            // another device that would also count as a Real Tone Cable ("two cables detected")
            CFStringRef old = *(CFStringRef *)data;
            *(CFStringRef *)data = CFStringCreateWithFormat(NULL, NULL, CFSTR("Ignored input %u"), obj);
            CFRelease(old);
            tag = " [renamed: not the chosen input]";
        } else if (s == kAudioDevicePropertyDeviceName && cfg.spoof_name && obj != target_device() && strcasestr((char *)data, "Rocksmith")) {
            snprintf(data, cap, "Ignored input %u", obj); *sz = (UInt32)strlen(data) + 1;
            tag = " [renamed: not the chosen input]";
        } else if ((s == kAudioObjectPropertyName) && *sz == sizeof(CFStringRef) && cfg.spoof_name && obj == target_device()) {
            CFStringRef old = *(CFStringRef *)data; if (old) CFRelease(old);
            *(CFStringRef *)data = CFStringCreateWithCString(NULL, RTC_NAME, kCFStringEncodingUTF8);
            tag = " [spoofed name]";
        } else if (s == kAudioDevicePropertyDeviceName && cfg.spoof_name && obj == target_device()) {
            strlcpy(data, RTC_NAME, cap); *sz = (UInt32)strlen(data) + 1;
            tag = " [spoofed name]";
        } else if (s == kAudioHardwarePropertyDefaultOutputDevice && obj == kAudioObjectSystemObject && *sz == sizeof(AudioObjectID) && cfg.output[0]) {
            AudioObjectID o = chosen_output();
            if (o) { *(AudioObjectID *)data = o; tag = " [chosen output]"; }
        } else if (s == kAudioHardwarePropertyDevices && obj == kAudioObjectSystemObject && cfg.device_first) {
            AudioObjectID t = target_device(), *ids = data; UInt32 n = *sz / sizeof *ids;
            for (UInt32 i = 1; i < n; i++) if (ids[i] == t) { memmove(ids + 1, ids, i * sizeof *ids); ids[0] = t; tag = " [reordered]"; break; }
        }
    }
    if (cfg.trace) {
        char se[5], sc[5], val[256] = ""; fcc(a->mSelector, se); fcc(a->mScope, sc);
        if (r == 0 && sz) describe(a, *sz, data, val, sizeof val);
        lg("Get obj=%u sel='%s' scope='%s' el=%u -> r=%d %s%s", obj, se, sc, a->mElement, (int)r, val, tag);
    }
    return r;
}

static OSStatus my_GetPropertyDataSize(AudioObjectID obj, const AudioObjectPropertyAddress *a, UInt32 qsz, const void *q, UInt32 *sz) {
    if (sz && is_input_layout_query(obj, a)) { *sz = pres_abl_size(); return 0; }
    OSStatus r = AudioObjectGetPropertyDataSize(obj, a, qsz, q, sz);
    if (cfg.trace >= 2) { char se[5], sc[5]; fcc(a->mSelector, se); fcc(a->mScope, sc); lg("Size obj=%u sel='%s' scope='%s' -> r=%d %u", obj, se, sc, (int)r, sz ? *sz : 0); }
    return r;
}

static Boolean my_HasProperty(AudioObjectID obj, const AudioObjectPropertyAddress *a) {
    Boolean r = AudioObjectHasProperty(obj, a);
    if (cfg.trace >= 2) { char se[5], sc[5]; fcc(a->mSelector, se); fcc(a->mScope, sc); lg("Has obj=%u sel='%s' scope='%s' -> %d", obj, se, sc, r); }
    return r;
}

static OSStatus my_SetPropertyData(AudioObjectID obj, const AudioObjectPropertyAddress *a, UInt32 qsz, const void *q, UInt32 sz, const void *data) {
    if (a->mSelector == kAudioDevicePropertyNominalSampleRate && sz == sizeof(Float64) && data &&
        *(const Float64 *)data == GAME_RATE && rs_check(obj) && g_rs_convert) {
        TR(1, "Set obj=%u sel='nsrt' val=48000 -> faked OK (device stays at %g, audio is converted)", obj, g_rs_rate);
        return 0;
    }
    OSStatus r = AudioObjectSetPropertyData(obj, a, qsz, q, sz, data);
    if (cfg.trace) {
        char se[5], sc[5], val[64] = ""; fcc(a->mSelector, se); fcc(a->mScope, sc);
        if (sz == 4) snprintf(val, sizeof val, "%u", *(const UInt32 *)data);
        else if (sz == 8) snprintf(val, sizeof val, "%g", *(const Float64 *)data);
        lg("Set obj=%u sel='%s' scope='%s' val=%s -> r=%d", obj, se, sc, val, (int)r);
    }
    return r;
}

static OSStatus my_AudioDeviceCreateIOProcID(AudioObjectID d, AudioDeviceIOProc p, void *cd, AudioDeviceIOProcID *id) {
    if (p && rs_check(d)) {
        int slot = -1;
        for (int i = 0; i < 8; i++) if (!g_conv[i]) { slot = i; break; }
        RSConv *c = slot >= 0 ? rs_conv_new(d, p, cd) : NULL;
        if (c) {
            OSStatus r = AudioDeviceCreateIOProcID(d, rs_ioproc, c, id);
            if (r == 0) {
                c->id = *id; g_conv[slot] = c;
                TR(1, "AudioDeviceCreateIOProcID dev=%u proc=%p -> 0 id=%p (wrapped: %u ch in %u buffer(s) to game, %s)", d, (void *)p, (void *)*id,
                   c->w, c->pres_nbuf, !c->convert ? "no rate conversion" : c->conv ? "Apple AudioConverter" : "Hermite");
                return 0;
            }
            rs_conv_free(c);
            lg("converter: wrapping IOProc failed (%d), falling back to direct", (int)r);
        }
    }
    OSStatus r = AudioDeviceCreateIOProcID(d, p, cd, id);
    TR(1, "AudioDeviceCreateIOProcID dev=%u proc=%p -> %d id=%p", d, (void *)p, (int)r, id ? (void *)*id : NULL);
    return r;
}
static AudioDeviceIOProcID map_id(AudioObjectID d, AudioDeviceIOProcID id) {
    for (int i = 0; i < 8; i++) {
        RSConv *c = g_conv[i];
        if (c && c->dev == d && (id == (AudioDeviceIOProcID)c->proc || id == (AudioDeviceIOProcID)c->game_id)) {
            if (id != c->id) TR(1, "  ioproc id %p mapped to converter id %p", (void *)id, (void *)c->id);
            return c->id;
        }
    }
    return id;
}
static OSStatus my_AudioDeviceDestroyIOProcID(AudioObjectID d, AudioDeviceIOProcID id) {
    id = map_id(d, id);
    OSStatus r = AudioDeviceDestroyIOProcID(d, id);
    for (int i = 0; i < 8; i++) if (g_conv[i] && g_conv[i]->dev == d && g_conv[i]->id == id) {
        RSConv *c = g_conv[i]; g_conv[i] = NULL;
        TR(1, "converter for dev=%u destroyed: %lu device callbacks, %lu blocks delivered", d, c->calls, c->delivered);
        rs_conv_free(c);
    }
    TR(1, "AudioDeviceDestroyIOProcID dev=%u -> %d", d, (int)r);
    return r;
}
static OSStatus my_AudioDeviceStop(AudioObjectID d, AudioDeviceIOProcID id) {
    id = map_id(d, id);
    OSStatus r = AudioDeviceStop(d, id);
    for (int i = 0; i < 8; i++) if (g_conv[i] && g_conv[i]->dev == d)
        TR(1, "converter dev=%u: %lu device callbacks, %lu blocks delivered so far", d, g_conv[i]->calls, g_conv[i]->delivered);
    TR(1, "AudioDeviceStop dev=%u -> %d", d, (int)r);
    return r;
}
static AudioDeviceIOProcID map_id(AudioObjectID d, AudioDeviceIOProcID id);
static OSStatus my_AudioDeviceStart(AudioObjectID d, AudioDeviceIOProcID id) {
    AudioDeviceIOProcID orig = id;
    id = map_id(d, id);
    OSStatus r = AudioDeviceStart(d, id);
    TR(1, "AudioDeviceStart dev=%u id=%p (passed %p) -> %d", d, (void *)id, (void *)orig, (int)r);
    return r;
}
static OSStatus my_AudioUnitSetProperty(AudioUnit u, AudioUnitPropertyID id, AudioUnitScope sc, AudioUnitElement el, const void *d, UInt32 sz) {
    OSStatus r = AudioUnitSetProperty(u, id, sc, el, d, sz);
    if (cfg.trace) {
        if (id == kAudioUnitProperty_StreamFormat && d && sz >= sizeof(AudioStreamBasicDescription)) {
            const AudioStreamBasicDescription *f = d;
            lg("AudioUnitSetProperty StreamFormat scope=%u el=%u rate=%g ch=%u bits=%u flags=0x%x -> %d", sc, el, f->mSampleRate, f->mChannelsPerFrame, f->mBitsPerChannel, f->mFormatFlags, (int)r);
        } else lg("AudioUnitSetProperty prop=%u scope=%u el=%u sz=%u val=%u -> %d", id, sc, el, sz, (d && sz >= 4) ? *(const UInt32 *)d : 0, (int)r);
    }
    return r;
}

// ---------------------------------------------------------------- IOKit (trace only)
static void cfstr(CFTypeRef v, char *buf, size_t n) {
    buf[0] = 0;
    if (!v) { strlcpy(buf, "(null)", n); return; }
    if (CFGetTypeID(v) == CFStringGetTypeID()) { CFStringGetCString(v, buf, n, kCFStringEncodingUTF8); return; }
    if (CFGetTypeID(v) == CFNumberGetTypeID()) { long long x = 0; CFNumberGetValue(v, kCFNumberLongLongType, &x); snprintf(buf, n, "%lld (0x%llx)", x, x); return; }
    CFStringRef d = CFCopyDescription(v); if (d) { CFStringGetCString(d, buf, n, kCFStringEncodingUTF8); CFRelease(d); }
}
static CFMutableDictionaryRef my_IOServiceMatching(const char *name) {
    TR(1, "IOServiceMatching(%s)", name ? name : "(null)");
    return IOServiceMatching(name);
}
static kern_return_t my_IOServiceGetMatchingServices(mach_port_t mp, CFDictionaryRef m, io_iterator_t *it) {
    char d[512] = ""; if (cfg.trace) cfstr(m, d, sizeof d);
    kern_return_t r = IOServiceGetMatchingServices(mp, m, it);
    TR(1, "IOServiceGetMatchingServices -> %d %s", r, d);
    return r;
}
static CFTypeRef my_IORegistryEntryCreateCFProperty(io_registry_entry_t e, CFStringRef key, CFAllocatorRef al, IOOptionBits o) {
    CFTypeRef v = IORegistryEntryCreateCFProperty(e, key, al, o);
    if (cfg.trace) { char k[128], d[256]; cfstr(key, k, sizeof k); cfstr(v, d, sizeof d); lg("IORegCreateCFProperty entry=%u key=%s -> %s", e, k, d); }
    return v;
}
static kern_return_t my_IORegistryEntryGetParentEntry(io_registry_entry_t e, const io_name_t plane, io_registry_entry_t *p) {
    kern_return_t r = IORegistryEntryGetParentEntry(e, plane, p);
    TR(1, "IORegGetParent entry=%u plane=%s -> %d parent=%u", e, plane, r, p ? *p : 0);
    return r;
}

static void *stats_thread(void *unused) {
    unsigned long last[8] = {0};
    for (;;) {
        sleep(10);
        for (int i = 0; i < 8; i++) {
            RSConv *c = g_conv[i];
            if (!c || c->calls == last[i]) continue;
            last[i] = c->calls;
            char lv[512]; int o = 0;
            for (UInt32 k = 0; k < g_real_total && k < MAX_REAL && o < (int)sizeof lv - 24; k++) {
                float pk = c->peak[k]; c->peak[k] = 0;
                o += snprintf(lv + o, sizeof lv - o, " ch%u=%.1f", k + 1, pk > 0 ? 20 * log10f(pk) : -120.0f);
            }
            lg("converter dev=%u: %lu device callbacks, %lu blocks to game; peak dBFS last 10s:%s", c->dev, c->calls, c->delivered, lv);
        }
    }
    return unused;
}

__attribute__((constructor)) static void rsanyinput_init(void) {
    lg("=== RSAnyInput loaded (pid %d) ===", getpid());
    load_config();
    char nm[256];
    AudioObjectPropertyAddress a = { kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    UInt32 sz = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &a, 0, NULL, &sz) == 0 && sz) {
        AudioObjectID *ids = malloc(sz);
        if (ids && AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, &sz, ids) == 0)
            for (UInt32 i = 0; i < sz / sizeof *ids; i++) {
                AudioObjectPropertyAddress t = { kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
                AudioObjectPropertyAddress r = { kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
                UInt32 tt = 0, s4 = 4, s8 = 8; Float64 rate = 0; char f[5];
                AudioObjectGetPropertyData(ids[i], &t, 0, NULL, &s4, &tt);
                AudioObjectGetPropertyData(ids[i], &r, 0, NULL, &s8, &rate);
                dev_name(ids[i], nm, sizeof nm); fcc(tt, f);
                lg("device id=%u '%s' transport='%s' in=%u rate=%g", ids[i], nm, f, input_channels(ids[i]), rate);
            }
        free(ids);
    }
    AudioObjectID t = target_device();
    if (cfg.trace) { pthread_t th; pthread_create(&th, NULL, stats_thread, NULL); pthread_detach(th); }
    if (cfg.enabled && t && cfg.sample_rate > 0) {
        AudioObjectPropertyAddress r = { kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        Float64 cur = 0, want = cfg.sample_rate; UInt32 s8 = sizeof cur;
        AudioObjectGetPropertyData(t, &r, 0, NULL, &s8, &cur);
        if (cur != want) {
            OSStatus e = AudioObjectSetPropertyData(t, &r, 0, NULL, sizeof want, &want);
            for (int i = 0; i < 20 && e == 0; i++) {   // the change is asynchronous
                usleep(50000); s8 = sizeof cur;
                AudioObjectGetPropertyData(t, &r, 0, NULL, &s8, &cur);
                if (cur == want) break;
            }
            lg("sample rate of target set to %g -> r=%d, now %g", want, (int)e, cur);
        } else lg("sample rate of target already %g", cur);
    }
}

#define INTERPOSE(n, o) __attribute__((used)) static struct { const void *a, *b; } _ip_##o \
    __attribute__((section("__DATA,__interpose"))) = { (const void *)(n), (const void *)(o) };
INTERPOSE(my_GetPropertyData, AudioObjectGetPropertyData)
INTERPOSE(my_GetPropertyDataSize, AudioObjectGetPropertyDataSize)
INTERPOSE(my_HasProperty, AudioObjectHasProperty)
INTERPOSE(my_SetPropertyData, AudioObjectSetPropertyData)
INTERPOSE(my_AudioDeviceCreateIOProcID, AudioDeviceCreateIOProcID)
INTERPOSE(my_AudioDeviceStart, AudioDeviceStart)
INTERPOSE(my_AudioDeviceStop, AudioDeviceStop)
INTERPOSE(my_AudioDeviceDestroyIOProcID, AudioDeviceDestroyIOProcID)
INTERPOSE(my_AudioUnitSetProperty, AudioUnitSetProperty)
INTERPOSE(my_IOServiceMatching, IOServiceMatching)
INTERPOSE(my_IOServiceGetMatchingServices, IOServiceGetMatchingServices)
INTERPOSE(my_IORegistryEntryCreateCFProperty, IORegistryEntryCreateCFProperty)
INTERPOSE(my_IORegistryEntryGetParentEntry, IORegistryEntryGetParentEntry)
