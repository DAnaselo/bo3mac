// Steam Workshop descriptions as plain text. The game's menus know nothing of Steam's markup and
// would show "[h1][b]Features[/b][/h1]" literally. See workshop_text.h.
//
// The game has markup of its own, and reads it without checking lengths: a long "[{...}]" (key
// name, g_100f47799) overflows a stack buffer, and "^H", "^I" (icons) copy as many bytes as the text
// says. Whoever writes a Workshop description controls that text, so none of it may get through.

#include "workshop_text.h"

#include <ctype.h>
#include <string.h>
#include <strings.h>

typedef enum TagKind {
    TAG_NONE,    // not Steam markup, such as "[ZM]" in a title: ordinary text
    TAG_INLINE,  // [b], [url=...]: dropped
    TAG_CELL,    // [td]: separates words
    TAG_BLOCK,   // [list], [code]: starts a line
    TAG_HEADING, // [h1]: starts a paragraph
    TAG_ITEM,    // [*]: starts a line with a dash
    TAG_MEDIA,   // [img]...[/img]: dropped with its content, which is an address
} TagKind;

static const struct { const char *name; TagKind kind; } k_tags[] = {
    { "b", TAG_INLINE }, { "i", TAG_INLINE }, { "u", TAG_INLINE }, { "strike", TAG_INLINE },
    { "spoiler", TAG_INLINE }, { "noparse", TAG_INLINE }, { "url", TAG_INLINE },
    { "td", TAG_CELL }, { "th", TAG_CELL },
    { "list", TAG_BLOCK }, { "olist", TAG_BLOCK }, { "quote", TAG_BLOCK }, { "code", TAG_BLOCK },
    { "table", TAG_BLOCK }, { "tr", TAG_BLOCK }, { "hr", TAG_BLOCK }, { "p", TAG_BLOCK },
    { "h1", TAG_HEADING }, { "h2", TAG_HEADING }, { "h3", TAG_HEADING },
    { "*", TAG_ITEM },
    { "img", TAG_MEDIA }, { "previewyoutube", TAG_MEDIA },
};

// Tags hold an address at most. Looking no further for their end keeps hostile text, such as a
// megabyte of "[img]", from freezing the game.
#define MAX_TAG 1024

typedef struct Tag {
    TagKind     kind;
    const char *name;
    int         closing;
    const char *end; // just past ']'
} Tag;

// Parse the tag at `p`, which points at '['.
static Tag parse_tag(const char *p) {
    Tag tag = { TAG_NONE, NULL, 0, p + 1 };
    const char *s = p + 1;
    if (*s == '/') { tag.closing = 1; s++; }
    const char *name = s;
    while (isalnum((unsigned char)*s) || *s == '*') s++;
    size_t len = (size_t)(s - name);
    // Only an address may follow the name: "[code red]" and "[b" are text.
    if (*s != ']' && *s != '=') return tag;
    const char *end = s;
    while (*end && *end != ']' && *end != '\n' && end - s < MAX_TAG) end++;
    if (*end != ']') return tag;
    for (size_t i = 0; i < sizeof(k_tags) / sizeof(k_tags[0]); i++) {
        if (strlen(k_tags[i].name) == len && strncasecmp(k_tags[i].name, name, len) == 0) {
            tag.kind = k_tags[i].kind;
            tag.name = k_tags[i].name;
            tag.end = end + 1;
            break;
        }
    }
    return tag;
}

// Just past the closing tag of a [img] or [previewyoutube]; without one, just past the opening tag.
static const char *skip_media(const Tag *open) {
    size_t len = strlen(open->name);
    for (const char *p = open->end; *p && p - open->end < MAX_TAG; p++) {
        if (p[0] == '[' && p[1] == '/' && strncasecmp(p + 2, open->name, len) == 0 && p[2 + len] == ']')
            return p + 3 + len;
    }
    return open->end;
}

typedef struct Writer {
    char  *dst;
    size_t cap; // without the terminator
    size_t len;
    int    lines; // line breaks owed before the next character
    int    space; // a space owed before the next character
    int    cut;
} Writer;

static void put(Writer *w, const char *s, size_t n) {
    size_t gap = w->len == 0 ? 0 : (size_t)(w->lines ? w->lines : w->space);
    if (w->cut || gap + n > w->cap - w->len) { w->cut = 1; return; }
    memset(w->dst + w->len, w->lines ? '\n' : ' ', gap);
    memcpy(w->dst + w->len + gap, s, n);
    w->len += gap + n;
    w->lines = w->space = 0;
}

