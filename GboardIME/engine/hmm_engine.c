// Wrapper around Gboard's native HMM Pinyin engine.
// Loads libintegrated_shared_object.so via our ELF loader and calls
// the JNI entry points directly.
//
// This file is the orchestration layer. The heavy lifting lives in:
//   hmm_native.c     — JNI function pointer resolution
//   hmm_enroll.c     — data/setting scheme enrollment
//   hmm_candidates.c — append, candidates, select, reset

#include "hmm_internal.h"
#include "hmm_user_dict.h"

#include <dirent.h>
#include <pthread.h>
#include <stdatomic.h>

// ── Global state definitions (declared extern in hmm_internal.h) ────────────

sigjmp_buf s_hmm_jmp;
volatile void *s_crash_addr = NULL;

void hmm_crash_handler_sa(int sig, siginfo_t *info, void *ctx) {
    (void)ctx;
    s_crash_addr = info ? info->si_addr : NULL;
    siglongjmp(s_hmm_jmp, sig);
}

void hmm_alrm_handler(int sig) {
    (void)sig;
    siglongjmp(s_hmm_jmp, SIGALRM);
}

ElfHandle *g_elf = NULL;
JNIEnv    *g_env = NULL;
jlong      g_factory = 0;
jlong      g_dm      = 0;
jlong      g_sm      = 0;
jlong      g_engine  = 0;
jint       g_end_vertex = 0;

fn_CreateFactory    g_createFactory    = NULL;
fn_DeleteFactory    g_deleteFactory    = NULL;
fn_GetDataManager   g_getDataManager   = NULL;
fn_GetSettingManager g_getSettingManager = NULL;
fn_CreateEngine     g_createEngine     = NULL;
fn_EnrollDataScheme g_enrollScheme     = NULL;
fn_EnrollDataFile   g_enrollFile       = NULL;
fn_EnrollDataFd     g_enrollFd         = NULL;
fn_EnrollBuiltInDataScheme g_enrollBuiltInScheme = NULL;
fn_EnrollBuiltInData g_enrollBuiltInData = NULL;
fn_EnrollEmptyMutableDict g_enrollEmptyMutableDict = NULL;
fn_EnrollSettingScheme g_enrollSettingScheme = NULL;
fn_LoadBuiltInSettingScheme g_loadBuiltInSettingScheme = NULL;
fn_Append           g_append           = NULL;
fn_FillCandList     g_fillCandList     = NULL;
fn_GetCandCount     g_getCandCount     = NULL;
fn_GetCandString    g_getCandString    = NULL;
fn_GetCandRange     g_getCandRange     = NULL;
fn_SelectCand       g_selectCand       = NULL;
fn_GetDecodingRange g_getDecodingRange = NULL;
fn_SelectRange      g_selectRange      = NULL;
fn_Reset            g_reset            = NULL;
fn_SetKeyLayout     g_setKeyLayout     = NULL;
fn_BeginSession     g_beginSession     = NULL;
fn_HandleInputContext g_handleInputCtx  = NULL;
fn_FinishSession    g_finishSession    = NULL;
fn_FillTokenCandList g_fillTokenCandList = NULL;
fn_GetTokenCandCount g_getTokenCandCount = NULL;

static char s_pack_dir[4096];
static jlong s_personalized_engine;
static jlong s_context_engine;
static bool s_has_external_context;
static uint64_t s_session_id;
static uint64_t s_last_session_id;
static bool s_session_active;
static uint32_t s_fuzzy_groups;
static HmmPinyinScheme s_pinyin_scheme;
static bool s_shortcuts_enabled;
static bool s_pinyin_correction = true;
static bool s_decoder_settings_valid = true;
static bool s_personalized_settings_dirty;
static bool s_context_settings_dirty;

static size_t put_varint(uint8_t *out, uint64_t value) {
    size_t written = 0;
    while (value >= 0x80) {
        out[written++] = (uint8_t)((value & 0x7f) | 0x80);
        value >>= 7;
    }
    out[written++] = (uint8_t)value;
    return written;
}

static size_t put_int_field(uint8_t *out, uint32_t field,
                            uint64_t value) {
    size_t written = put_varint(out, ((uint64_t)field << 3));
    return written + put_varint(out + written, value);
}

