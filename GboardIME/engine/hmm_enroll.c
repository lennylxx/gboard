// Data and setting scheme enrollment logic.
//
// Deobfuscated class name mapping (from Gboard APK via ProGuard):
//
//   Obfuscated  →  Likely Original             Notes
//   ─────────────────────────────────────────────────────────────────
//   aogz        →  DataScheme                  Outer protobuf for nativeEnrollDataScheme;
//                                              field 1 = repeated DataSchemeEntry,
//                                              field 2 = prefix (string),
//                                              field 3 = base_path (string)
//   aogw        →  DataSchemeEntry             Inner entry within DataScheme;
//                                              field 1 = type (varint),
//                                              field 2 = data_id (string),
//                                              field 3 = creator_type (varint, set to 5 = file system),
//                                              field 4 = filename (string)
//   aohv        →  SettingScheme               Protobuf for nativeEnrollSettingScheme
//                                              (xvy in 18.0.5); see SettingField
//   aoht        →  DictionaryConfig            Container inside SettingScheme (xvx);
//                                              field 1 = repeated DictionaryEntry
//   aohs        →  DictionaryEntry             Individual dict entry (xvw);
//                                              field 1 = type-1, field 2 = name, field 3 = flags-1
//   lcj         →  DataSchemeModifier          Sets DataSchemeEntry.creator_type = 5 (file system loading)
//   nsg         →  HmmEngineBuilder            Orchestrates system dict enrollment via S(type, name, flags)
//   kzw         →  MutableDictEnroller         Enrolls mutable dicts (contacts, user, shortcuts) via f()
//
#include "hmm_internal.h"

// Fields of i18n_input.engine.hmm.proto.SettingScheme edited here. Only the
// message type names survive in the native library; field names do not, so
// these names describe each field's role.
enum SettingField {
    SETTING_ID = 1,                 // string
    SETTING_TOKEN_DICTIONARIES = 2, // field 1: repeated token dictionary name
    SETTING_DICTIONARIES = 3,       // field 1: repeated dictionary name
    SETTING_DICTIONARY_CONFIG = 4,  // DictionaryConfig
    // DictionaryConfig
    SETTING_SECONDARY_DICTIONARY_CONFIG = 5,
    SETTING_DECODER = 10,           // DecoderSetting
};

// Fields of DecoderSetting and the messages it contains.
enum DecoderSettingField {
    // CorrectorSetting. The native decoder creates its corrector only when
    // this message holds both CORRECTOR_NAME and CORRECTOR_MODEL.
    DECODER_CORRECTOR = 51,
};

enum CorrectorSettingField {
    CORRECTOR_NAME = 1,             // string key, "PinyinCorrectionModel"
    CORRECTOR_ENABLED = 2,          // int32; corrects only when non-zero
    CORRECTOR_MODEL = 4,            // CorrectionModelSetting
};

enum CorrectionModelSettingField {
    CORRECTION_EDIT_SCORE = 1,      // float log score added per edit, -9.0
    CORRECTION_ALPHABET = 2,        // string of letters that may be inserted
    CORRECTION_SUBSTITUTIONS = 6,   // map<string, string> confusion pairs
};

// ── Protobuf encoding helpers ───────────────────────────────────────────────

static size_t pb_varint_size(uint64_t v) {
    size_t n = 1; while (v >= 0x80) { n++; v >>= 7; } return n;
}
static size_t pb_write_varint(uint8_t *buf, uint64_t v) {
    size_t n = 0;
    while (v >= 0x80) { buf[n++] = (uint8_t)(v | 0x80); v >>= 7; }
    buf[n++] = (uint8_t)v; return n;
}
static size_t pb_write_tag(uint8_t *buf, int field, int wire) {
    return pb_write_varint(buf, (uint64_t)((field << 3) | wire));
}
static size_t pb_write_string(uint8_t *buf, int field, const char *s) {
    size_t slen = strlen(s);
    size_t n = pb_write_tag(buf, field, 2);
    n += pb_write_varint(buf + n, slen);
    memcpy(buf + n, s, slen); n += slen;
    return n;
}

static bool pb_read_varint(const uint8_t *buf, size_t len, size_t *pos,
                           uint64_t *value) {
    uint64_t result = 0;
    int shift = 0;
    while (*pos < len && shift < 64) {
        uint8_t byte = buf[(*pos)++];
        result |= (uint64_t)(byte & 0x7f) << shift;
        if (!(byte & 0x80)) {
            *value = result;
            return true;
        }
        shift += 7;
    }
    return false;
}

static uint8_t *replace_setting_id(const uint8_t *original,
                                   size_t original_length,
                                   const char *setting_id,
                                   size_t *result_length) {
    size_t offset = 0;
    uint64_t tag = 0;
    uint64_t old_length = 0;
    if (!pb_read_varint(original, original_length, &offset, &tag) ||
        tag != ((uint64_t)SETTING_ID << 3 | 2) ||
        !pb_read_varint(original, original_length, &offset, &old_length) ||
        old_length > original_length - offset) {
        return NULL;
    }

    size_t id_length = strlen(setting_id);
    size_t suffix_offset = offset + (size_t)old_length;
    size_t capacity = original_length + id_length + 16;
    uint8_t *result = malloc(capacity);
    if (!result) return NULL;

    size_t written = pb_write_tag(result, SETTING_ID, 2);
    written += pb_write_varint(result + written, id_length);
    memcpy(result + written, setting_id, id_length);
    written += id_length;
    memcpy(result + written, original + suffix_offset,
           original_length - suffix_offset);
    written += original_length - suffix_offset;
    *result_length = written;
    return result;
}

