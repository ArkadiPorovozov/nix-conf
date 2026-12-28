/*
 * greet98 - tiny Win98-style console greeter for greetd.
 *
 * Replaces tuigreet (Rust) with a single C program that renders directly on
 * the Linux text console: +--+ frame, NixOS title, Monocraft TTY font, clock
 * and the selectable Win98 login styles (snowflake, DOS, animated stars).
 *
 * Protocol: greetd IPC over GREETD_SOCK (AF_UNIX, u32 native length + JSON).
 * No external libraries are required.
 */
#define _GNU_SOURCE

#include <errno.h>
#include <fcntl.h>
#include <locale.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <sys/un.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

#ifndef SESSION_CMD
#define SESSION_CMD "/run/current-system/sw/bin/niri-session"
#endif

/* Login visual style: 4 = Win98 snowflake, 6 = DOS terminal, 10 = animation. */
#ifndef GREET98_STYLE
#define GREET98_STYLE 10
#endif

#define LAST_USER_FILE "/var/cache/greet98/last-user"
#define MAX_USER 63
#define MAX_PASS 127
#define MAX_JSON (256u * 1024u)

/* Cell colours mapped to ANSI SGR through NixOS console.colors (Win98Dark). */
enum {
  COL_TEXT = 0,    /* normal white     = #a0a0a0 */
  COL_LOGO,        /* normal blue      = #555555 grey */
  COL_BORDER,      /* bright black     = #3a3a3a */
  COL_WHITE,       /* bright white     = #ffffff */
  COL_ERROR,       /* bright red       = #ff5555 */
  COL_SNOW_SOFT,   /* normal magenta   = #8a8a8a */
  COL_SNOW_MID,    /* normal cyan      = #bdbdbd */
  COL_SNOW_DARK,   /* bright blue      = #6f6f6f */
  COL_SNOW_LIGHT,  /* bright magenta   = #d8d8d8 */
  COL_SNOW_BRIGHT, /* bright cyan      = #f0f0f0 */
};

/* ASCII art copied from tuigreet's nixos background module. */
static const char *const LOGO_LARGE[] = {
  "         /  \\    \\   |   /",
  "        \\   \\    \\   \\ /   /",
  "         \\   \\    \\   /   /",
  "     |--       -   \\|   //   /\\",
  "    /---------------\\|  \\\\  /  \\",
  "      //  /        \\   \\/   /",
  "      /   /          \\  /   /",
  "//------   /            \\|    ----\\\\",
  " \\----    /\\            /   ------/",
  "      /   |  \\          /  /|",
  "    /|  /|\\|  \\\\-----------/----",
  "    \\ /    \\   \\               |",
  "     \\    /     \\--- \\   \\-   /",
  "         /   /   \\    \\   \\",
  "        |   / \\   \\    |   \\",
  "         \\ /   \\   \\    \\-/",
};
static const size_t LOGO_LARGE_COUNT = sizeof(LOGO_LARGE) / sizeof(LOGO_LARGE[0]);

static const char *const LOGO_MEDIUM[] = {
  "      |--\\  \\\\--\\ |--\\",
  "      \\|  \\  \\\\ \\/  |/",
  "    /---   ---\\\\   /   /",
  "   /-----------\\\\  \\  | \\",
  "     |--/      \\  |/  |",
  " -----/  |        |||  /---",
  "|       /          /       |",
  " ---/  / |        |  /-----",
  "   |  /|  \\|--------/----",
  "   \\|/  \\  \\\\           /",
  "      |/   \\\\---\\  ---/",
  "      /  |/|  \\  \\\\ ||",
  "       --   ---\\   --",
};
static const size_t LOGO_MEDIUM_COUNT = sizeof(LOGO_MEDIUM) / sizeof(LOGO_MEDIUM[0]);

static const char *const LOGO_COMPACT[] = {
  "     | \\   \\ \\ /  |",
  "      \\ \\   \\ \\| /",
  "   /---  ---\\\\  /  /|",
  "  /-----------|  |/  /",
  "    |  /      | /  /",
  "|      /        /      |",
  "   -/  / \\      | /|",
  "  \\ //|\\ \\\\   ---/  /",
  "   \\   /  |----  ---|",
  "      / /\\ |\\ \\| \\",
  "      \\ /    |   \\",
};
static const size_t LOGO_COMPACT_COUNT = sizeof(LOGO_COMPACT) / sizeof(LOGO_COMPACT[0]);

static const char *const LOGO_MID[] = {
  "    |-\\  --\\ /-/",
  "    --\\ |--\\ / /",
  "  /   --   \\ | /|\\",
  "   |//|    \\ / //",
  "\\--  /|      / ----\\",
  "   | // |    / |",
  "  |/  / \\-  --- -/",
  "     | | \\  | \\",
  "    |-/ \\-\\  \\-/",
};
static const size_t LOGO_MID_COUNT = sizeof(LOGO_MID) / sizeof(LOGO_MID[0]);

static const char *const LOGO_SMALL[] = {
  "  \\\\  \\\\ //",
  " ==\\\\__\\\\/ //",
  "  //   \\\\//",
  "==//     //==",
  "  //\\\\___//",
  "// /\\\\  \\\\==",
  "  // \\\\  \\\\",
};
static const size_t LOGO_SMALL_COUNT = sizeof(LOGO_SMALL) / sizeof(LOGO_SMALL[0]);

struct StrBuf {
  char *data;
  size_t len;
  size_t cap;
};

static volatile sig_atomic_t g_stop = 0;
static volatile sig_atomic_t g_winch = 0;
static struct termios g_orig_termios;
static int g_termios_saved = 0;

enum State { ST_USERNAME, ST_PASSWORD, ST_WORKING };
enum Context { CTX_CREATE, CTX_POST, CTX_START };
enum RespType { RESP_UNKNOWN, RESP_SUCCESS, RESP_ERROR, RESP_AUTH };

struct Resp {
  int type;
  char error_type[32];
  char auth_type[32];
  char auth_message[512];
};

struct App {
  int ipc_fd;
  int state;
  int auth_active;
  int preserve_message;
  int message_error;
  int ask_secret;
  int running;
  int success;
  char username[MAX_USER + 1];
  char password[MAX_PASS + 1];
  char prompt[64];
  char message[256];
};

static int write_all(int fd, const char *buf, size_t len)
{
  while (len > 0) {
    ssize_t n = write(fd, buf, len);
    if (n < 0) {
      if (errno == EINTR) {
        if (g_stop)
          return -1;
        continue;
      }
      return -1;
    }
    if (n == 0)
      return -1;
    buf += (size_t)n;
    len -= (size_t)n;
  }
  return 0;
}

static void sb_init(struct StrBuf *b)
{
  b->data = NULL;
  b->len = 0;
  b->cap = 0;
}

static void sb_free(struct StrBuf *b)
{
  free(b->data);
  b->data = NULL;
  b->len = 0;
  b->cap = 0;
}

static int sb_reserve(struct StrBuf *b, size_t extra)
{
  size_t need = b->len + extra + 1;
  size_t cap;
  char *p;

  if (need <= b->cap)
    return 0;
  cap = b->cap ? b->cap : 256;
  while (cap < need)
    cap *= 2;
  p = realloc(b->data, cap);
  if (!p)
    return -1;
  b->data = p;
  b->cap = cap;
  return 0;
}

static void sb_putn(struct StrBuf *b, const char *s, size_t n)
{
  if (sb_reserve(b, n) < 0)
    return;
  memcpy(b->data + b->len, s, n);
  b->len += n;
  b->data[b->len] = '\0';
}

static void sb_puts(struct StrBuf *b, const char *s)
{
  sb_putn(b, s, strlen(s));
}

static void sb_putc(struct StrBuf *b, char c)
{
  sb_putn(b, &c, 1);
}

static void sb_printf(struct StrBuf *b, const char *fmt, ...)
{
  char tmp[256];
  va_list ap;
  int n;

  va_start(ap, fmt);
  n = vsnprintf(tmp, sizeof tmp, fmt, ap);
  va_end(ap);
  if (n < 0)
    return;
  if ((size_t)n < sizeof tmp) {
    sb_putn(b, tmp, (size_t)n);
    return;
  }
  if (sb_reserve(b, (size_t)n) < 0)
    return;
  va_start(ap, fmt);
  vsnprintf(b->data + b->len, (size_t)n + 1, fmt, ap);
  va_end(ap);
  b->len += (size_t)n;
}

static void copy_cstr(char *dst, size_t cap, const char *src)
{
  size_t n;

  if (cap == 0)
    return;
  if (!src)
    src = "";
  n = strlen(src);
  if (n >= cap)
    n = cap - 1;
  memcpy(dst, src, n);
  dst[n] = '\0';
}

static void sb_json_string(struct StrBuf *b, const char *s)
{
  const unsigned char *p;

  sb_putc(b, '"');
  for (p = (const unsigned char *)s; *p; p++) {
    unsigned char c = *p;
    switch (c) {
    case '"':
      sb_puts(b, "\\\"");
      break;
    case '\\':
      sb_puts(b, "\\\\");
      break;
    case '\b':
      sb_puts(b, "\\b");
      break;
    case '\f':
      sb_puts(b, "\\f");
      break;
    case '\n':
      sb_puts(b, "\\n");
      break;
    case '\r':
      sb_puts(b, "\\r");
      break;
    case '\t':
      sb_puts(b, "\\t");
      break;
    default:
      if (c < 0x20)
        sb_printf(b, "\\u%04x", (unsigned)c);
      else
        sb_putc(b, (char)c);
      break;
    }
  }
  sb_putc(b, '"');
}