static size_t put_bytes_field(uint8_t *out, uint32_t field,
                              const uint8_t *bytes, size_t length) {
    size_t written =
        put_varint(out, ((uint64_t)field << 3) | 2);
    written += put_varint(out + written, length);
    if (length > 0) memcpy(out + written, bytes, length);
    return written + length;
}

static size_t encode_span(uint8_t *out, const char *text) {
    const char *value = text ? text : "";
    size_t length = strlen(value);
    size_t written = put_int_field(out, 1, 6);
    return written + put_bytes_field(
        out + written, 2, (const uint8_t *)value, length);
}

static jbyteArray make_byte_array(const uint8_t *bytes, size_t length) {
    jbyteArray result = jni_NewByteArray(g_env, (jsize)length);
    if (result && length > 0) {
        jni_SetByteArrayRegion(g_env, result, 0, (jsize)length,
                               (const jbyte *)bytes);
    }
    return result;
}

static uint64_t next_session_id(void) {
    struct timeval now;
    gettimeofday(&now, NULL);
    uint64_t result =
        (uint64_t)now.tv_sec * 1000 + (uint64_t)now.tv_usec / 1000;
    if (result <= s_last_session_id) result = s_last_session_id + 1;
    s_last_session_id = result;
    return result;
}

static void begin_native_session(jlong engine) {
    if (!g_beginSession || !engine) return;
    uint8_t request[16];
    size_t length = put_int_field(request, 1, s_session_id);
    jbyteArray payload = make_byte_array(request, length);
    CRASH_PROTECT_BEGIN()
    g_beginSession(g_env, NULL, engine, payload);
    CRASH_PROTECT_END("nativeBeginSession")
}

static void finish_native_session(jlong engine) {
    if (!s_session_active || !g_finishSession || !engine) return;
    uint8_t request[16];
    size_t length = put_int_field(request, 1, s_session_id);
    jbyteArray payload = make_byte_array(request, length);
    CRASH_PROTECT_BEGIN()
    g_finishSession(g_env, NULL, engine, payload);
    CRASH_PROTECT_END("nativeFinishSession")
}

static jlong create_decoder(const char *const *etypes) {
    volatile jlong engine = 0;
    for (int ei = 0; etypes[ei] && !engine; ei++) {
        jstring engine_type = jni_NewStringUTF(g_env, etypes[ei]);
        jstring user_id = jni_NewStringUTF(g_env, "");
        volatile int finished = 0;
        CRASH_PROTECT_BEGIN()
        engine = g_createEngine(g_env, NULL, g_factory, engine_type, user_id);
        finished = 1;
        LOGERR("nativeCreateEngine('%s') → %lld",
               etypes[ei], (long long)engine);
        CRASH_PROTECT_END("nativeCreateEngine")
        if (!finished) {
            // The crash may have left .so locks held; another attempt
            // could deadlock instead of failing cleanly.
            LOGERR("nativeCreateEngine('%s') crashed; not retrying",
                   etypes[ei]);
            return 0;
        }
    }
    if (!engine) return 0;

    if (g_setKeyLayout && s_pack_dir[0]) {
        char scheme_path[4096];
        snprintf(scheme_path, sizeof(scheme_path),
                 "%s/pinyin_qwerty_setting_scheme", s_pack_dir);
        FILE *sfp = fopen(scheme_path, "rb");
        if (sfp) {
            fseek(sfp, 0, SEEK_END);
            long size = ftell(sfp);
            fseek(sfp, 0, SEEK_SET);
            uint8_t *bytes = malloc((size_t)size);
            fread(bytes, 1, (size_t)size, sfp);
            fclose(sfp);
            jbyteArray layout = jni_NewByteArray(g_env, (jsize)size);
            jni_SetByteArrayRegion(g_env, layout, 0, (jsize)size,
                                   (jbyte *)bytes);
            free(bytes);
            CRASH_PROTECT_BEGIN()
            g_setKeyLayout(g_env, NULL, engine, layout);
            CRASH_PROTECT_END("nativeSetKeyboardLayout")
        }
    }

    return engine;
}

static bool create_decoders(void) {
    const char *personalized_types[] = {
        "zh-t-i0-pinyin-x-f0-delight", "zh-t-i0-pinyin", NULL
    };
    const char *context_types[] = {
        "zh-t-i0-pinyin-x-f0-delight-context", NULL
    };
    s_personalized_engine = create_decoder(personalized_types);
    if (!s_personalized_engine) return false;
    s_context_engine = create_decoder(context_types);
    if (!s_context_engine) return false;
    g_engine = s_personalized_engine;
    g_end_vertex = 0;
    return true;
}