static void owe_lines(Writer *w, int lines) {
    if (w->lines < lines) w->lines = lines;
}

// Bytes of the character at `s`, or 0 if the game cannot draw it: malformed (it would read past the
// end of the text), four bytes long (each byte would become a wrong letter) or invisible.
static size_t drawable_length(const char *s) {
    const unsigned char *u = (const unsigned char *)s;
    if (u[0] < 0x80) return 1;
    if (u[0] < 0xC2 || u[0] >= 0xF0 || (u[1] & 0xC0) != 0x80) return 0;
    if (u[0] < 0xE0) return 2;
    if ((u[2] & 0xC0) != 0x80) return 0;
    unsigned c = (u[0] & 0x0Fu) << 12 | (u[1] & 0x3Fu) << 6 | (u[2] & 0x3Fu);
    if (c < 0x800 || (c >= 0xD800 && c < 0xE000)) return 0;
    if ((c >= 0x200B && c <= 0x200F) || (c >= 0xFE00 && c <= 0xFE0F) || c == 0xFEFF) return 0;
    return 3;
}

// Would `c` complete "[{" or "$(", which start the game's own markup? This looks at the text
// written so far, because leaving something out can bring the two characters together.
static int completes_game_markup(const Writer *w, char c) {
    if (w->len == 0 || w->lines || w->space) return 0;
    char last = w->dst[w->len - 1];
    return (last == '[' && c == '{') || (last == '$' && c == '(');
}

// Make room for "..." after a whole word, or after a whole character in a very long word.
static void end_cut_text(Writer *w) {
    static const char dots[] = "...";
    size_t limit = w->cap > 3 ? w->cap - 3 : 0;
    if (w->len > limit) {
        size_t word = limit;
        while (word > 0 && limit - word < 24 && w->dst[word] != ' ' && w->dst[word] != '\n') word--;
        if (word == 0 || limit - word >= 24) {
            word = limit;
            while (word > 0 && ((unsigned char)w->dst[word] & 0xC0) == 0x80) word--;
        }
        w->len = word;
    }
    while (w->len > 0 && (w->dst[w->len - 1] == ' ' || w->dst[w->len - 1] == '\n')) w->len--;
    size_t n = w->cap - w->len < 3 ? w->cap - w->len : 3;
    memcpy(w->dst + w->len, dots, n);
    w->len += n;
}

size_t bo3_workshop_plain_text(const char *src, char *dst, size_t dst_size) {
    if (!dst || dst_size == 0) return 0;
    Writer w = { .dst = dst, .cap = dst_size - 1 };
    int after_block = 0; // Steam draws no blank line for the line break that ends a block tag's line

    for (const char *p = src ? src : ""; *p && !w.cut;) {
        unsigned char c = (unsigned char)*p;
        if (c == '\n') {
            if (!after_block) w.lines = w.lines < 2 ? w.lines + 1 : 2;
            after_block = 0;
            p++;
            continue;
        }
        if (c <= ' ' || c == 0x7F) {
            if (c == ' ' || c == '\t') w.space = 1;
            p++;
            continue;
        }
        Tag tag = { TAG_NONE, NULL, 0, NULL };
        if (c == '[') tag = parse_tag(p);
        switch (tag.kind) {
            case TAG_NONE: {
                if (c == '^') { // the game's colours and icons
                    p += isdigit((unsigned char)p[1]) ? 2 : 1;
                    continue;
                }
                size_t n = drawable_length(p);
                if (n > 0 && !completes_game_markup(&w, *p)) {
                    put(&w, p, n);
                    after_block = 0;
                }
                p += n > 0 ? n : 1;
                continue;
            }
            case TAG_INLINE:
                break;
            case TAG_CELL:
                w.space = 1;
                break;
            case TAG_HEADING:
                owe_lines(&w, tag.closing ? 1 : 2);
                after_block = 1;
                break;
            case TAG_BLOCK:
                owe_lines(&w, 1);
                after_block = 1;
                break;
            case TAG_ITEM:
                owe_lines(&w, 1);
                if (!tag.closing) {
                    put(&w, "-", 1);
                    w.space = 1;
                }
                break;
            case TAG_MEDIA:
                if (!tag.closing) tag.end = skip_media(&tag);
                break;
        }
        p = tag.end;
    }
    if (w.cut) end_cut_text(&w);
    dst[w.len] = '\0';
    return w.len;
}