typedef struct {
    int field;
    const uint8_t *bytes;
    size_t length;
    bool replace;
} SettingAppend;

// Appends or replaces serialized bytes in selected length-delimited
// SettingScheme fields, preserving all other fields unchanged.
static uint8_t *append_to_setting_fields(const uint8_t *orig, size_t orig_len,
                                         const SettingAppend *appends,
                                         int append_count, size_t *out_len) {
    size_t extra = 32;
    for (int i = 0; i < append_count; i++) extra += appends[i].length + 16;
    uint8_t *out = malloc(orig_len + extra);
    if (!out) return NULL;
    // Each append is applied once, to the first occurrence of its field, so
    // the buffer size above stays valid even if a field is repeated.
    bool applied[8] = {false};
    if (append_count > (int)(sizeof(applied) / sizeof(applied[0]))) goto invalid;

    size_t in_pos = 0;
    size_t out_pos = 0;
    while (in_pos < orig_len) {
        size_t field_start = in_pos;
        uint64_t tag;
        if (!pb_read_varint(orig, orig_len, &in_pos, &tag)) goto invalid;
        int field = (int)(tag >> 3);
        int wire = (int)(tag & 7);

        if (wire == 0) {
            uint64_t ignored;
            if (!pb_read_varint(orig, orig_len, &in_pos, &ignored)) goto invalid;
            memcpy(out + out_pos, orig + field_start, in_pos - field_start);
            out_pos += in_pos - field_start;
        } else if (wire == 2) {
            uint64_t value_len;
            if (!pb_read_varint(orig, orig_len, &in_pos, &value_len) ||
                value_len > orig_len - in_pos) {
                goto invalid;
            }
            const uint8_t *value = orig + in_pos;
            const SettingAppend *match = NULL;
            for (int i = 0; i < append_count; i++) {
                if (appends[i].field == field && !applied[i]) {
                    match = &appends[i];
                    applied[i] = true;
                    break;
                }
            }
            if (match) {
                size_t retained = match->replace ? 0 : (size_t)value_len;
                out_pos += pb_write_tag(out + out_pos, field, 2);
                out_pos += pb_write_varint(out + out_pos,
                                           retained + match->length);
                memcpy(out + out_pos, value, retained);
                out_pos += retained;
                memcpy(out + out_pos, match->bytes, match->length);
                out_pos += match->length;
            } else {
                memcpy(out + out_pos, orig + field_start,
                       in_pos + (size_t)value_len - field_start);
                out_pos += in_pos + (size_t)value_len - field_start;
            }
            in_pos += (size_t)value_len;
        } else if (wire == 1) {
            if (orig_len - in_pos < 8) goto invalid;
            in_pos += 8;
            memcpy(out + out_pos, orig + field_start, in_pos - field_start);
            out_pos += in_pos - field_start;
        } else if (wire == 5) {
            if (orig_len - in_pos < 4) goto invalid;
            in_pos += 4;
            memcpy(out + out_pos, orig + field_start, in_pos - field_start);
            out_pos += in_pos - field_start;
        } else {
            goto invalid;
        }
    }

    for (int i = 0; i < append_count; i++) {
        if (!applied[i]) {
            LOGERR("SettingScheme field %d not found",
                   appends[i].field);
            goto invalid;
        }
    }
    *out_len = out_pos;
    return out;

invalid:
    free(out);
    return NULL;
}

// Copies a SettingScheme without subfield `inner` of length-delimited
// top-level field `outer`, preserving every other field unchanged.
static uint8_t *remove_setting_subfield(const uint8_t *orig, size_t orig_len,
                                        int outer, int inner,
                                        size_t *out_len) {
    uint8_t *out = malloc(orig_len + 16);
    if (!out) return NULL;
    size_t in_pos = 0, out_pos = 0;
    bool found = false;
    while (in_pos < orig_len) {
        size_t field_start = in_pos;
        uint64_t tag, value_len = 0;
        if (!pb_read_varint(orig, orig_len, &in_pos, &tag)) goto invalid;
        int wire = (int)(tag & 7);
        if (wire == 0) {
            if (!pb_read_varint(orig, orig_len, &in_pos, &value_len)) goto invalid;
        } else if (wire == 2) {
            if (!pb_read_varint(orig, orig_len, &in_pos, &value_len) ||
                value_len > orig_len - in_pos) {
                goto invalid;
            }
            if ((int)(tag >> 3) == outer) {
                // Rewrite the message without the inner field.
                const uint8_t *msg = orig + in_pos;
                uint8_t *kept = malloc((size_t)value_len + 1);
                if (!kept) goto invalid;
                size_t pos = 0, kept_len = 0;
                while (pos < value_len) {
                    size_t sub_start = pos;
                    uint64_t sub_tag, sub_len = 0;
                    bool ok = pb_read_varint(msg, value_len, &pos, &sub_tag);
                    int sub_wire = (int)(sub_tag & 7);
                    if (ok && sub_wire == 0) {
                        ok = pb_read_varint(msg, value_len, &pos, &sub_len);
                    } else if (ok && sub_wire == 2) {
                        ok = pb_read_varint(msg, value_len, &pos, &sub_len) &&
                             sub_len <= value_len - pos;
                        if (ok) pos += (size_t)sub_len;
                    } else if (ok && (sub_wire == 1 || sub_wire == 5)) {
                        size_t width = sub_wire == 1 ? 8 : 4;
                        ok = value_len - pos >= width;
                        if (ok) pos += width;
                    } else {
                        ok = false;
                    }
                    if (!ok) {
                        free(kept);
                        goto invalid;
                    }
                    if ((int)(sub_tag >> 3) == inner) {
                        found = true;
                    } else {
                        memcpy(kept + kept_len, msg + sub_start, pos - sub_start);
                        kept_len += pos - sub_start;
                    }
                }
                out_pos += pb_write_tag(out + out_pos, outer, 2);
                out_pos += pb_write_varint(out + out_pos, kept_len);
                memcpy(out + out_pos, kept, kept_len);
                out_pos += kept_len;
                free(kept);
                in_pos += (size_t)value_len;
                continue;
            }
            in_pos += (size_t)value_len;
        } else if (wire == 1 || wire == 5) {
            size_t width = wire == 1 ? 8 : 4;
            if (orig_len - in_pos < width) goto invalid;
            in_pos += width;
        } else {
            goto invalid;
        }
        memcpy(out + out_pos, orig + field_start, in_pos - field_start);
        out_pos += in_pos - field_start;
    }
    if (!found) {
        LOGERR("SettingScheme field %d.%d not found", outer, inner);
        goto invalid;
    }
    *out_len = out_pos;
    return out;

invalid:
    free(out);
    return NULL;
}