uint32_t hmm_engine_get_fuzzy_pinyin(void) {
    return s_fuzzy_groups;
}

bool hmm_engine_set_fuzzy_pinyin(uint32_t groups) {
    JNI_LOCAL_FRAME();
    if ((groups & ~HMM_FUZZY_ALL) || !g_engine || !g_refreshData) {
        LOGERR("Cannot set fuzzy pinyin (mask=%u, engine=%lld)",
               groups, (long long)g_engine);
        return false;
    }
    if (!hmm_user_dict_pinyin_settings_valid()) {
        LOGERR("Cannot set fuzzy pinyin: retry the pinyin scheme to restore accessor settings");
        return false;
    }
    if (groups == s_fuzzy_groups && s_decoder_settings_valid) return true;

    if (!hmm_enroll_decoder_settings(s_pack_dir, groups, s_pinyin_scheme,
                                     s_shortcuts_enabled, s_pinyin_correction)) {
        s_decoder_settings_valid = hmm_enroll_decoder_settings(
            s_pack_dir, s_fuzzy_groups, s_pinyin_scheme, s_shortcuts_enabled,
            s_pinyin_correction);
        if (!s_decoder_settings_valid) {
            LOGERR("Failed to restore fuzzy settings; decoder refresh blocked until retry");
        }
        LOGERR("Fuzzy pinyin update failed; previous selection retained");
        return false;
    }
    s_decoder_settings_valid = true;
    s_fuzzy_groups = groups;
    s_personalized_settings_dirty = true;
    s_context_settings_dirty = true;
    LOGERR("Fuzzy pinyin configured: mask=%u; refresh after reset", groups);
    return true;
}

HmmPinyinScheme hmm_engine_get_pinyin_scheme(void) {
    return s_pinyin_scheme;
}

bool hmm_engine_set_pinyin_scheme(HmmPinyinScheme scheme) {
    JNI_LOCAL_FRAME();
    if (scheme < HMM_PINYIN_FULL || scheme > HMM_PINYIN_SHUANGPIN_ZIRANMA ||
        !g_engine || !g_refreshData) {
        LOGERR("Cannot set pinyin scheme: %d", scheme);
        return false;
    }
    if (scheme == s_pinyin_scheme && s_decoder_settings_valid &&
        hmm_user_dict_pinyin_settings_valid()) return true;
    if (!hmm_enroll_decoder_settings(s_pack_dir, s_fuzzy_groups, scheme,
                                     s_shortcuts_enabled, s_pinyin_correction) ||
        !hmm_user_dict_configure_pinyin_accessor(scheme, s_shortcuts_enabled)) {
        s_decoder_settings_valid = hmm_enroll_decoder_settings(
            s_pack_dir, s_fuzzy_groups, s_pinyin_scheme, s_shortcuts_enabled,
            s_pinyin_correction);
        if (!s_decoder_settings_valid) {
            LOGERR("Failed to restore pinyin settings; decoder refresh blocked until retry");
        }
        LOGERR("Pinyin scheme update failed; previous selection retained");
        return false;
    }
    s_decoder_settings_valid = true;
    s_pinyin_scheme = scheme;
    s_personalized_settings_dirty = true;
    s_context_settings_dirty = true;
    LOGERR("Pinyin scheme configured: %d; refresh after reset", scheme);
    return true;
}

bool hmm_engine_get_shortcuts_enabled(void) {
    return s_shortcuts_enabled;
}