static int hexval(int c)
{
  if (c >= '0' && c <= '9')
    return c - '0';
  if (c >= 'a' && c <= 'f')
    return c - 'a' + 10;
  if (c >= 'A' && c <= 'F')
    return c - 'A' + 10;
  return -1;
}

static void utf8_append(char *out, size_t cap, size_t *len, uint32_t cp)
{
  unsigned char tmp[4];
  int n;
  int i;

  if (cp == 0 || cp > 0x10ffffu || (cp >= 0xd800u && cp <= 0xdfffu))
    cp = '?';
  if (cp < 0x80u) {
    tmp[0] = (unsigned char)cp;
    n = 1;
  } else if (cp < 0x800u) {
    tmp[0] = (unsigned char)(0xc0u | (cp >> 6));
    tmp[1] = (unsigned char)(0x80u | (cp & 0x3fu));
    n = 2;
  } else if (cp < 0x10000u) {
    tmp[0] = (unsigned char)(0xe0u | (cp >> 12));
    tmp[1] = (unsigned char)(0x80u | ((cp >> 6) & 0x3fu));
    tmp[2] = (unsigned char)(0x80u | (cp & 0x3fu));
    n = 3;
  } else {
    tmp[0] = (unsigned char)(0xf0u | (cp >> 18));
    tmp[1] = (unsigned char)(0x80u | ((cp >> 12) & 0x3fu));
    tmp[2] = (unsigned char)(0x80u | ((cp >> 6) & 0x3fu));
    tmp[3] = (unsigned char)(0x80u | (cp & 0x3fu));
    n = 4;
  }
  for (i = 0; i < n; i++) {
    if (*len + 1 < cap)
      out[(*len)++] = (char)tmp[i];
  }
}

/* Parse a JSON string at *p; returns pointer after closing quote or NULL. */
static const char *json_parse_string(const char *p, char *out, size_t cap)
{
  size_t len = 0;

  if (*p != '"')
    return NULL;
  p++;
  if (cap > 0)
    out[0] = '\0';
  while (*p && *p != '"') {
    if (*p == '\\') {
      unsigned char c;
      p++;
      if (!*p)
        return NULL;
      c = (unsigned char)*p++;
      switch (c) {
      case '"': case '\\': case '/':
        if (len + 1 < cap)
          out[len++] = (char)c;
        break;
      case 'b':
        if (len + 1 < cap)
          out[len++] = '\b';
        break;
      case 'f':
        if (len + 1 < cap)
          out[len++] = '\f';
        break;
      case 'n':
        if (len + 1 < cap)
          out[len++] = '\n';
        break;
      case 'r':
        if (len + 1 < cap)
          out[len++] = '\r';
        break;
      case 't':
        if (len + 1 < cap)
          out[len++] = '\t';
        break;
      case 'u': {
        int i;
        uint32_t cp = 0;
        for (i = 0; i < 4; i++) {
          int h = hexval((unsigned char)p[i]);
          if (h < 0)
            return NULL;
          cp = (cp << 4) | (uint32_t)h;
        }
        p += 4;
        if (cp >= 0xd800u && cp <= 0xdbffu && p[0] == '\\' && p[1] == 'u') {
          uint32_t lo = 0;
          int ok = 1;
          for (i = 0; i < 4; i++) {
            int h = hexval((unsigned char)p[2 + i]);
            if (h < 0) {
              ok = 0;
              break;
            }
            lo = (lo << 4) | (uint32_t)h;
          }
          if (ok && lo >= 0xdc00u && lo <= 0xdfffu) {
            cp = 0x10000u + ((cp - 0xd800u) << 10) + (lo - 0xdc00u);
            p += 6;
          }
        }
        utf8_append(out, cap, &len, cp);
        break;
      }
      default:
        if (len + 1 < cap)
          out[len++] = (char)c;
        break;
      }
    } else {
      if (len + 1 < cap)
        out[len++] = *p;
      p++;
    }
  }
  if (*p != '"')
    return NULL;
  p++;
  if (cap > 0)
    out[len] = '\0';
  return p;
}