// Serializes one DictionaryConfig entry (aohs): raw type, name, raw flags.
static size_t pb_write_dictionary_entry(uint8_t *buf, int raw_type,
                                        const char *name, int raw_flags) {
    uint8_t body[128];
    size_t body_len = 0;
    body_len += pb_write_tag(body + body_len, 1, 0);
    body_len += pb_write_varint(body + body_len, (uint64_t)raw_type);
    body_len += pb_write_string(body + body_len, 2, name);
    body_len += pb_write_tag(body + body_len, 3, 0);
    body_len += pb_write_varint(body + body_len, (uint64_t)raw_flags);

    size_t n = pb_write_tag(buf, 1, 2);
    n += pb_write_varint(buf + n, body_len);
    memcpy(buf + n, body, body_len);
    return n + body_len;
}

// Replicates PinyinHmmEngineFactory (ioa) with chinese_english_mixed_input
// enabled: q() adds English system/user/contacts dictionaries to the primary
// DictionaryConfig (field 4 only), plus the English shortcuts dictionary
// when shortcuts are enabled. configure_pinyin_tokens() adds the English
// token dictionary.
static uint8_t *add_english_mixed_input_to_setting(const uint8_t *orig,
                                                    size_t orig_len,
                                                    bool shortcuts,
                                                    size_t *out_len) {
    uint8_t dicts[256];
    size_t dicts_len = 0;
    dicts_len += pb_write_dictionary_entry(
        dicts + dicts_len, 1,
        "zh_t_i0_pinyin_android_system_english_dictionary", 1);
    dicts_len += pb_write_dictionary_entry(
        dicts + dicts_len, 2, "user_dict_3_3_english", 2);
    dicts_len += pb_write_dictionary_entry(
        dicts + dicts_len, 3, "contacts_dict_3_3_english", 3);
    if (shortcuts) {
        dicts_len += pb_write_dictionary_entry(
            dicts + dicts_len, 3, "shortcuts_dict_3_3_english", 4);
    }

    const SettingAppend append = {
        SETTING_DICTIONARY_CONFIG, dicts, dicts_len, false
    };
    uint8_t *out = append_to_setting_fields(orig, orig_len, &append, 1, out_len);
    if (out) LOGERR("Added English mixed-input dictionaries to setting scheme");
    return out;
}

// Replicates AbstractHmmEngineFactory.n(): add each enabled mutable
// dictionary to both DictionaryConfig messages in the main setting scheme,
// in Gboard's type order. Raw entry values are hbd.r[type] - 1 and
// hbd.s[type] - 1. The context decoder omits the learned dictionary, so
// heavily learned short words cannot outrank context; instead it reads
// the long learned phrases copied into the new-words dictionary.
static uint8_t *add_user_dictionary_to_setting(const uint8_t *orig,
                                                size_t orig_len,
                                                bool user_dict,
                                                bool long_phrases,
                                                bool shortcuts,
                                                size_t *out_len) {
    uint8_t entries[256];
    size_t entries_len = 0;
    if (long_phrases) {
        entries_len += pb_write_dictionary_entry(
            entries + entries_len, 3, HMM_LONG_PHRASE_DICT, 1);
    }
    if (user_dict) {
        entries_len += pb_write_dictionary_entry(
            entries + entries_len, 2, "user_dict_3_3", 2);
    }
    if (shortcuts) {
        entries_len += pb_write_dictionary_entry(
            entries + entries_len, 3, "shortcuts_dict_3_3", 4);
    }
    const SettingAppend appends[] = {
        {SETTING_DICTIONARY_CONFIG, entries, entries_len, false},
        {SETTING_SECONDARY_DICTIONARY_CONFIG, entries, entries_len, false},
    };
    uint8_t *out = append_to_setting_fields(orig, orig_len, appends, 2, out_len);
    if (out) {
        LOGERR("Added%s%s%s to setting dictionary configs",
               long_phrases ? " " HMM_LONG_PHRASE_DICT : "",
               user_dict ? " user_dict_3_3" : "",
               shortcuts ? " shortcuts_dict_3_3" : "");
    }
    return out;
}