// Mirrors the shortcuts preference (AbstractHmmEngineFactory.R(4)): when
// enabled, PinyinHmmEngineFactory adds the shortcut letter tokens to the
// decoder and user dictionary accessor, and hbd.n() adds
// shortcuts_dict_3_3 to the decoder's dictionaries (here, both decoders).
bool hmm_engine_set_shortcuts_enabled(bool enabled) {
    JNI_LOCAL_FRAME();
    if (!g_engine || !g_refreshData) {
        LOGERR("Cannot set shortcuts dictionary: engine not ready");
        return false;
    }
    if (enabled == s_shortcuts_enabled && s_decoder_settings_valid &&
        hmm_user_dict_pinyin_settings_valid()) return true;
    if (!hmm_enroll_decoder_settings(s_pack_dir, s_fuzzy_groups,
                                     s_pinyin_scheme, enabled,
                                     s_pinyin_correction) ||
        !hmm_user_dict_configure_pinyin_accessor(s_pinyin_scheme, enabled)) {
        s_decoder_settings_valid = hmm_enroll_decoder_settings(
            s_pack_dir, s_fuzzy_groups, s_pinyin_scheme, s_shortcuts_enabled,
            s_pinyin_correction);
        if (!s_decoder_settings_valid) {
            LOGERR("Failed to restore shortcut settings; decoder refresh blocked until retry");
        }
        LOGERR("Shortcuts dictionary update failed; previous setting retained");
        return false;
    }
    s_decoder_settings_valid = true;
    s_shortcuts_enabled = enabled;
    s_personalized_settings_dirty = true;
    s_context_settings_dirty = true;
    LOGERR("Shortcuts dictionary %s; refresh after reset",
           enabled ? "enabled" : "disabled");
    return true;
}

bool hmm_engine_get_pinyin_correction(void) {
    return s_pinyin_correction;
}

// Gboard has no switch for its pinyin corrector; disabling it removes the
// CorrectorSetting that loads PinyinCorrectionModel from the decoder setting.
bool hmm_engine_set_pinyin_correction(bool enabled) {
    JNI_LOCAL_FRAME();
    if (!g_engine || !g_refreshData) {
        LOGERR("Cannot set pinyin correction: engine not ready");
        return false;
    }
    if (enabled == s_pinyin_correction && s_decoder_settings_valid) return true;
    if (!hmm_enroll_decoder_settings(s_pack_dir, s_fuzzy_groups,
                                     s_pinyin_scheme, s_shortcuts_enabled,
                                     enabled)) {
        s_decoder_settings_valid = hmm_enroll_decoder_settings(
            s_pack_dir, s_fuzzy_groups, s_pinyin_scheme, s_shortcuts_enabled,
            s_pinyin_correction);
        if (!s_decoder_settings_valid) {
            LOGERR("Failed to restore correction settings; decoder refresh blocked until retry");
        }
        LOGERR("Pinyin correction update failed; previous setting retained");
        return false;
    }
    s_decoder_settings_valid = true;
    s_pinyin_correction = enabled;
    s_personalized_settings_dirty = true;
    s_context_settings_dirty = true;
    LOGERR("Pinyin correction %s; refresh after reset",
           enabled ? "enabled" : "disabled");
    return true;
}

// Both decoders read the shortcut dictionaries, so both must reload them.
void hmm_engine_mark_shortcuts_dirty(void) {
    s_personalized_settings_dirty = true;
    s_context_settings_dirty = true;
}

void hmm_engine_mark_context_dirty(void) {
    s_context_settings_dirty = true;
}

static bool settings_pending(void) {
    return g_engine == s_context_engine
        ? s_context_settings_dirty : s_personalized_settings_dirty;
}

static bool settings_valid(void) {
    return s_decoder_settings_valid && hmm_user_dict_pinyin_settings_valid();
}

bool hmm_engine_refresh_settings_after_reset(void) {
    JNI_LOCAL_FRAME();
    if (!settings_valid()) {
        LOGERR("Decoder refresh blocked: configuration rollback failed; retry settings");
        return false;
    }
    if (!settings_pending()) return true;
    volatile bool refreshed = false;
    CRASH_PROTECT_BEGIN()
    g_refreshData(g_env, NULL, g_engine);
    refreshed = true;
    CRASH_PROTECT_END("nativeRefreshData(decoder settings)")
    if (!refreshed) {
        LOGERR("Unable to refresh decoder configuration");
        return false;
    }
    if (g_engine == s_context_engine) {
        s_context_settings_dirty = false;
    } else {
        s_personalized_settings_dirty = false;
    }
    return true;
}

void hmm_engine_set_external_context(bool has_context) {
    s_has_external_context = has_context;
}

// Inputs of at least this many letters, or any input with editor context,
// use the context decoder, which reads learned phrases only from the long
// phrase dictionary.
#define CONTEXT_DECODER_MIN_LETTERS 12

jlong hmm_engine_decoder_for_input_length(size_t input_length) {
    bool prioritize_context =
        s_has_external_context ||
        input_length >= CONTEXT_DECODER_MIN_LETTERS;
    return prioritize_context ? s_context_engine : s_personalized_engine;
}

static size_t s_prepared_input_length;