static const char *json_skip_value(const char *p)
{
  while (*p && (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n'))
    p++;
  if (!*p)
    return NULL;
  if (*p == '"') {
    char tiny[2];
    return json_parse_string(p, tiny, sizeof tiny);
  }
  if (*p == '{' || *p == '[') {
    char open = *p;
    char close = open == '{' ? '}' : ']';
    p++;
    while (*p) {
      while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n' || *p == ',')
        p++;
      if (*p == close)
        return p + 1;
      p = json_skip_value(p);
      if (!p)
        return NULL;
      while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n')
        p++;
      if (*p == ':')
        p++;
    }
    return NULL;
  }
  while (*p && *p != ',' && *p != '}' && *p != ']' &&
         *p != ' ' && *p != '\t' && *p != '\r' && *p != '\n')
    p++;
  return p;
}

static void parse_response(const char *json, struct Resp *r)
{
  const char *p = json;

  memset(r, 0, sizeof *r);
  r->type = RESP_UNKNOWN;
  while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n')
    p++;
  if (*p != '{')
    return;
  p++;
  for (;;) {
    char key[48];
    char val[512];

    while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n')
      p++;
    if (*p == '}' || !*p)
      break;
    if (*p != '"')
      break;
    p = json_parse_string(p, key, sizeof key);
    if (!p)
      break;
    while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n')
      p++;
    if (*p != ':')
      break;
    p++;
    while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n')
      p++;
    if (*p == '"') {
      p = json_parse_string(p, val, sizeof val);
      if (!p)
        break;
      if (!strcmp(key, "type")) {
        if (!strcmp(val, "success"))
          r->type = RESP_SUCCESS;
        else if (!strcmp(val, "error"))
          r->type = RESP_ERROR;
        else if (!strcmp(val, "auth_message"))
          r->type = RESP_AUTH;
        else
          r->type = RESP_UNKNOWN;
      } else if (!strcmp(key, "error_type")) {
        copy_cstr(r->error_type, sizeof r->error_type, val);
      } else if (!strcmp(key, "auth_message_type")) {
        copy_cstr(r->auth_type, sizeof r->auth_type, val);
      } else if (!strcmp(key, "auth_message")) {
        copy_cstr(r->auth_message, sizeof r->auth_message, val);
      }
    } else {
      p = json_skip_value(p);
      if (!p)
        break;
    }
    while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n')
      p++;
    if (*p == ',') {
      p++;
      continue;
    }
    if (*p == '}')
      break;
    break;
  }
}

static int ipc_connect(void)
{
  const char *path = getenv("GREETD_SOCK");
  struct sockaddr_un addr;
  int attempt;

  if (!path || !*path)
    path = "/run/greetd-ipc";
  memset(&addr, 0, sizeof addr);
  addr.sun_family = AF_UNIX;
  if (strlen(path) >= sizeof addr.sun_path) {
    errno = ENAMETOOLONG;
    return -1;
  }
  memcpy(addr.sun_path, path, strlen(path) + 1);

  for (attempt = 0; attempt < 50; attempt++) {
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    int saved;
    if (fd < 0)
      return -1;
    if (connect(fd, (struct sockaddr *)&addr, sizeof addr) == 0)
      return fd;
    saved = errno;
    close(fd);
    if (saved == EINTR)
      continue;
    if (saved == ENOENT || saved == ECONNREFUSED || saved == EAGAIN) {
      struct timespec ts = { 0, 100 * 1000 * 1000 };
      nanosleep(&ts, NULL);
      if (g_stop)
        return -1;
      continue;
    }
    errno = saved;
    return -1;
  }
  errno = ECONNREFUSED;
  return -1;
}

static int ipc_send(int fd, const char *json)
{
  uint32_t len = (uint32_t)strlen(json);
  unsigned char hdr[4];

  memcpy(hdr, &len, sizeof hdr);
  if (write_all(fd, (const char *)hdr, sizeof hdr) < 0)
    return -1;
  return write_all(fd, json, len);
}

static char *ipc_recv(int fd)
{
  unsigned char hdr[4];
  size_t got = 0;
  uint32_t len;
  char *buf;
  size_t pos = 0;

  while (got < sizeof hdr) {
    ssize_t n = read(fd, hdr + got, sizeof hdr - got);
    if (n < 0) {
      if (errno == EINTR) {
        if (g_stop)
          return NULL;
        continue;
      }
      return NULL;
    }
    if (n == 0)
      return NULL;
    got += (size_t)n;
  }
  memcpy(&len, hdr, sizeof hdr);
  if (len == 0 || len > MAX_JSON)
    return NULL;
  buf = malloc((size_t)len + 1);
  if (!buf)
    return NULL;
  while (pos < len) {
    ssize_t n = read(fd, buf + pos, (size_t)len - pos);
    if (n < 0) {
      if (errno == EINTR) {
        if (g_stop) {
          free(buf);
          return NULL;
        }
        continue;
      }
      free(buf);
      return NULL;
    }
    if (n == 0) {
      free(buf);
      return NULL;
    }
    pos += (size_t)n;
  }
  buf[len] = '\0';
  return buf;
}

static int req_create(int fd, const char *username, int *auth_active)
{
  struct StrBuf b;
  int rc;

  sb_init(&b);
  sb_puts(&b, "{\"type\":\"create_session\",\"username\":");
  sb_json_string(&b, username);
  sb_puts(&b, "}");
  rc = ipc_send(fd, b.data);
  sb_free(&b);
  if (rc == 0)
    *auth_active = 1;
  return rc;
}

static int req_post(int fd, const char *response)
{
  struct StrBuf b;
  int rc;

  sb_init(&b);
  sb_puts(&b, "{\"type\":\"post_auth_message_response\",\"response\":");
  if (response)
    sb_json_string(&b, response);
  else
    sb_puts(&b, "null");
  sb_puts(&b, "}");
  rc = ipc_send(fd, b.data);
  sb_free(&b);
  return rc;
}

static int req_start(int fd)
{
  struct StrBuf b;
  int rc;

  sb_init(&b);
  sb_puts(&b, "{\"type\":\"start_session\",\"cmd\":[");
  sb_json_string(&b, SESSION_CMD);
  sb_puts(&b, "],\"env\":[]}");
  rc = ipc_send(fd, b.data);
  sb_free(&b);
  return rc;
}

static int req_cancel(int fd)
{
  return ipc_send(fd, "{\"type\":\"cancel_session\"}");
}

/* Cancel the session under configuration and consume its response, so the
 * greetd IPC stream stays in sync for the next CreateSession.  greetd keeps
 * a failed authentication session in `configuring`; without this request
 * every later CreateSession is rejected with "a session is already being
 * configured". */
static int cancel_active(struct App *app)
{
  char *raw;

  if (!app->auth_active)
    return 0;
  app->auth_active = 0;
  if (req_cancel(app->ipc_fd) < 0)
    return -1;
  raw = ipc_recv(app->ipc_fd);
  if (!raw)
    return -1;
  free(raw);
  return 0;
}

static void format_clock(char *buf, size_t cap)
{
  time_t now = time(NULL);
  struct tm tm;

  if (!localtime_r(&now, &tm)) {
    if (cap > 0)
      buf[0] = '\0';
    return;
  }
  if (strftime(buf, cap, "%a, %d %b %Y - %H:%M", &tm) == 0 && cap > 0)
    buf[0] = '\0';
}

static size_t utf8_count(const char *s)
{
  size_t n = 0;

  for (; *s; s++) {
    if (((unsigned char)*s & 0xc0u) != 0x80u)
      n++;
  }
  return n;
}

static void copy_str(char *dst, size_t cap, const char *src)
{
  copy_cstr(dst, cap, src);
}

static void make_prompt(const char *msg, char *out, size_t cap)
{
  char tmp[128];
  size_t len;
  char *start;
  size_t i;

  if (cap == 0)
    return;
  copy_str(tmp, sizeof tmp, msg ? msg : "");
  for (i = 0; tmp[i]; i++) {
    if ((unsigned char)tmp[i] < 0x20)
      tmp[i] = ' ';
  }
  len = strlen(tmp);
  while (len > 0 && tmp[len - 1] == ' ')
    tmp[--len] = '\0';
  start = tmp;
  while (*start == ' ')
    start++;
  if (!*start) {
    copy_str(out, cap, "Password:");
    return;
  }
  copy_str(out, cap, start);
  /* Keep labels short enough to leave room for password stars. */
  if (strlen(out) > 28)
    out[28] = '\0';
}

static void copy_message(char *dst, size_t cap, const char *src)
{
  size_t i;

  copy_str(dst, cap, src ? src : "");
  for (i = 0; dst[i]; i++) {
    if ((unsigned char)dst[i] < 0x20)
      dst[i] = ' ';
  }
}

static void get_size(int *cols, int *rows)
{
  struct winsize ws;

  *cols = 80;
  *rows = 25;
  if (ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0 &&
      ws.ws_row > 0 && ws.ws_col > 0) {
    *rows = ws.ws_row;
    *cols = ws.ws_col;
  }
}

struct Cell {
  char ch[5];
  unsigned char color;
};

struct Frame {
  int rows;
  int cols;
  struct Cell *cells;
};

static struct Cell *g_prev_cells = NULL;
static int g_prev_rows = 0;
static int g_prev_cols = 0;
static int g_prev_cursor_visible = 0;
static int g_prev_cursor_y = 0;
static int g_prev_cursor_x = 0;
static int g_force_full_redraw = 0;

static const char *color_sgr(unsigned char color)
{
  switch (color) {
  case COL_LOGO:
    return "\x1b[0;34;40m";
  case COL_BORDER:
    return "\x1b[0;1;30;40m";
  case COL_WHITE:
    return "\x1b[0;1;37;40m";
  case COL_ERROR:
    return "\x1b[0;1;31;40m";
  case COL_SNOW_SOFT:
    return "\x1b[0;35;40m";
  case COL_SNOW_MID:
    return "\x1b[0;36;40m";
  case COL_SNOW_DARK:
    return "\x1b[0;1;34;40m";
  case COL_SNOW_LIGHT:
    return "\x1b[0;1;35;40m";
  case COL_SNOW_BRIGHT:
    return "\x1b[0;1;36;40m";
  case COL_TEXT:
  default:
    return "\x1b[0;37;40m";
  }
}

static void frame_begin(struct Frame *f, int rows, int cols)
{
  size_t n;
  size_t i;

  if (rows < 1)
    rows = 1;
  if (cols < 1)
    cols = 1;
  n = (size_t)rows * (size_t)cols;
  f->cells = malloc(n * sizeof *f->cells);
  if (!f->cells) {
    f->rows = 0;
    f->cols = 0;
    return;
  }
  f->rows = rows;
  f->cols = cols;
  for (i = 0; i < n; i++) {
    f->cells[i].ch[0] = ' ';
    f->cells[i].ch[1] = '\0';
    f->cells[i].color = COL_TEXT;
  }
}

static void frame_end(struct Frame *f)
{
  free(f->cells);
  f->cells = NULL;
  f->rows = 0;
  f->cols = 0;
}

static size_t utf8_char_len(const char *p)
{
  unsigned char c = (unsigned char)*p;
  int n = 1;
  int i;

  if ((c & 0xe0u) == 0xc0u)
    n = 2;
  else if ((c & 0xf0u) == 0xe0u)
    n = 3;
  else if ((c & 0xf8u) == 0xf0u)
    n = 4;
  for (i = 1; i < n; i++) {
    if (!p[i] || ((unsigned char)p[i] & 0xc0u) != 0x80u) {
      n = 1;
      break;
    }
  }
  return (size_t)n;
}

static void emit_clipped(struct Frame *f, int y, int x, int maxw,
                         unsigned char color, const char *text)
{
  const char *p = text;
  int count = 0;

  if (!f->cells || y < 0 || y >= f->rows || x < 0 || maxw <= 0)
    return;
  while (*p && count < maxw) {
    int cx = x + count;
    size_t n;
    struct Cell *cell;

    if (cx >= f->cols)
      break;
    n = utf8_char_len(p);
    cell = &f->cells[(size_t)y * (size_t)f->cols + (size_t)cx];
    memcpy(cell->ch, p, n);
    cell->ch[n] = '\0';
    cell->color = color;
    p += n;
    count++;
  }
}

static void emit_at(struct Frame *f, int y, int x, unsigned char color,
                    const char *text)
{
  if (!f->cells || x < 0 || x >= f->cols)
    return;
  emit_clipped(f, y, x, f->cols - x, color, text);
}

static void emit_centered(struct Frame *f, int y, unsigned char color,
                          const char *text)
{
  int len = (int)utf8_count(text);
  int x;

  if (!f->cells || y < 0 || y >= f->rows || f->cols <= 0)
    return;
  if (len > f->cols)
    x = 0;
  else
    x = (f->cols - len) / 2;
  emit_clipped(f, y, x, f->cols - x, color, text);
}

static void draw_dashes(struct Frame *f, int y, int x, int count,
                        unsigned char color)
{
  char buf[128];

  if (count <= 0)
    return;
  if (count > (int)sizeof buf - 1)
    count = (int)sizeof buf - 1;
  memset(buf, '-', (size_t)count);
  buf[count] = '\0';
  emit_at(f, y, x, color, buf);
}

static void emit_blanks(struct Frame *f, int y, int x, int count)
{
  int i;

  if (!f->cells || y < 0 || y >= f->rows)
    return;
  for (i = 0; i < count; i++) {
    int cx = x + i;
    struct Cell *cell;
    if (cx < 0 || cx >= f->cols)
      continue;
    cell = &f->cells[(size_t)y * (size_t)f->cols + (size_t)cx];
    cell->ch[0] = ' ';
    cell->ch[1] = '\0';
    cell->color = COL_TEXT;
  }
}

/* Output only cells that changed since the previous frame.  This avoids the
 * full-screen clear (\x1b[2J) on every keypress/clock tick that made the
 * console flash and erased parts of the frame. */
static void flush_frame(const struct Frame *f, int cursor_visible,
                        int cursor_y, int cursor_x)
{
  struct StrBuf diff;
  struct StrBuf out;
  int full = 0;
  int cells_changed = 0;
  int cursor_changed;
  int y, x;
  int last_y = -1, last_x = -1;
  int active_color = -1;
  size_t count;

  if (!f->cells || f->rows <= 0 || f->cols <= 0)
    return;

  count = (size_t)f->rows * (size_t)f->cols;
  if (g_force_full_redraw || !g_prev_cells ||
      g_prev_rows != f->rows || g_prev_cols != f->cols) {
    full = 1;
    g_force_full_redraw = 0;
    free(g_prev_cells);
    g_prev_cells = malloc(count * sizeof *g_prev_cells);
    if (g_prev_cells) {
      g_prev_rows = f->rows;
      g_prev_cols = f->cols;
    } else {
      g_prev_rows = 0;
      g_prev_cols = 0;
    }
  }

  cursor_changed = cursor_visible != g_prev_cursor_visible ||
                   (cursor_visible &&
                    (cursor_y != g_prev_cursor_y ||
                     cursor_x != g_prev_cursor_x));

  sb_init(&diff);
  for (y = 0; y < f->rows; y++) {
    for (x = 0; x < f->cols; x++) {
      const struct Cell *cell =
          &f->cells[(size_t)y * (size_t)f->cols + (size_t)x];
      int changed;

      if (full) {
        changed = 1;
      } else {
        const struct Cell *old =
            &g_prev_cells[(size_t)y * (size_t)f->cols + (size_t)x];
        changed = old->color != cell->color ||
                  strcmp(old->ch, cell->ch) != 0;
      }
      if (!changed)
        continue;

      if (y != last_y || x != last_x) {
        sb_printf(&diff, "\x1b[%d;%dH", y + 1, x + 1);
        last_y = y;
        last_x = x;
      }
      if ((int)cell->color != active_color) {
        sb_puts(&diff, color_sgr(cell->color));
        active_color = (int)cell->color;
      }
      sb_puts(&diff, cell->ch);
      last_x++;
      cells_changed = 1;
    }
  }

  if (g_prev_cells && (full || cells_changed))
    memcpy(g_prev_cells, f->cells, count * sizeof *g_prev_cells);
  g_prev_cursor_visible = cursor_visible;
  if (cursor_visible) {
    g_prev_cursor_y = cursor_y;
    g_prev_cursor_x = cursor_x;
  }

  if (!cells_changed && !cursor_changed) {
    sb_free(&diff);
    return;
  }

  sb_init(&out);
  sb_puts(&out, "\x1b[?25l");
  if (diff.data && diff.len)
    sb_putn(&out, diff.data, diff.len);
  if (cursor_visible)
    sb_printf(&out, "\x1b[%d;%dH\x1b[?25h", cursor_y + 1, cursor_x + 1);
  sb_puts(&out, "\x1b[0m");
  if (out.data && out.len)
    write_all(STDOUT_FILENO, out.data, out.len);
  sb_free(&out);
  sb_free(&diff);
}

static void draw_app_snowflake(const struct App *app)
{
  int cols, rows;
  int clock_y;
  int use_box;
  int box_w = 0, box_h = 7, box_x = 0, box_y = 0;
  int show_cursor = 0;
  int cursor_y = 0, cursor_x = 0;
  char clockbuf[64];
  struct Frame fr;

  get_size(&cols, &rows);
  if (cols < 1)
    cols = 1;
  if (rows < 1)
    rows = 1;
  frame_begin(&fr, rows, cols);
  if (!fr.cells)
    return;

  format_clock(clockbuf, sizeof clockbuf);

  box_w = cols - 4;
  if (box_w > 52)
    box_w = 52;
  use_box = rows >= 11 && box_w >= 26;
  clock_y = use_box && rows >= 3 ? 1 : 0;
  if (clock_y < rows)
    emit_centered(&fr, clock_y, COL_TEXT, clockbuf);

  if (use_box) {
    int main_y = 2;
    int main_h = rows - 4;
    int label_x;
    int inner_right;

    if (main_h < box_h) {
      main_y = 0;
      main_h = rows;
    }
    box_x = (cols - box_w) / 2;
    box_y = main_y + (main_h - box_h) / 2;
    if (box_y < 0)
      box_y = 0;
    if (box_y + box_h > rows)
      box_y = rows - box_h;
    if (box_y < 0)
      box_y = 0;

    /* Snowflake in the area above the login box. */
    {
      int avail_h = box_y - 2;
      if (avail_h > 0) {
        const struct {
          const char *const *lines;
          size_t n;
        } logos[] = {
          { LOGO_LARGE, LOGO_LARGE_COUNT },
          { LOGO_MEDIUM, LOGO_MEDIUM_COUNT },
          { LOGO_COMPACT, LOGO_COMPACT_COUNT },
          { LOGO_MID, LOGO_MID_COUNT },
          { LOGO_SMALL, LOGO_SMALL_COUNT },
        };
        const char *const *chosen = NULL;
        size_t chosen_n = 0;
        int chosen_w = 0;
        size_t li;

        for (li = 0; li < sizeof logos / sizeof logos[0]; li++) {
          int w = 0;
          size_t k;
          if ((int)logos[li].n > avail_h)
            continue;
          for (k = 0; k < logos[li].n; k++) {
            int lw = (int)strlen(logos[li].lines[k]);
            if (lw > w)
              w = lw;
          }
          if (w <= cols) {
            chosen = logos[li].lines;
            chosen_n = logos[li].n;
            chosen_w = w;
            break;
          }
        }
        if (chosen) {
          int y0 = 2 + (avail_h - (int)chosen_n) / 2;
          int x0 = (cols - chosen_w) / 2;
          size_t k;
          if (x0 < 0)
            x0 = 0;
          /* Center the whole block, not each line: leading spaces in the
           * art are part of the drawing and must keep their columns. */
          for (k = 0; k < chosen_n; k++)
            emit_clipped(&fr, y0 + (int)k, x0, cols - x0, COL_LOGO,
                         chosen[k]);
        } else if (avail_h >= 1 && cols >= 5) {
          emit_centered(&fr, box_y - 1, COL_LOGO, "NixOS");
        }
      }
    }

    /* Window border with ASCII +--+ corners. */
    emit_at(&fr, box_y, box_x, COL_BORDER, "+");
    if (box_w >= 11) {
      emit_at(&fr, box_y, box_x + 1, COL_WHITE, " NixOS ");
      draw_dashes(&fr, box_y, box_x + 8, box_w - 9, COL_BORDER);
    } else {
      draw_dashes(&fr, box_y, box_x + 1, box_w - 2, COL_BORDER);
    }
    emit_at(&fr, box_y, box_x + box_w - 1, COL_BORDER, "+");
    emit_at(&fr, box_y + box_h - 1, box_x, COL_BORDER, "+");
    draw_dashes(&fr, box_y + box_h - 1, box_x + 1, box_w - 2, COL_BORDER);
    emit_at(&fr, box_y + box_h - 1, box_x + box_w - 1, COL_BORDER, "+");
    {
      int yy;
      for (yy = box_y + 1; yy < box_y + box_h - 1; yy++) {
        emit_at(&fr, yy, box_x, COL_BORDER, "|");
        emit_at(&fr, yy, box_x + box_w - 1, COL_BORDER, "|");
      }
    }

    label_x = box_x + 3;
    inner_right = box_x + box_w - 4;

    /* Username row. */
    emit_at(&fr, box_y + 2, label_x, COL_TEXT, "Username:");
    {
      int vx = label_x + 10;
      int maxw = inner_right - vx + 1;
      emit_clipped(&fr, box_y + 2, vx, maxw, COL_WHITE, app->username);
      if (app->state == ST_USERNAME) {
        size_t vlen = utf8_count(app->username);
        int col = vx + (int)(vlen > (size_t)maxw ? (size_t)maxw : vlen);
        if (col > inner_right + 1)
          col = inner_right + 1;
        show_cursor = 1;
        cursor_y = box_y + 2;
        cursor_x = col;
      }
    }

    /* Password row (stable height so the layout does not jump). */
    if (app->state == ST_PASSWORD ||
        (app->state == ST_WORKING && app->prompt[0])) {
      const char *plabel = app->prompt[0] ? app->prompt : "Password:";
      char plabel_disp[64];
      int label_room = inner_right - label_x + 1;
      int shown = (int)strlen(plabel);
      int vx;
      int maxw;
      char masked[MAX_PASS + 1];
      size_t i;
      size_t mlen = 0;

      if (label_room < 2)
        label_room = 2;
      if (shown > label_room - 8)
        shown = label_room - 8;
      if (shown < 1)
        shown = 1;
      if (shown > (int)sizeof plabel_disp - 1)
        shown = (int)sizeof plabel_disp - 1;
      memcpy(plabel_disp, plabel, (size_t)shown);
      plabel_disp[shown] = '\0';
      vx = label_x + shown + 1;
      maxw = inner_right - vx + 1;
      if (maxw < 1) {
        vx = inner_right;
        maxw = 1;
      }

      emit_clipped(&fr, box_y + 4, label_x, label_room, COL_TEXT, plabel_disp);
      if (app->ask_secret) {
        size_t stars = utf8_count(app->password);
        if (stars > MAX_PASS)
          stars = MAX_PASS;
        for (i = 0; i < stars; i++)
          masked[mlen++] = '*';
        masked[mlen] = '\0';
      } else {
        copy_str(masked, sizeof masked, app->password);
      }
      emit_clipped(&fr, box_y + 4, vx, maxw, COL_WHITE, masked);
      if (app->state == ST_PASSWORD) {
        size_t vlen = utf8_count(masked);
        int col = vx + (int)(vlen > (size_t)maxw ? (size_t)maxw : vlen);
        if (col > inner_right + 1)
          col = inner_right + 1;
        show_cursor = 1;
        cursor_y = box_y + 4;
        cursor_x = col;
      }
    }

    /* Message / working status under the window. */
    {
      int my = box_y + box_h + 1;
      const char *msg = app->message;
      unsigned char color = app->message_error ? COL_ERROR : COL_TEXT;
      if (my >= rows)
        my = rows - 1;
      if (my <= box_y + box_h - 1)
        my = rows > 0 ? rows - 1 : 0;
      if (app->state == ST_WORKING && !msg[0]) {
        msg = "Please wait...";
        color = COL_TEXT;
      }
      if (msg[0] && my >= 0 && my < rows)
        emit_centered(&fr, my, color, msg);
    }
  } else {
    /* Tiny terminal fallback. */
    int y = 0;
    int vx;

    if (rows > 1)
      emit_centered(&fr, 1, COL_LOGO, "NixOS");
    y = rows >= 3 ? 2 : 1;
    if (y < rows) {
      const char *label = "Username: ";
      int lw = (int)strlen(label);
      emit_clipped(&fr, y, 0, cols, COL_TEXT, label);
      vx = lw;
      if (vx < cols)
        emit_clipped(&fr, y, vx, cols - vx, COL_WHITE, app->username);
      if (app->state == ST_USERNAME) {
        size_t vlen = utf8_count(app->username);
        int col = vx + (int)(vlen > (size_t)(cols - vx) ?
                             (size_t)(cols - vx) : vlen);
        if (col >= cols)
          col = cols - 1;
        show_cursor = 1;
        cursor_y = y;
        cursor_x = col;
      }
    }
    y++;
    if (y < rows &&
        (app->state == ST_PASSWORD ||
         (app->state == ST_WORKING && app->prompt[0]))) {
      const char *plabel = app->prompt[0] ? app->prompt : "Password:";
      int lw = (int)strlen(plabel);
      char masked[MAX_PASS + 1];
      size_t i;
      size_t mlen = 0;
      emit_clipped(&fr, y, 0, cols, COL_TEXT, plabel);
      if (app->ask_secret) {
        size_t stars = utf8_count(app->password);
        if (stars > MAX_PASS)
          stars = MAX_PASS;
        for (i = 0; i < stars; i++)
          masked[mlen++] = '*';
        masked[mlen] = '\0';
      } else {
        copy_str(masked, sizeof masked, app->password);
      }
      vx = lw + 1;
      if (vx < cols)
        emit_clipped(&fr, y, vx, cols - vx, COL_WHITE, masked);
      if (app->state == ST_PASSWORD) {
        size_t vlen = utf8_count(masked);
        int col = vx + (int)(vlen > (size_t)(cols - vx) ?
                             (size_t)(cols - vx) : vlen);
        if (col >= cols)
          col = cols - 1;
        show_cursor = 1;
        cursor_y = y;
        cursor_x = col;
      }
      y++;
    }
    if (rows > 0) {
      const char *msg = app->message;
      unsigned char color = app->message_error ? COL_ERROR : COL_TEXT;
      if (app->state == ST_WORKING && !msg[0]) {
        msg = "Please wait...";
        color = COL_TEXT;
      }
      if (msg[0])
        emit_centered(&fr, rows - 1, color, msg);
    }
  }

  {
    int cur_visible = 0;
    if (show_cursor && rows > 0 && cols > 0) {
      if (cursor_y < 0)
        cursor_y = 0;
      if (cursor_y >= rows)
        cursor_y = rows - 1;
      if (cursor_x < 0)
        cursor_x = 0;
      if (cursor_x >= cols)
        cursor_x = cols - 1;
      cur_visible = 1;
    }
    flush_frame(&fr, cur_visible, cursor_y, cursor_x);
  }
  frame_end(&fr);
}

static void draw_app_dos(const struct App *app)
{
  int cols, rows;
  int show_cursor = 0;
  int cursor_y = 0, cursor_x = 0;
  struct Frame fr;
  int y;

  get_size(&cols, &rows);
  if (cols < 1)
    cols = 1;
  if (rows < 1)
    rows = 1;
  frame_begin(&fr, rows, cols);
  if (!fr.cells)
    return;

  /* DOS prompt: C:\NIXOS> login <username> */
  {
    const char *prompt = "C:\\NIXOS> login ";
    int plen = (int)strlen(prompt);
    emit_clipped(&fr, 0, 0, cols, COL_WHITE, prompt);
    if (plen < cols)
      emit_clipped(&fr, 0, plen, cols - plen, COL_WHITE, app->username);
    if (app->state == ST_USERNAME) {
      size_t vlen = utf8_count(app->username);
      int room = cols - plen;
      int col;
      if (room < 0)
        room = 0;
      col = plen + (int)(vlen > (size_t)room ? (size_t)room : vlen);
      if (col >= cols)
        col = cols - 1;
      show_cursor = 1;
      cursor_y = 0;
      cursor_x = col;
    }
  }

  y = 1;
  if (app->message[0] && y < rows) {
    unsigned char color = app->message_error ? COL_ERROR : COL_WHITE;
    emit_clipped(&fr, y, 0, cols, color, app->message);
    y++;
  } else if (app->state == ST_WORKING && y < rows) {
    emit_clipped(&fr, y, 0, cols, COL_WHITE, "Please wait...");
    y++;
  }

  if ((app->state == ST_PASSWORD ||
       (app->state == ST_WORKING && app->prompt[0])) &&
      y < rows) {
    const char *plabel = app->prompt[0] ? app->prompt : "Password:";
    int lw = (int)strlen(plabel);
    char masked[MAX_PASS + 1];
    size_t i;
    size_t mlen = 0;

    emit_clipped(&fr, y, 0, cols, COL_WHITE, plabel);
    emit_clipped(&fr, y, lw, cols - lw, COL_WHITE, " ");
    if (app->ask_secret) {
      size_t stars = utf8_count(app->password);
      if (stars > MAX_PASS)
        stars = MAX_PASS;
      for (i = 0; i < stars; i++)
        masked[mlen++] = '*';
      masked[mlen] = '\0';
    } else {
      copy_str(masked, sizeof masked, app->password);
    }
    emit_clipped(&fr, y, lw + 1, cols - (lw + 1), COL_WHITE, masked);
    if (app->state == ST_PASSWORD) {
      size_t vlen = utf8_count(masked);
      int room = cols - (lw + 1);
      int col;
      if (room < 0)
        room = 0;
      col = lw + 1 + (int)(vlen > (size_t)room ? (size_t)room : vlen);
      if (col >= cols)
        col = cols - 1;
      show_cursor = 1;
      cursor_y = y;
      cursor_x = col;
    }
  }

  {
    int cur_visible = 0;
    if (show_cursor && rows > 0 && cols > 0) {
      if (cursor_y < 0)
        cursor_y = 0;
      if (cursor_y >= rows)
        cursor_y = rows - 1;
      if (cursor_x < 0)
        cursor_x = 0;
      if (cursor_x >= cols)
        cursor_x = cols - 1;
      cur_visible = 1;
    }
    flush_frame(&fr, cur_visible, cursor_y, cursor_x);
  }
  frame_end(&fr);
}

#define ANIM_MAX 128
#define ANIM_FRAME_MS 125

struct AnimParticle {
  int x, y;
  int kind; /* 0 = static twinkling star, 1 = falling pixel */
  int delay;
  int speed;
  char glyph;
  unsigned char color;
};

static struct AnimParticle g_anim[ANIM_MAX];
static int g_anim_count = 0;
static int g_anim_cols = 0;
static int g_anim_rows = 0;
static uint32_t g_anim_tick = 0;
static uint32_t g_anim_rng = 0x98d0f3a1u;

static uint32_t anim_rand(void)
{
  uint32_t x = g_anim_rng;
  x ^= x << 13;
  x ^= x >> 17;
  x ^= x << 5;
  g_anim_rng = x ? x : 0x98d0f3a1u;
  return g_anim_rng;
}

static char anim_fall_glyph(void)
{
  static const char glyphs[] = "*+x.*+.x*.";
  return glyphs[anim_rand() % (sizeof glyphs - 1)];
}

static unsigned char anim_shade(void)
{
  static const unsigned char shades[] = {
    COL_WHITE, COL_WHITE, COL_SNOW_BRIGHT, COL_SNOW_BRIGHT,
    COL_SNOW_LIGHT, COL_SNOW_LIGHT, COL_SNOW_MID,
    COL_SNOW_SOFT, COL_SNOW_DARK, COL_LOGO
  };
  return shades[anim_rand() % (sizeof shades / sizeof shades[0])];
}

static void anim_seed_particles(int cols, int rows)
{
  int n, i;

  g_anim_cols = cols;
  g_anim_rows = rows;
  g_anim_tick = 0;
  n = (cols * rows) / 80;
  if (n < 10)
    n = 10;
  if (n > ANIM_MAX)
    n = ANIM_MAX;
  if (n > cols * rows)
    n = cols * rows;
  if (n < 0)
    n = 0;
  g_anim_count = n;
  for (i = 0; i < n; i++) {
    struct AnimParticle *p = &g_anim[i];
    p->x = (int)(anim_rand() % (uint32_t)(cols > 0 ? cols : 1));
    p->y = (int)(anim_rand() % (uint32_t)(rows > 0 ? rows : 1));
    if ((anim_rand() % 5u) == 0u) {
      p->kind = 0;
      p->delay = 0;
      p->speed = 0;
      p->glyph = '.';
      p->color = COL_BORDER;
    } else {
      p->kind = 1;
      p->glyph = anim_fall_glyph();
      p->color = anim_shade();
      p->speed = 2 + (int)(anim_rand() % 6u); /* 1-4 cells/sec at 8 FPS */
      p->delay = 1 + (int)(anim_rand() % (uint32_t)p->speed);
    }
  }
}

static void anim_step(void)
{
  int i;

  if (g_anim_cols <= 0 || g_anim_rows <= 0 || g_anim_count <= 0)
    return;
  g_anim_tick++;
  for (i = 0; i < g_anim_count; i++) {
    struct AnimParticle *p = &g_anim[i];
    if (p->kind == 0)
      continue;
    if (--p->delay > 0)
      continue;
    p->delay = p->speed;
    p->y++;
    if (p->y >= g_anim_rows) {
      p->y = 0;
      p->x = (int)(anim_rand() % (uint32_t)g_anim_cols);
      p->glyph = anim_fall_glyph();
      p->color = anim_shade();
      p->speed = 2 + (int)(anim_rand() % 6u);
      p->delay = 1 + (int)(anim_rand() % (uint32_t)p->speed);
    }
  }
}

static void anim_draw_background(struct Frame *f)
{
  int i;

  if (!f->cells)
    return;
  if (f->cols != g_anim_cols || f->rows != g_anim_rows || g_anim_count == 0)
    anim_seed_particles(f->cols, f->rows);
  for (i = 0; i < g_anim_count; i++) {
    const struct AnimParticle *p = &g_anim[i];
    const char *glyph = NULL;
    unsigned char color = COL_BORDER;
    char one[2];

    if (p->kind == 0) {
      unsigned phase =
          (unsigned)((g_anim_tick / (5u + (unsigned)(i % 4)) +
                      (unsigned)i) % 4u);
      if (phase == 0) {
        glyph = "+";
        color = COL_WHITE;
      } else if (phase == 1) {
        glyph = "*";
        color = COL_SNOW_BRIGHT;
      } else if (phase == 2) {
        glyph = ".";
        color = COL_SNOW_MID;
      } else {
        glyph = "+";
        color = COL_SNOW_SOFT;
      }
    } else {
      one[0] = p->glyph;
      one[1] = '\0';
      glyph = one;
      color = p->color;
    }
    emit_at(f, p->y, p->x, color, glyph);
  }
}

static void draw_app_animation(const struct App *app)
{
  int cols, rows;
  int clock_y;
  int use_box;
  int box_w = 0, box_h = 7, box_x = 0, box_y = 0;
  int show_cursor = 0;
  int cursor_y = 0, cursor_x = 0;
  char clockbuf[64];
  struct Frame fr;

  get_size(&cols, &rows);
  if (cols < 1)
    cols = 1;
  if (rows < 1)
    rows = 1;
  frame_begin(&fr, rows, cols);
  if (!fr.cells)
    return;

  anim_draw_background(&fr);
  format_clock(clockbuf, sizeof clockbuf);

  box_w = cols - 4;
  if (box_w > 52)
    box_w = 52;
  use_box = rows >= 11 && box_w >= 26;
  clock_y = use_box && rows >= 3 ? 1 : 0;
  if (clock_y < rows)
    emit_centered(&fr, clock_y, COL_TEXT, clockbuf);

  if (use_box) {
    int main_y = 2;
    int main_h = rows - 4;
    int label_x;
    int inner_right;
    int yy;

    if (main_h < box_h) {
      main_y = 0;
      main_h = rows;
    }
    box_x = (cols - box_w) / 2;
    box_y = main_y + (main_h - box_h) / 2;
    if (box_y < 0)
      box_y = 0;
    if (box_y + box_h > rows)
      box_y = rows - box_h;
    if (box_y < 0)
      box_y = 0;

    /* White NixOS ASCII icon above the login box. */
    {
      int avail_h = box_y - 2;
      if (avail_h > 0) {
        const struct {
          const char *const *lines;
          size_t n;
        } logos[] = {
          { LOGO_LARGE, LOGO_LARGE_COUNT },
          { LOGO_MEDIUM, LOGO_MEDIUM_COUNT },
          { LOGO_COMPACT, LOGO_COMPACT_COUNT },
          { LOGO_MID, LOGO_MID_COUNT },
          { LOGO_SMALL, LOGO_SMALL_COUNT },
        };
        const char *const *chosen = NULL;
        size_t chosen_n = 0;
        int chosen_w = 0;
        size_t li;

        for (li = 0; li < sizeof logos / sizeof logos[0]; li++) {
          int w = 0;
          size_t k;
          if ((int)logos[li].n > avail_h)
            continue;
          for (k = 0; k < logos[li].n; k++) {
            int lw = (int)strlen(logos[li].lines[k]);
            if (lw > w)
              w = lw;
          }
          if (w <= cols) {
            chosen = logos[li].lines;
            chosen_n = logos[li].n;
            chosen_w = w;
            break;
          }
        }
        if (chosen) {
          int y0 = 2 + (avail_h - (int)chosen_n) / 2;
          int x0 = (cols - chosen_w) / 2;
          size_t k;
          if (x0 < 0)
            x0 = 0;
          for (k = 0; k < chosen_n; k++)
            emit_clipped(&fr, y0 + (int)k, x0, cols - x0, COL_WHITE,
                         chosen[k]);
        } else if (avail_h >= 1 && cols >= 5) {
          emit_centered(&fr, box_y - 1, COL_WHITE, "NixOS");
        }
      }
    }

    /* Opaque login window over the animated background. */
    for (yy = box_y; yy < box_y + box_h; yy++)
      emit_blanks(&fr, yy, box_x, box_w);

    emit_at(&fr, box_y, box_x, COL_BORDER, "+");
    if (box_w >= 11) {
      emit_at(&fr, box_y, box_x + 1, COL_WHITE, " NixOS ");
      draw_dashes(&fr, box_y, box_x + 8, box_w - 9, COL_BORDER);
    } else {
      draw_dashes(&fr, box_y, box_x + 1, box_w - 2, COL_BORDER);
    }
    emit_at(&fr, box_y, box_x + box_w - 1, COL_BORDER, "+");
    emit_at(&fr, box_y + box_h - 1, box_x, COL_BORDER, "+");
    draw_dashes(&fr, box_y + box_h - 1, box_x + 1, box_w - 2, COL_BORDER);
    emit_at(&fr, box_y + box_h - 1, box_x + box_w - 1, COL_BORDER, "+");
    for (yy = box_y + 1; yy < box_y + box_h - 1; yy++) {
      emit_at(&fr, yy, box_x, COL_BORDER, "|");
      emit_at(&fr, yy, box_x + box_w - 1, COL_BORDER, "|");
    }

    label_x = box_x + 3;
    inner_right = box_x + box_w - 4;

    /* Username row. */
    emit_at(&fr, box_y + 2, label_x, COL_TEXT, "Username:");
    {
      int vx = label_x + 10;
      int maxw = inner_right - vx + 1;
      emit_clipped(&fr, box_y + 2, vx, maxw, COL_WHITE, app->username);
      if (app->state == ST_USERNAME) {
        size_t vlen = utf8_count(app->username);
        int col = vx + (int)(vlen > (size_t)maxw ? (size_t)maxw : vlen);
        if (col > inner_right + 1)
          col = inner_right + 1;
        show_cursor = 1;
        cursor_y = box_y + 2;
        cursor_x = col;
      }
    }

    /* Password row. */
    if (app->state == ST_PASSWORD ||
        (app->state == ST_WORKING && app->prompt[0])) {
      const char *plabel = app->prompt[0] ? app->prompt : "Password:";
      char plabel_disp[64];
      int label_room = inner_right - label_x + 1;
      int shown = (int)strlen(plabel);
      int vx;
      int maxw;
      char masked[MAX_PASS + 1];
      size_t i;
      size_t mlen = 0;

      if (label_room < 2)
        label_room = 2;
      if (shown > label_room - 8)
        shown = label_room - 8;
      if (shown < 1)
        shown = 1;
      if (shown > (int)sizeof plabel_disp - 1)
        shown = (int)sizeof plabel_disp - 1;
      memcpy(plabel_disp, plabel, (size_t)shown);
      plabel_disp[shown] = '\0';
      vx = label_x + shown + 1;
      maxw = inner_right - vx + 1;
      if (maxw < 1) {
        vx = inner_right;
        maxw = 1;
      }

      emit_clipped(&fr, box_y + 4, label_x, label_room, COL_TEXT, plabel_disp);
      if (app->ask_secret) {
        size_t stars = utf8_count(app->password);
        if (stars > MAX_PASS)
          stars = MAX_PASS;
        for (i = 0; i < stars; i++)
          masked[mlen++] = '*';
        masked[mlen] = '\0';
      } else {
        copy_str(masked, sizeof masked, app->password);
      }
      emit_clipped(&fr, box_y + 4, vx, maxw, COL_WHITE, masked);
      if (app->state == ST_PASSWORD) {
        size_t vlen = utf8_count(masked);
        int col = vx + (int)(vlen > (size_t)maxw ? (size_t)maxw : vlen);
        if (col > inner_right + 1)
          col = inner_right + 1;
        show_cursor = 1;
        cursor_y = box_y + 4;
        cursor_x = col;
      }
    }

    /* Message / working status under the window. */
    {
      int my = box_y + box_h + 1;
      const char *msg = app->message;
      unsigned char color = app->message_error ? COL_ERROR : COL_TEXT;
      if (my >= rows)
        my = rows - 1;
      if (my <= box_y + box_h - 1)
        my = rows > 0 ? rows - 1 : 0;
      if (app->state == ST_WORKING && !msg[0]) {
        msg = "Please wait...";
        color = COL_TEXT;
      }
      if (msg[0] && my >= 0 && my < rows) {
        emit_blanks(&fr, my, 0, cols);
        emit_centered(&fr, my, color, msg);
      }
    }
  } else {
    /* Tiny terminal fallback. */
    int y = 0;
    int vx;

    y = rows >= 3 ? 2 : 1;
    if (y < rows) {
      const char *label = "Username: ";
      int lw = (int)strlen(label);
      emit_blanks(&fr, y, 0, cols);
      emit_clipped(&fr, y, 0, cols, COL_TEXT, label);
      vx = lw;
      if (vx < cols)
        emit_clipped(&fr, y, vx, cols - vx, COL_WHITE, app->username);
      if (app->state == ST_USERNAME) {
        size_t vlen = utf8_count(app->username);
        int col = vx + (int)(vlen > (size_t)(cols - vx) ?
                             (size_t)(cols - vx) : vlen);
        if (col >= cols)
          col = cols - 1;
        show_cursor = 1;
        cursor_y = y;
        cursor_x = col;
      }
    }
    y++;
    if (y < rows &&
        (app->state == ST_PASSWORD ||
         (app->state == ST_WORKING && app->prompt[0]))) {
      const char *plabel = app->prompt[0] ? app->prompt : "Password:";
      int lw = (int)strlen(plabel);
      char masked[MAX_PASS + 1];
      size_t i;
      size_t mlen = 0;
      emit_blanks(&fr, y, 0, cols);
      emit_clipped(&fr, y, 0, cols, COL_TEXT, plabel);
      if (app->ask_secret) {
        size_t stars = utf8_count(app->password);
        if (stars > MAX_PASS)
          stars = MAX_PASS;
        for (i = 0; i < stars; i++)
          masked[mlen++] = '*';
        masked[mlen] = '\0';
      } else {
        copy_str(masked, sizeof masked, app->password);
      }
      vx = lw + 1;
      if (vx < cols)
        emit_clipped(&fr, y, vx, cols - vx, COL_WHITE, masked);
      if (app->state == ST_PASSWORD) {
        size_t vlen = utf8_count(masked);
        int col = vx + (int)(vlen > (size_t)(cols - vx) ?
                             (size_t)(cols - vx) : vlen);
        if (col >= cols)
          col = cols - 1;
        show_cursor = 1;
        cursor_y = y;
        cursor_x = col;
      }
      y++;
    }
    if (rows > 0) {
      const char *msg = app->message;
      unsigned char color = app->message_error ? COL_ERROR : COL_TEXT;
      if (app->state == ST_WORKING && !msg[0]) {
        msg = "Please wait...";
        color = COL_TEXT;
      }
      if (msg[0]) {
        emit_blanks(&fr, rows - 1, 0, cols);
        emit_centered(&fr, rows - 1, color, msg);
      }
    }
  }

  {
    int cur_visible = 0;
    if (show_cursor && rows > 0 && cols > 0) {
      if (cursor_y < 0)
        cursor_y = 0;
      if (cursor_y >= rows)
        cursor_y = rows - 1;
      if (cursor_x < 0)
        cursor_x = 0;
      if (cursor_x >= cols)
        cursor_x = cols - 1;
      cur_visible = 1;
    }
    flush_frame(&fr, cur_visible, cursor_y, cursor_x);
  }
  frame_end(&fr);
}

static void draw_app(const struct App *app)
{
  switch (GREET98_STYLE) {
  case 4:
    draw_app_snowflake(app);
    break;
  case 6:
    draw_app_dos(app);
    break;
  case 10:
  default:
    draw_app_animation(app);
    break;
  }
}

static void reset_to_username(struct App *app, const char *msg, int is_error)
{
  app->auth_active = 0;
  app->state = ST_USERNAME;
  app->password[0] = '\0';
  app->prompt[0] = '\0';
  app->preserve_message = 0;
  app->message_error = is_error;
  copy_message(app->message, sizeof app->message, msg ? msg : "");
}

static void fail_connection(struct App *app)
{
  reset_to_username(app, "greetd connection lost", 1);
  draw_app(app);
}

static void handle_response(struct App *app, const struct Resp *initial,
                            int context, int after_start);
static void start_session_flow(struct App *app);
static void submit_username(struct App *app);
static void submit_password(struct App *app);
static void cancel_current(struct App *app);
static void save_last_user(const char *username);

static void start_session_flow(struct App *app)
{
  char *raw;
  struct Resp r;

  app->state = ST_WORKING;
  app->message_error = 0;
  if (!app->message[0])
    copy_message(app->message, sizeof app->message, "Starting session...");
  draw_app(app);
  app->auth_active = 0;
  if (req_start(app->ipc_fd) < 0) {
    fail_connection(app);
    return;
  }
  raw = ipc_recv(app->ipc_fd);
  if (!raw) {
    fail_connection(app);
    return;
  }
  parse_response(raw, &r);
  free(raw);
  handle_response(app, &r, CTX_START, 1);
}

static void handle_response(struct App *app, const struct Resp *initial,
                            int context, int after_start)
{
  struct Resp r = *initial;
  int guard;

  for (guard = 0; guard < 32 && app->running; guard++) {
    if (r.type == RESP_SUCCESS) {
      if (after_start) {
        save_last_user(app->username);
        app->success = 1;
        app->running = 0;
        return;
      }
      app->message[0] = '\0';
      app->message_error = 0;
      start_session_flow(app);
      return;
    }

    if (r.type == RESP_ERROR) {
      int auth_error = !strcmp(r.error_type, "auth_error");
      if (after_start) {
        app->auth_active = 0;
        reset_to_username(app, "Could not start session", 1);
        draw_app(app);
        return;
      }
      /* greetd leaves a failed auth session in its configuring slot; cancel
       * it and consume the cancel reply before trying any new login. */
      if (cancel_active(app) < 0) {
        fail_connection(app);
        return;
      }
      if (auth_error) {
        char *raw;
        app->password[0] = '\0';
        app->prompt[0] = '\0';
        copy_message(app->message, sizeof app->message, "Login incorrect");
        app->message_error = 1;
        app->preserve_message = 1;
        app->state = ST_WORKING;
        draw_app(app);
        if (req_create(app->ipc_fd, app->username, &app->auth_active) < 0) {
          fail_connection(app);
          return;
        }
        raw = ipc_recv(app->ipc_fd);
        if (!raw) {
          fail_connection(app);
          return;
        }
        parse_response(raw, &r);
        free(raw);
        context = CTX_CREATE;
        continue;
      }
      reset_to_username(app, "Login failed", 1);
      draw_app(app);
      return;
    }

    if (r.type == RESP_AUTH) {
      if (!strcmp(r.auth_type, "secret") ||
          !strcmp(r.auth_type, "visible")) {
        if (context == CTX_CREATE && !app->preserve_message) {
          app->message[0] = '\0';
          app->message_error = 0;
        }
        app->preserve_message = 0;
        make_prompt(r.auth_message, app->prompt, sizeof app->prompt);
        app->ask_secret = !strcmp(r.auth_type, "secret");
        app->password[0] = '\0';
        app->auth_active = 1;
        app->state = ST_PASSWORD;
        draw_app(app);
        return;
      }
      /* PAM Info/Error prompt: show the message and acknowledge with null. */
      app->preserve_message = 0;
      copy_message(app->message, sizeof app->message, r.auth_message);
      app->message_error = !strcmp(r.auth_type, "error");
      app->state = ST_WORKING;
      draw_app(app);
      if (req_post(app->ipc_fd, NULL) < 0) {
        fail_connection(app);
        return;
      }
      {
        char *raw = ipc_recv(app->ipc_fd);
        if (!raw) {
          fail_connection(app);
          return;
        }
        parse_response(raw, &r);
        free(raw);
      }
      continue;
    }

    if (app->auth_active && cancel_active(app) < 0) {
      fail_connection(app);
      return;
    }
    reset_to_username(app, "Bad response from greetd", 1);
    draw_app(app);
    return;
  }
  if (app->running) {
    if (cancel_active(app) < 0) {
      fail_connection(app);
      return;
    }
    reset_to_username(app, "Too many prompts from greetd", 1);
    draw_app(app);
  }
}

static void submit_username(struct App *app)
{
  char *raw;
  struct Resp r;

  if (!app->username[0]) {
    copy_message(app->message, sizeof app->message, "Enter username");
    app->message_error = 1;
    draw_app(app);
    return;
  }
  app->message[0] = '\0';
  app->message_error = 0;
  app->preserve_message = 0;
  app->password[0] = '\0';
  app->prompt[0] = '\0';
  app->state = ST_WORKING;
  draw_app(app);

  if (req_create(app->ipc_fd, app->username, &app->auth_active) < 0) {
    fail_connection(app);
    return;
  }
  raw = ipc_recv(app->ipc_fd);
  if (!raw) {
    fail_connection(app);
    return;
  }
  parse_response(raw, &r);
  free(raw);
  handle_response(app, &r, CTX_CREATE, 0);
}

static void submit_password(struct App *app)
{
  char *raw;
  struct Resp r;

  app->message[0] = '\0';
  app->message_error = 0;
  app->preserve_message = 0;
  app->state = ST_WORKING;
  draw_app(app);

  if (req_post(app->ipc_fd, app->password) < 0) {
    fail_connection(app);
    return;
  }
  raw = ipc_recv(app->ipc_fd);
  if (!raw) {
    fail_connection(app);
    return;
  }
  parse_response(raw, &r);
  free(raw);
  handle_response(app, &r, CTX_POST, 0);
}

static void cancel_current(struct App *app)
{
  if (cancel_active(app) < 0) {
    fail_connection(app);
    return;
  }
  reset_to_username(app, "", 0);
}

static void load_last_user(struct App *app)
{
  FILE *f = fopen(LAST_USER_FILE, "r");
  char line[MAX_USER + 1];

  if (!f)
    return;
  if (fgets(line, sizeof line, f)) {
    char *nl = strpbrk(line, "\r\n");
    int ok = 1;
    unsigned char *p;
    if (nl)
      *nl = '\0';
    for (p = (unsigned char *)line; *p; p++) {
      if (*p < 0x20 || *p == 0x7f) {
        ok = 0;
        break;
      }
    }
    if (ok && line[0])
      copy_str(app->username, sizeof app->username, line);
  }
  fclose(f);
}

static void save_last_user(const char *username)
{
  int fd = open(LAST_USER_FILE, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
  if (fd < 0)
    return;
  write_all(fd, username, strlen(username));
  write_all(fd, "\n", 1);
  close(fd);
}

static void buffer_append(char *buf, size_t max, unsigned char c)
{
  size_t len = strlen(buf);
  if (len < max) {
    buf[len] = (char)c;
    buf[len + 1] = '\0';
  }
}

static void buffer_backspace(char *buf)
{
  size_t len = strlen(buf);
  if (len == 0)
    return;
  len--;
  while (len > 0 && ((unsigned char)buf[len] & 0xc0u) == 0x80u)
    len--;
  buf[len] = '\0';
}

static int handle_escape(int *esc, unsigned char c)
{
  if (*esc == 0) {
    if (c == 0x1b) {
      *esc = 1;
      return 1;
    }
    return 0;
  }
  if (*esc == 1) {
    if (c == '[' || c == 'O') {
      *esc = 2;
      return 1;
    }
    *esc = 0;
    if (c == 0x1b) {
      *esc = 1;
      return 1;
    }
    return 0;
  }
  if (*esc == 2) {
    if (c >= 0x40 && c <= 0x7e)
      *esc = 0;
    return 1;
  }
  *esc = 0;
  return 0;
}

static void process_byte(struct App *app, int *esc, unsigned char c)
{
  if (handle_escape(esc, c))
    return;

  if (c == 0x03) { /* Ctrl+C */
    if (app->state == ST_PASSWORD) {
      cancel_current(app);
    } else if (app->state == ST_USERNAME) {
      app->username[0] = '\0';
      app->message[0] = '\0';
      app->message_error = 0;
    }
    draw_app(app);
    return;
  }

  if (app->state == ST_USERNAME) {
    if (c == '\r' || c == '\n') {
      submit_username(app);
      return;
    }
    if (c == 127 || c == 8)
      buffer_backspace(app->username);
    else if (c == 21) /* Ctrl+U */
      app->username[0] = '\0';
    else if (c >= 0x20 && c != 0x7f)
      buffer_append(app->username, MAX_USER, c);
    else
      return;
    draw_app(app);
    return;
  }

  if (app->state == ST_PASSWORD) {
    if (c == '\r' || c == '\n') {
      submit_password(app);
      return;
    }
    if (c == 127 || c == 8)
      buffer_backspace(app->password);
    else if (c == 21) /* Ctrl+U */
      app->password[0] = '\0';
    else if (c >= 0x20 && c != 0x7f)
      buffer_append(app->password, MAX_PASS, c);
    else
      return;
    draw_app(app);
  }
}

static void term_cleanup(void)
{
  static const char seq[] = "\x1b[0m\x1b[?25h\x1b[?7h\x1b[?1049l";
  if (g_termios_saved) {
    tcsetattr(STDIN_FILENO, TCSAFLUSH, &g_orig_termios);
    g_termios_saved = 0;
  }
  write_all(STDOUT_FILENO, seq, sizeof seq - 1);
}

static int term_setup(void)
{
  struct termios raw;

  if (!isatty(STDIN_FILENO))
    return -1;
  if (tcgetattr(STDIN_FILENO, &g_orig_termios) < 0)
    return -1;
  raw = g_orig_termios;
  cfmakeraw(&raw);
  raw.c_cc[VMIN] = 1;
  raw.c_cc[VTIME] = 0;
  if (tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw) < 0)
    return -1;
  g_termios_saved = 1;
  {
    static const char seq[] = "\x1b[?1049h\x1b[?7l\x1b[?25l\x1b[0m\x1b[40m\x1b[2J";
    if (write_all(STDOUT_FILENO, seq, sizeof seq - 1) < 0)
      return -1;
  }
  return 0;
}

static void on_signal(int sig)
{
  if (sig == SIGWINCH)
    g_winch = 1;
  else
    g_stop = 1;
}

static int setup_signals(void)
{
  struct sigaction sa;
  struct sigaction ign;

  memset(&sa, 0, sizeof sa);
  sigemptyset(&sa.sa_mask);
  sa.sa_handler = on_signal;
  sa.sa_flags = 0;
  if (sigaction(SIGWINCH, &sa, NULL) < 0)
    return -1;
  if (sigaction(SIGTERM, &sa, NULL) < 0)
    return -1;
  if (sigaction(SIGINT, &sa, NULL) < 0)
    return -1;
  if (sigaction(SIGHUP, &sa, NULL) < 0)
    return -1;
  memset(&ign, 0, sizeof ign);
  sigemptyset(&ign.sa_mask);
  ign.sa_handler = SIG_IGN;
  sigaction(SIGPIPE, &ign, NULL);
  return 0;
}

int main(void)
{
  struct App app;
  int esc = 0;
  char last_clock[64];

  memset(&app, 0, sizeof app);
  app.ipc_fd = -1;
  app.state = ST_USERNAME;
  app.running = 1;
  app.ask_secret = 1;
  setlocale(LC_TIME, "");

  if (setup_signals() < 0) {
    fprintf(stderr, "greet98: cannot install signal handlers: %s\n",
            strerror(errno));
    return 1;
  }
  app.ipc_fd = ipc_connect();
  if (app.ipc_fd < 0) {
    fprintf(stderr, "greet98: cannot connect to greetd: %s\n",
            strerror(errno));
    return 1;
  }
  if (term_setup() < 0) {
    int saved = errno;
    fprintf(stderr, "greet98: cannot set up tty: %s\n", strerror(saved));
    if (g_termios_saved)
      term_cleanup();
    close(app.ipc_fd);
    return 1;
  }

  load_last_user(&app);
  format_clock(last_clock, sizeof last_clock);
  /* If the last user is known, start greetd auth immediately so the cursor
   * lands on Password instead of waiting for Enter on Username. */
  if (app.username[0])
    submit_username(&app);
  else
    draw_app(&app);

  while (app.running && !g_stop) {
    struct pollfd pfd;
    int pr;
    int poll_ms = (GREET98_STYLE == 10) ? ANIM_FRAME_MS : 500;

    if (g_winch) {
      g_winch = 0;
      g_force_full_redraw = 1;
      draw_app(&app);
    }

    pfd.fd = STDIN_FILENO;
    pfd.events = POLLIN;
    pfd.revents = 0;
    pr = poll(&pfd, 1, poll_ms);
    if (pr < 0) {
      if (errno == EINTR)
        continue;
      break;
    }
    if (pr == 0) {
      char clk[64];
      int redraw = 0;
      if (GREET98_STYLE == 10) {
        anim_step();
        redraw = 1;
      }
      format_clock(clk, sizeof clk);
      if (strcmp(clk, last_clock) != 0) {
        copy_str(last_clock, sizeof last_clock, clk);
        redraw = 1;
      }
      if (redraw)
        draw_app(&app);
      continue;
    }
    if (pfd.revents & (POLLIN | POLLHUP | POLLERR)) {
      unsigned char buf[64];
      ssize_t n = read(STDIN_FILENO, buf, sizeof buf);
      ssize_t i;
      if (n < 0) {
        if (errno == EINTR)
          continue;
        break;
      }
      if (n == 0)
        break;
      for (i = 0; i < n && app.running && !g_stop; i++)
        process_byte(&app, &esc, buf[i]);
    }
  }

  term_cleanup();
  if (app.ipc_fd >= 0)
    close(app.ipc_fd);
  return app.success ? 0 : 1;
}