// ── Data scheme (DataScheme / aogz) parsing ─────────────────────────────────

typedef struct {
    int type;       // DataSchemeEntry.type (field 1)
    char data_id[256];   // DataSchemeEntry.data_id (field 2)
    char filename[256];  // DataSchemeEntry.filename (field 4)
} ParsedEntry;

// Parse DataScheme protobuf: extract repeated DataSchemeEntry (field 1) submessages
static int parse_data_scheme(const uint8_t *data, size_t len, ParsedEntry *entries, int max_entries) {
    size_t pos = 0;
    int count = 0;
    while (pos < len && count < max_entries) {
        // Expect DataScheme field 1 (DataSchemeEntry), wire type 2 (submessage)
        if ((data[pos] >> 3) != 1 || (data[pos] & 7) != 2) break;
        pos++;
        uint64_t sublen = 0; int shift = 0;
        while (pos < len && (data[pos] & 0x80)) {
            sublen |= (uint64_t)(data[pos++] & 0x7f) << shift; shift += 7;
        }
        if (pos < len) sublen |= (uint64_t)(data[pos++] & 0x7f) << shift;

        ParsedEntry *e = &entries[count];
        e->type = 0; e->data_id[0] = 0; e->filename[0] = 0;

        size_t sp = 0;
        while (sp < (size_t)sublen) {
            uint8_t tag = data[pos + sp]; sp++;
            int fnum = tag >> 3, wtype = tag & 7;
            if (wtype == 0) {
                uint64_t v = 0; int vs = 0;
                while (sp < (size_t)sublen && (data[pos + sp] & 0x80)) {
                    v |= (uint64_t)(data[pos + sp] & 0x7f) << vs; vs += 7; sp++;
                }
                if (sp < (size_t)sublen) { v |= (uint64_t)(data[pos + sp] & 0x7f) << vs; sp++; }
                if (fnum == 1) e->type = (int)v;
            } else if (wtype == 2) {
                uint64_t slen = 0; int ss = 0;
                while (sp < (size_t)sublen && (data[pos + sp] & 0x80)) {
                    slen |= (uint64_t)(data[pos + sp] & 0x7f) << ss; ss += 7; sp++;
                }
                if (sp < (size_t)sublen) { slen |= (uint64_t)(data[pos + sp] & 0x7f) << ss; sp++; }
                if (fnum == 2 && slen < sizeof(e->data_id)) {
                    memcpy(e->data_id, data + pos + sp, (size_t)slen);
                    e->data_id[slen] = 0;
                } else if (fnum == 4 && slen < sizeof(e->filename)) {
                    memcpy(e->filename, data + pos + sp, (size_t)slen);
                    e->filename[slen] = 0;
                }
                sp += (size_t)slen;
            } else break;
        }
        pos += (size_t)sublen;
        if (e->data_id[0]) count++;
    }
    return count;
}

// ── Data scheme modification (replicates DataSchemeModifier / lcj) ───────────
// Modifies DataScheme protobuf: sets base_path and changes each
// DataSchemeEntry.creator_type (field 3) to 5 (= load from file system).