void hmm_engine_prepare_input(const char *pinyin_input) {
    s_prepared_input_length = pinyin_input ? strlen(pinyin_input) : 0;
    g_engine = hmm_engine_decoder_for_input_length(s_prepared_input_length);
}

size_t hmm_engine_prepared_input_length(void) {
    return s_prepared_input_length;
}

bool hmm_engine_update_input_context(const char *before_selection,
                                     const char *selected_text,
                                     const char *after_selection) {
    JNI_LOCAL_FRAME();
    if (!s_session_active || !g_handleInputCtx ||
        !s_personalized_engine || !s_context_engine) return false;

    const char *before = before_selection ? before_selection : "";
    const char *selected = selected_text ? selected_text : "";
    const char *after = after_selection ? after_selection : "";
    size_t span_capacity =
        strlen(before) + strlen(selected) + strlen(after) + 96;
    uint8_t *context = malloc(span_capacity);
    uint8_t *span = malloc(span_capacity);
    if (!context || !span) {
        free(context);
        free(span);
        return false;
    }

    size_t context_length = 0;
    const char *texts[] = {before, selected, after};
    for (size_t i = 0; i < 3; i++) {
        size_t span_length = encode_span(span, texts[i]);
        context_length += put_bytes_field(
            context + context_length, 2, span, span_length);
    }
    context_length += put_int_field(context + context_length, 3, 1);
    context_length += put_int_field(context + context_length, 4, 1);
    context_length += put_int_field(context + context_length, 5, 1);
    context_length += put_int_field(context + context_length, 6, 0);
    context_length += put_int_field(
        context + context_length, 7, selected[0] ? 2 : 1);
    context_length += put_int_field(context + context_length, 8, 0);

    size_t request_capacity = context_length + 32;
    uint8_t *request = malloc(request_capacity);
    if (!request) {
        free(context);
        free(span);
        return false;
    }
    size_t request_length =
        put_bytes_field(request, 1, context, context_length);
    request_length += put_int_field(
        request + request_length, 2, s_session_id);
    jbyteArray payload = make_byte_array(request, request_length);

    const jlong engines[] = {
        s_personalized_engine, s_context_engine
    };
    for (size_t i = 0; i < 2; ++i) {
        CRASH_PROTECT_BEGIN()
        g_handleInputCtx(g_env, NULL, engines[i], payload);
        CRASH_PROTECT_END("nativeHandleInputContext")
    }

    free(request);
    free(context);
    free(span);
    return true;
}

bool hmm_engine_refresh_user_dictionary(void) {
    JNI_LOCAL_FRAME();
    if (!g_engine || !g_refreshData) return false;
    if (!settings_valid()) {
        LOGERR("User dictionary refresh blocked: configuration requires a successful retry");
        return false;
    }
    // Both decoders read user_dict_3_3_english, and the personalized one
    // also reads user_dict_3_3. Refreshing only the active decoder would
    // leave the other bound to the replaced snapshot, hiding later learning.
    const jlong engines[] = {s_personalized_engine, s_context_engine};
    for (size_t i = 0; i < 2; ++i) {
        if (!engines[i]) continue;
        volatile bool refreshed = false;
        CRASH_PROTECT_BEGIN()
        g_refreshData(g_env, NULL, engines[i]);
        refreshed = true;
        CRASH_PROTECT_END("HmmEngine nativeRefreshData")
        // A failed refresh is retried after the engine's next reset.
        if (engines[i] == s_context_engine) {
            s_context_settings_dirty = !refreshed;
        } else {
            s_personalized_settings_dirty = !refreshed;
        }
    }
    return true;
}
fn_GetTokenCandString g_getTokenCandString = NULL;
fn_SelectTokenCand  g_selectTokenCand  = NULL;
fn_GetSeparator     g_getSeparator     = NULL;
fn_SetSeparator     g_setSeparator     = NULL;
fn_GetSegmentCount  g_getSegmentCount  = NULL;
fn_GetSegment       g_getSegment       = NULL;
fn_GetSegmentRange  g_getSegmentRange  = NULL;
fn_GetSegmentTokenCount g_getSegmentTokenCount = NULL;
fn_GetSegmentToken  g_getSegmentToken  = NULL;
fn_GetTokenString   g_getTokenString   = NULL;
fn_GetTokenString   g_getTokenNormalizedString = NULL;
fn_IsCandidateCorrected g_isCandidateCorrected = NULL;
fn_UnconvertSegments g_unconvertSegments = NULL;
fn_IsSegmentConverted g_isSegmentConverted = NULL;
fn_DeleteInput g_deleteInput = NULL;
fn_AddInputEdge g_addInputEdge = NULL;
fn_GetTokenRange g_getTokenRange = NULL;
fn_RefreshData      g_refreshData      = NULL;
fn_FillPredictionCandList  g_fillPredictionCandList  = NULL;
fn_GetPredictionCandCount  g_getPredictionCandCount  = NULL;
fn_GetPredictionCandString g_getPredictionCandString = NULL;

// ── Public API ──────────────────────────────────────────────────────────────

bool hmm_engine_init(const char *so_path, const char *pack_dir) {
    return hmm_engine_init_with_user_data(so_path, pack_dir, NULL);
}

typedef struct {
    char *so_path;
    char *pack_dir;
} PrefetchPaths;

static void prefetch_file(const char *path, void *buf, size_t cap) {
    // O_NONBLOCK keeps a stray FIFO from blocking the thread in open().
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) return;
    struct stat st;
    if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode)) {
        while (read(fd, buf, cap) > 0) {}
    }
    close(fd);
}

static bool prefetch_skips(const char *name) {
    // Pinyin decoders never read the wubi or stroke tables.
    return name[0] == '.' || strncmp(name, "wubi_", 5) == 0 ||
           strncmp(name, "stroke_", 7) == 0;
}

static void *prefetch_main(void *arg) {
    PrefetchPaths *paths = arg;
    const size_t cap = 1 << 20;
    void *buf = malloc(cap);
    if (buf) {
        prefetch_file(paths->so_path, buf, cap);
        DIR *dir = paths->pack_dir ? opendir(paths->pack_dir) : NULL;
        if (dir) {
            struct dirent *e;
            char path[4096];
            while ((e = readdir(dir))) {
                if (prefetch_skips(e->d_name)) continue;
                int n = snprintf(path, sizeof(path), "%s/%s",
                                 paths->pack_dir, e->d_name);
                if (n > 0 && (size_t)n < sizeof(path))
                    prefetch_file(path, buf, cap);
            }
            closedir(dir);
        }
        free(buf);
    }
    free(paths->so_path);
    free(paths->pack_dir);
    free(paths);
    return NULL;
}

// The ELF loader maps the library directly, so a cold start otherwise pays
// for ~1600 scattered synchronous 16 KB page-ins. Sequential reads on a
// background thread fill the page cache ahead of those faults.
static void start_prefetch(const char *so_path, const char *pack_dir) {
    static atomic_bool started = false;
    if (atomic_exchange(&started, true)) return;
    PrefetchPaths *paths = calloc(1, sizeof(*paths));
    if (!paths) return;
    paths->so_path = strdup(so_path);
    paths->pack_dir = pack_dir ? strdup(pack_dir) : NULL;
    if (!paths->so_path || (pack_dir && !paths->pack_dir)) {
        free(paths->so_path);
        free(paths->pack_dir);
        free(paths);
        return;
    }
    // The thread inherits a fully blocked mask so the crash-protection
    // SIGALRM always lands on the thread that owns s_hmm_jmp.
    sigset_t all, old;
    sigfillset(&all);
    pthread_sigmask(SIG_SETMASK, &all, &old);
    pthread_t thread;
    int rc = pthread_create(&thread, NULL, prefetch_main, paths);
    pthread_sigmask(SIG_SETMASK, &old, NULL);
    if (rc != 0) {
        free(paths->so_path);
        free(paths->pack_dir);
        free(paths);
        return;
    }
    pthread_detach(thread);
}