static uint8_t *modify_data_scheme(const uint8_t *orig, size_t orig_len,
                                    const char *abs_path, size_t *out_len) {
    size_t path_len = strlen(abs_path);
    size_t outer_add = 2;
    outer_add += 1 + pb_varint_size(path_len) + path_len;

    size_t out_cap = orig_len + outer_add + 64;
    uint8_t *out = malloc(out_cap);
    size_t opos = 0;

    size_t pos = 0;
    int modified = 0, skipped = 0;
    while (pos < orig_len) {
        if (pos >= orig_len || (orig[pos] >> 3) != 1 || (orig[pos] & 7) != 2) break;
        size_t entry_start = pos;
        pos++;

        uint64_t sublen = 0; int shift = 0;
        while (pos < orig_len && (orig[pos] & 0x80)) {
            sublen |= (uint64_t)(orig[pos++] & 0x7f) << shift; shift += 7;
        }
        if (pos < orig_len) sublen |= (uint64_t)(orig[pos++] & 0x7f) << shift;
        size_t sub_data_start = pos;

        // Extract filename to check if file exists
        char filename[512] = {0};
        size_t sp = 0;
        while (sp < (size_t)sublen) {
            uint8_t tag_byte = orig[sub_data_start + sp];
            int field_num = tag_byte >> 3;
            int wire_type = tag_byte & 7;
            sp++;
            if (wire_type == 0) {
                while (sp < (size_t)sublen && (orig[sub_data_start + sp] & 0x80)) sp++;
                if (sp < (size_t)sublen) sp++;
            } else if (wire_type == 2) {
                uint64_t flen = 0; int fshift = 0;
                while (sp < (size_t)sublen && (orig[sub_data_start + sp] & 0x80)) {
                    flen |= (uint64_t)(orig[sub_data_start + sp] & 0x7f) << fshift;
                    fshift += 7; sp++;
                }
                if (sp < (size_t)sublen) {
                    flen |= (uint64_t)(orig[sub_data_start + sp] & 0x7f) << fshift;
                    sp++;
                }
                if (field_num == 4 && flen < sizeof(filename)) {
                    memcpy(filename, orig + sub_data_start + sp, (size_t)flen);
                    filename[flen] = '\0';
                }
                sp += (size_t)flen;
            } else break;
        }

        // Skip entry if file missing
        if (filename[0]) {
            char fpath[4608];
            snprintf(fpath, sizeof(fpath), "%s/%s", abs_path, filename);
            if (access(fpath, R_OK) != 0) {
                LOGERR("  skip entry '%s' (file not found)", filename);
                pos = sub_data_start + (size_t)sublen;
                skipped++;
                continue;
            }
        }

        // Copy tag + length varint
        out[opos++] = orig[entry_start];
        size_t lv_start = entry_start + 1;
        size_t lv_len = sub_data_start - lv_start;
        memcpy(out + opos, orig + lv_start, lv_len);
        opos += lv_len;

        // Copy submessage and patch DataSchemeEntry.creator_type (field 3) to 5
        size_t sub_start = opos;
        memcpy(out + opos, orig + sub_data_start, (size_t)sublen);

        sp = 0;
        while (sp < (size_t)sublen) {
            uint8_t tag_byte = out[sub_start + sp];
            int field_num = tag_byte >> 3;
            int wire_type = tag_byte & 7;
            sp++;
            if (wire_type == 0) {
                size_t varint_start = sp;
                while (sp < (size_t)sublen && (out[sub_start + sp] & 0x80)) sp++;
                if (sp < (size_t)sublen) sp++;
                if (field_num == 3) {
                    out[sub_start + varint_start] = 0x05;
                    modified++;
                }
            } else if (wire_type == 2) {
                uint64_t flen = 0; int fshift = 0;
                while (sp < (size_t)sublen && (out[sub_start + sp] & 0x80)) {
                    flen |= (uint64_t)(out[sub_start + sp] & 0x7f) << fshift;
                    fshift += 7; sp++;
                }
                if (sp < (size_t)sublen) {
                    flen |= (uint64_t)(out[sub_start + sp] & 0x7f) << fshift;
                    sp++;
                }
                sp += (size_t)flen;
            } else break;
        }

        opos += (size_t)sublen;
        pos = sub_data_start + (size_t)sublen;
    }

    // Append DataScheme outer fields: prefix (field 2) = "", base_path (field 3) = abs_path
    opos += pb_write_string(out + opos, 2, "");
    opos += pb_write_string(out + opos, 3, abs_path);

    LOGERR("Modified data_scheme: %zu → %zu bytes, %d entries creator_type→5, %d skipped (path=%s)",
           orig_len, opos, modified, skipped, abs_path);
    *out_len = opos;
    return out;
}

// ── Data pack enrollment ────────────────────────────────────────────────────

static bool enroll_data_scheme_file(const char *pack_dir,
                                    const char *scheme_name) {
    int enrolled = 0;
    char abs_pack[4096];
    if (realpath(pack_dir, abs_pack) == NULL)
        snprintf(abs_pack, sizeof(abs_pack), "%s", pack_dir);

    char scheme_path[4096];
    snprintf(scheme_path, sizeof(scheme_path), "%s/%s", pack_dir, scheme_name);
    FILE *fp = fopen(scheme_path, "rb");
    if (!fp) { LOGERR("%s not found", scheme_name); return false; }
    fseek(fp, 0, SEEK_END);
    long sz = ftell(fp);
    fseek(fp, 0, SEEK_SET);
    uint8_t *raw = malloc((size_t)sz);
    fread(raw, 1, (size_t)sz, fp);
    fclose(fp);

    ParsedEntry all_entries[128];
    int nentries = parse_data_scheme(raw, (size_t)sz, all_entries, 128);
    LOGERR("Parsed %s: %d entries from %ld bytes", scheme_name, nentries, sz);

    // Match DownloadDictionaryDataProvider: enroll the rewritten scheme once.
    // Creator type 5 makes the native data manager open each file from base_path.
    if (g_enrollScheme) {
        size_t mod_len = 0;
        uint8_t *mod = modify_data_scheme(raw, (size_t)sz, abs_pack, &mod_len);
        jbyteArray schema_bytes = jni_NewByteArray(g_env, (jsize)mod_len);
        jni_SetByteArrayRegion(g_env, schema_bytes, 0, (jsize)mod_len, (jbyte*)mod);
        free(mod);
        CRASH_PROTECT_BEGIN()
        jboolean ok = g_enrollScheme(g_env, NULL, g_dm, schema_bytes);
        LOGERR("nativeEnrollDataScheme → %d", ok);
        if (ok) enrolled = nentries;
        CRASH_PROTECT_END("nativeEnrollDataScheme")
    }

    // The macOS compatibility layer needs explicit FDs because it does not run
    // inside Android's Superpack file-provider environment.
    if (g_enrollFd) {
        int fd_enrolled = 0, fd_skipped = 0;
        for (int i = 0; i < nentries; i++) {
            if (!all_entries[i].filename[0]) continue;
            char fpath[4608];
            snprintf(fpath, sizeof(fpath), "%s/%s", abs_pack,
                     all_entries[i].filename);
            struct stat st;
            if (stat(fpath, &st) != 0) {
                fd_skipped++;
                continue;
            }
            int fd = open(fpath, O_RDONLY);
            if (fd < 0) {
                fd_skipped++;
                continue;
            }
            jstring jid = jni_NewStringUTF(g_env, all_entries[i].data_id);
            jobject jfd = jni_create_file_descriptor(g_env, fd);
            jboolean ok = JNI_FALSE;
            CRASH_PROTECT_BEGIN()
            ok = g_enrollFd(g_env, NULL, g_dm, jid,
                            (jint)all_entries[i].type, jfd,
                            0, (jint)st.st_size);
            CRASH_PROTECT_END("nativeEnrollDataFd")
            close(fd);
            if (ok) {
                fd_enrolled++;
            } else {
                fd_skipped++;
            }
        }
        LOGERR("enrollDataFd compatibility: %d/%d OK, %d skipped",
               fd_enrolled, nentries, fd_skipped);
        if (fd_enrolled > enrolled) enrolled = fd_enrolled;
    }

    free(raw);
    LOGERR("%s total: %d enrolled", scheme_name, enrolled);
    return enrolled > 0;
}

static bool enroll_pack(const char *pack_dir) {
    bool ok = enroll_data_scheme_file(pack_dir, "data_scheme");
    // English token and reconversion data used by en_user_dictionary_accessor.
    enroll_data_scheme_file(pack_dir, "en_data_scheme");
    return ok;
}

static bool enroll_decoder_setting(const uint8_t *bytes, size_t length,
                                    const char *identifier) {
    size_t renamed_length = 0;
    uint8_t *renamed = replace_setting_id(
        bytes, length, identifier, &renamed_length);
    if (!renamed) return false;
    jbyteArray payload = jni_NewByteArray(g_env, (jsize)renamed_length);
    jni_SetByteArrayRegion(g_env, payload, 0, (jsize)renamed_length,
                           (jbyte *)renamed);
    free(renamed);
    jstring type = jni_NewStringUTF(g_env, identifier);
    jstring locale = jni_NewStringUTF(g_env, "");
    volatile bool ok = false;
    CRASH_PROTECT_BEGIN()
    ok = g_enrollSettingScheme(g_env, NULL, g_sm, type, locale, payload);
    CRASH_PROTECT_END("nativeEnrollSettingScheme(decoder)")
    jni_release_array(payload);
    jni_release_string(type);
    jni_release_string(locale);
    if (!ok) LOGERR("Failed to enroll decoder setting '%s'", identifier);
    return ok;
}

static uint8_t *configure_pinyin_tokens(const uint8_t *original, size_t length,
                                       const char *pack_dir, HmmPinyinScheme scheme,
                                       bool shortcuts, size_t *out_length) {
    // PinyinHmmEngineFactory.X() builds this list for the decoders and the
    // user dictionary accessor: the scheme's tokens, English tokens for
    // mixed input, then shortcut letters when the shortcuts dictionary is
    // enabled. Token ID tables belong to the separate gesture decoder.
    static const char *const scheme_names[] = {
        NULL, "abc", "flypy", "jiajia", "ms", "ziguang", "ziranma"
    };
    if (scheme < HMM_PINYIN_FULL || scheme > HMM_PINYIN_SHUANGPIN_ZIRANMA)
        return NULL;
    uint8_t tokens[512];
    size_t tokens_length;
    if (scheme == HMM_PINYIN_FULL) {
        tokens_length = pb_write_string(
            tokens, 1, "zh_t_i0_pinyin_android_token_dictionary");
    } else {
        char path[4096], name[128];
        snprintf(path, sizeof(path), "%s/tokens_shuangpin_%s",
                 pack_dir, scheme_names[scheme]);
        if (access(path, R_OK) != 0) {
            LOGERR("Cannot read shuangpin dictionary: %s", path);
            return NULL;
        }
        snprintf(name, sizeof(name),
                 "zh_t_i0_shuangpin_%s_android_token_dictionary",
                 scheme_names[scheme]);
        tokens_length = pb_write_string(tokens, 1, name);
    }
    tokens_length += pb_write_string(
        tokens + tokens_length, 1,
        "zh_t_i0_pinyin_android_english_token_dictionary");
    if (shortcuts) {
        tokens_length += pb_write_string(
            tokens + tokens_length, 1, "shortcuts_token_dictionary");
    }
    const SettingAppend replacement = {
        SETTING_TOKEN_DICTIONARIES, tokens, tokens_length, true
    };
    return append_to_setting_fields(
        original, length, &replacement, 1, out_length);
}

uint8_t *hmm_read_setting(const char *pack_dir, const char *filename,
                          size_t *out_length) {
    char path[4096];
    snprintf(path, sizeof(path), "%s/%s", pack_dir, filename);
    FILE *file = fopen(path, "rb");
    if (!file) {
        LOGERR("Cannot open settings: %s", path);
        return NULL;
    }
    bool read_ok = fseek(file, 0, SEEK_END) == 0;
    long length = read_ok ? ftell(file) : -1;
    uint8_t *original = length > 0 ? malloc((size_t)length) : NULL;
    read_ok = original && fseek(file, 0, SEEK_SET) == 0 &&
              fread(original, 1, (size_t)length, file) == (size_t)length;
    fclose(file);
    if (!read_ok) {
        LOGERR("Cannot read settings: %s", path);
        free(original);
        return NULL;
    }
    *out_length = (size_t)length;
    return original;
}

static bool enroll_pinyin_accessor(const char *pack_dir,
                                   HmmPinyinScheme scheme, bool shortcuts,
                                   const char *identifier) {
    size_t length = 0, configured_length = 0;
    uint8_t *original = hmm_read_setting(
        pack_dir, "pinyin_mutable_dictionary_accessor_setting_scheme", &length);
    if (!original) return false;
    uint8_t *configured = configure_pinyin_tokens(
        original, length, pack_dir, scheme, shortcuts, &configured_length);
    free(original);
    bool ok = configured && enroll_decoder_setting(
        configured, configured_length, identifier);
    free(configured);
    return ok;
}