bool hmm_engine_init_with_user_data(const char *so_path, const char *pack_dir,
                                     const char *user_data_dir) {
    JNI_LOCAL_FRAME();
    if (!so_path) {
        LOGERR("hmm_engine_init: missing library path");
        return false;
    }
    LOG("hmm_engine_init: so=%s pack=%s user_data=%s", so_path, pack_dir,
        user_data_dir ? user_data_dir : "(none)");

    start_prefetch(so_path, pack_dir);
    android_stubs_init(pack_dir);

    g_elf = elf_load(so_path);
    if (!g_elf) { LOGERR("elf_load failed"); return false; }
    LOG("elf_load OK");

    g_env = jni_env_create();

    // 1. Call EngineFactory.initJNI to register native methods
    void *init_jni = hmm_sym(g_elf,
        "Java_com_google_android_apps_inputmethod_libs_hmm_EngineFactory_initJNI");
    if (!init_jni) { LOGERR("initJNI symbol not found"); return false; }
    LOG("calling initJNI at %p", init_jni);

    CRASH_PROTECT_BEGIN()
    ((void(*)(JNIEnv*,jobject))init_jni)(g_env, NULL);
    LOGERR("EngineFactory.initJNI OK");
    CRASH_PROTECT_END("EngineFactory.initJNI")
    LOG("initJNI done");

    // 2. Resolve native method function pointers
    hmm_resolve_natives();

    if (!g_createFactory || !g_getDataManager || !g_createEngine) {
        LOGERR("missing critical methods");
        return false;
    }

    // 3. Create EngineFactory
    CRASH_PROTECT_BEGIN()
    g_factory = g_createFactory(g_env, NULL);
    LOGERR("EngineFactory handle: %lld", (long long)g_factory);
    CRASH_PROTECT_END("nativeCreateEngineFactory")
    if (!g_factory) { LOGERR("factory creation failed"); return false; }

    // 4. Get DataManager + SettingManager
    CRASH_PROTECT_BEGIN()
    g_dm = g_getDataManager(g_env, NULL, g_factory);
    LOGERR("DataManager handle: %lld", (long long)g_dm);
    CRASH_PROTECT_END("nativeGetDataManager")
    if (!g_dm) { LOGERR("failed to get DataManager"); return false; }

    if (g_getSettingManager) {
        CRASH_PROTECT_BEGIN()
        g_sm = g_getSettingManager(g_env, NULL, g_factory);
        LOGERR("SettingManager handle: %lld", (long long)g_sm);
        CRASH_PROTECT_END("nativeGetSettingManager")
    }

    // 5. Enroll all data + settings
    if (pack_dir) {
        snprintf(s_pack_dir, sizeof(s_pack_dir), "%s", pack_dir);
        hmm_enroll_all(pack_dir);
    }

    // 6. Load and bind the persistent user dictionary before engine creation.
    if (hmm_user_dict_init(user_data_dir, pack_dir)) {
        LOGERR("user dictionary initialized (size=%d)", hmm_user_dict_get_size());
    } else {
        LOGERR("user dictionary init failed or not available (non-fatal)");
    }

    // 7. Create HMM engine
    if (!create_decoders()) {
        LOGERR("Failed to create decoders");
        return false;
    }
    s_session_id = next_session_id();
    begin_native_session(s_personalized_engine);
    begin_native_session(s_context_engine);
    s_session_active = true;

    LOGERR("init complete! engine=%lld", (long long)g_engine);
    LOG("append=%p fillCand=%p getCandCount=%p getCandStr=%p",
        (void*)g_append, (void*)g_fillCandList, (void*)g_getCandCount, (void*)g_getCandString);

    return true;
}

void hmm_engine_destroy(void) {
    JNI_LOCAL_FRAME();
    finish_native_session(s_personalized_engine);
    finish_native_session(s_context_engine);
    s_session_active = false;
    if (g_engine) hmm_engine_reset();

    // Tear down user dictionary (persists if configured)
    hmm_user_dict_destroy();

    // Tear down native factory (calls into native code which may use JNI env)
    if (g_deleteFactory && g_factory) {
        CRASH_PROTECT_BEGIN()
        g_deleteFactory(g_env, NULL, g_factory);
        LOGERR("nativeDeleteEngineFactory OK");
        CRASH_PROTECT_END("nativeDeleteEngineFactory")
    }

    g_factory = 0; g_dm = 0; g_sm = 0; g_engine = 0; g_end_vertex = 0;
    s_personalized_engine = 0;
    s_context_engine = 0;
    s_has_external_context = false;
    s_session_id = 0;
    s_session_active = false;
    s_fuzzy_groups = 0;
    s_pinyin_scheme = HMM_PINYIN_FULL;
    s_shortcuts_enabled = false;
    s_pinyin_correction = true;
    s_decoder_settings_valid = true;
    s_personalized_settings_dirty = false;
    s_context_settings_dirty = false;
    s_pack_dir[0] = '\0';

    elf_unload(g_elf);
    g_elf = NULL;
    jni_env_destroy(g_env);
    g_env = NULL;
}