bool hmm_enroll_pinyin_export_accessor_settings(const char *pack_dir,
                                                HmmPinyinScheme scheme) {
    return enroll_pinyin_accessor(pack_dir, scheme, false,
                                  HMM_PINYIN_EXPORT_ACCESSOR);
}

bool hmm_enroll_pinyin_accessor_settings(const char *pack_dir,
                                         HmmPinyinScheme scheme,
                                         bool shortcuts) {
    return enroll_pinyin_accessor(pack_dir, scheme, shortcuts,
                                  "user_dictionary_accessor_for_ime");
}

bool hmm_enroll_decoder_settings(const char *pack_dir, uint32_t fuzzy_groups,
                                 HmmPinyinScheme scheme, bool shortcuts,
                                 bool spelling_correction) {
    if (!pack_dir || !g_sm || !g_enrollSettingScheme ||
        scheme < HMM_PINYIN_FULL || scheme > HMM_PINYIN_SHUANGPIN_ZIRANMA ||
        (fuzzy_groups & ~HMM_FUZZY_ALL)) {
        LOGERR("Cannot enroll decoder settings (fuzzy mask=%u, scheme=%d)",
               fuzzy_groups, scheme);
        return false;
    }
    size_t length = 0, configured_length = 0;
    uint8_t *original = hmm_read_setting(pack_dir, "pinyin_qwerty_setting_scheme", &length);
    if (!original) return false;
    uint8_t *configured = configure_pinyin_tokens(
        original, length, pack_dir, scheme, shortcuts, &configured_length);
    free(original);
    if (!configured) {
        LOGERR("Cannot configure pinyin token dictionary");
        return false;
    }

    size_t base_length = 0;
    uint8_t *base = add_english_mixed_input_to_setting(
        configured, configured_length, shortcuts, &base_length);
    free(configured);
    if (!base) {
        LOGERR("Cannot configure English mixed input");
        return false;
    }
    if (!spelling_correction) {
        // Gboard always enables its pinyin corrector. Setting
        // CORRECTOR_ENABLED to 0 would also stop corrections, but removing
        // the CorrectorSetting keeps the decoder from creating a corrector.
        size_t uncorrected_length = 0;
        uint8_t *uncorrected = remove_setting_subfield(
            base, base_length, SETTING_DECODER, DECODER_CORRECTOR,
            &uncorrected_length);
        free(base);
        base = uncorrected;
        base_length = uncorrected_length;
        if (!base) {
            LOGERR("Cannot disable pinyin spelling correction");
            return false;
        }
    }
    // Keep bit ordering in sync with HMM_FUZZY_* and PinyinHmmEngineFactory.
    static const char *const groups[] = {
        "z_zh", "c_ch", "s_sh", "an_ang", "en_eng", "in_ing",
        "l_n", "f_h", "r_l", "k_g", "ian_iang", "uan_uang"
    };
    uint8_t dictionaries[2048];
    size_t dictionaries_length = 0;
    for (size_t i = 0; i < sizeof(groups) / sizeof(groups[0]); i++) {
        if (!(fuzzy_groups & (1u << i))) continue;
        char name[128];
        snprintf(name, sizeof(name),
                 "zh_t_i0_pinyin_android_%s_fuzzy_expansion_dictionary", groups[i]);
        dictionaries_length += pb_write_string(
            dictionaries + dictionaries_length, 1, name);
    }
    if (dictionaries_length) {
        const SettingAppend append = {
            SETTING_DICTIONARIES, dictionaries, dictionaries_length, false
        };
        size_t fuzzy_length = 0;
        uint8_t *fuzzy = append_to_setting_fields(
            base, base_length, &append, 1, &fuzzy_length);
        free(base);
        base = fuzzy;
        base_length = fuzzy_length;
        if (!base) {
            LOGERR("Cannot configure fuzzy pinyin dictionaries");
            return false;
        }
    }

    size_t personalized_length = 0, context_length = 0;
    uint8_t *personalized = add_user_dictionary_to_setting(
        base, base_length, true, false, shortcuts, &personalized_length);
    uint8_t *context = add_user_dictionary_to_setting(
        base, base_length, false, true, shortcuts, &context_length);
    bool ok = personalized && context &&
        enroll_decoder_setting(personalized, personalized_length,
                               "zh-t-i0-pinyin-x-f0-delight") &&
        enroll_decoder_setting(personalized, personalized_length,
                               "zh-t-i0-pinyin") &&
        enroll_decoder_setting(context, context_length,
                               "zh-t-i0-pinyin-x-f0-delight-context");
    free(personalized);
    free(context);
    free(base);
    if (!ok) LOGERR("Decoder setting enrollment failed (fuzzy mask=%u)", fuzzy_groups);
    return ok;
}

// ── Public enrollment entry point ───────────────────────────────────────────

bool hmm_enroll_all(const char *pack_dir) {
    if (!pack_dir) return false;

    // 1. Enroll data pack
    bool ok = enroll_pack(pack_dir);
    LOG("enroll_pack → %s", ok ? "OK" : "FAILED (all methods)");

    // 2. Enroll empty mutable dictionaries (replicates MutableDictEnroller / kzw)
    if (g_enrollEmptyMutableDict && g_dm) {
        const struct { const char *name; int type; int capacity; } mut_dicts[] = {
            {HMM_LONG_PHRASE_DICT, 24, 0},
            {"contacts_dict_3_3", 24, 0},
            {"user_dict_3_3", 23, 0},
            {"shortcuts_dict_3_3", 24, 4},
            {"contacts_dict_3_3_english", 24, 0},
            {"user_dict_3_3_english", 23, 0},
            {"shortcuts_dict_3_3_english", 24, 4},
            {NULL, 0, 0}
        };
        for (int i = 0; mut_dicts[i].name; i++) {
            jstring jname = jni_NewStringUTF(g_env, mut_dicts[i].name);
            CRASH_PROTECT_BEGIN()
            jboolean r = g_enrollEmptyMutableDict(g_env, NULL, g_dm, jname,
                                                    (jint)mut_dicts[i].type, (jint)mut_dicts[i].capacity);
            LOGERR("enrollEmptyMutableDict('%s', type=%d, cap=%d) → %d",
                   mut_dicts[i].name, mut_dicts[i].type, mut_dicts[i].capacity, r);
            CRASH_PROTECT_END("nativeEnrollEmptyMutableDict")
        }
    }

    // 3. Enroll setting schemes (SettingScheme / aohv)
    bool setting_ok = hmm_enroll_decoder_settings(
        pack_dir, 0, HMM_PINYIN_FULL, false, true);
    jlong handles[] = { g_sm, 0 };

    if (g_loadBuiltInSettingScheme && !setting_ok) {
        const char *type_strs[] = { "zh-t-i0-pinyin", "zh-t-i0-pinyin-x-f0-delight", NULL };
        const char *loc_strs[]  = { "zh_CN", pack_dir, NULL };
        for (int hi = 0; !setting_ok && handles[hi]; hi++) {
            for (int ti = 0; !setting_ok && type_strs[ti]; ti++) {
                for (int li = 0; !setting_ok && loc_strs[li]; li++) {
                    jstring st = jni_NewStringUTF(g_env, type_strs[ti]);
                    jstring sl = jni_NewStringUTF(g_env, loc_strs[li]);
                    jbyteArray result = NULL;
                    CRASH_PROTECT_BEGIN()
                    result = g_loadBuiltInSettingScheme(g_env, NULL, handles[hi], st, sl);
                    LOGERR("loadBuiltInSettingScheme(handle=%lld,'%s','%s') → %p",
                        (long long)handles[hi], type_strs[ti], loc_strs[li], result);
                    CRASH_PROTECT_END("nativeLoadBuiltInSettingScheme")
                    if (result) setting_ok = true;
                }
            }
        }
    }
    LOGERR("setting scheme enrollment: %s", setting_ok ? "OK" : "FAILED");

    // 4. Enroll mutable dictionary accessor setting schemes (HmmEngineBuilder / nsg → y() method)
    if (g_enrollSettingScheme && g_sm) {
        static const struct { const char *accessor; const char *scheme_file; } mut_schemes[] = {
            {"zh_t_i0_pinyin_new_words_dictionary_accessor",     "pinyin_mutable_dictionary_accessor_setting_scheme"},
            {"zh_t_i0_pinyin_contacts_dictionary_accessor",      "pinyin_mutable_dictionary_accessor_setting_scheme"},
            {"zh_t_i0_pinyin_user_dictionary_accessor",          "pinyin_mutable_dictionary_accessor_setting_scheme"},
            {"zh_t_i0_pinyin_shortcuts_dictionary_accessor",     "shortcuts_mutable_dictionary_accessor_setting_scheme"},
            {"zh_t_i0_pinyin_user_dictionary_accessor",          "pinyin_mutable_dictionary_accessor_setting_scheme_secondary"},
            {"en_contacts_dictionary_accessor",                  "en_mutable_dictionary_accessor_setting_scheme"},
            {"en_user_dictionary_accessor",                      "en_mutable_dictionary_accessor_setting_scheme"},
            {"en_shortcut_dictionary_accessor",                  "shortcuts_mutable_dictionary_accessor_setting_scheme"},
            {NULL, NULL}
        };
        for (int mi = 0; mut_schemes[mi].accessor; mi++) {
            char mpath[4096];
            snprintf(mpath, sizeof(mpath), "%s/%s", pack_dir, mut_schemes[mi].scheme_file);
            FILE *mfp = fopen(mpath, "rb");
            if (!mfp) { LOGERR("  mut scheme '%s' not found", mut_schemes[mi].scheme_file); continue; }
            fseek(mfp, 0, SEEK_END);
            long msz = ftell(mfp);
            fseek(mfp, 0, SEEK_SET);
            uint8_t *mbuf = malloc((size_t)msz);
            fread(mbuf, 1, (size_t)msz, mfp);
            fclose(mfp);
            jbyteArray mba = jni_NewByteArray(g_env, (jsize)msz);
            jni_SetByteArrayRegion(g_env, mba, 0, (jsize)msz, (jbyte*)mbuf);
            free(mbuf);
            jstring macc = jni_NewStringUTF(g_env, mut_schemes[mi].accessor);
            jstring mloc = jni_NewStringUTF(g_env, "");
            CRASH_PROTECT_BEGIN()
            jboolean r = g_enrollSettingScheme(g_env, NULL, g_sm, macc, mloc, mba);
            LOGERR("enrollMutSettingScheme('%s','%s') → %d",
                mut_schemes[mi].accessor, mut_schemes[mi].scheme_file, r);
            CRASH_PROTECT_END("enrollMutSettingScheme")
        }
    }

    return ok;
}
