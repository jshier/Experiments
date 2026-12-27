// nghttp2's session through its memory API, and cursed-http's h2.h, fed a server's frames as HTTPBytes' client is: no sockets. What
// they send is counted and dropped.

#define COPY_NOTHING NGHTTP2_NV_FLAG_NO_COPY_NAME | NGHTTP2_NV_FLAG_NO_COPY_VALUE
// cursed-http's client: a stream's window as large as the others'.
#define H2_CLIENT_WINDOW (32u << 20)
#include "../../../TestData/cursed-http/include/h2.h"
#include "connections.h"
#include "nghttp2/nghttp2.h"

static const uint8_t settings_acknowledged[9] = { 0, 0, 0, 4, 1, 0, 0, 0, 0 };

// MARK: - nghttp2

typedef struct {
    nghttp2_session *session;
    const http2_script *script;
    uint64_t total;
    size_t to_send, sent;
    int ended;
} nghttp2_client;

static int on_header(nghttp2_session *session, const nghttp2_frame *frame, nghttp2_rcbuf *name, nghttp2_rcbuf *value, uint8_t flags, void *user) {
    (void)session, (void)frame, (void)flags;
    nghttp2_vec n = nghttp2_rcbuf_get_buf(name), v = nghttp2_rcbuf_get_buf(value);
    ((nghttp2_client *)user)->total += field_weight(n.base, v.base, v.len);
    return 0;
}

static int on_data(nghttp2_session *session, uint8_t flags, int32_t stream, const uint8_t *data, size_t length, void *user) {
    (void)session, (void)flags, (void)stream, (void)data;
    ((nghttp2_client *)user)->total += length;
    return 0;
}

static int on_close(nghttp2_session *session, int32_t stream, uint32_t error, void *user) {
    (void)session, (void)stream;
    ((nghttp2_client *)user)->ended = error == 0;
    return 0;
}

static nghttp2_ssize read_body(nghttp2_session *session, int32_t stream, uint8_t *buffer, size_t length, uint32_t *flags, nghttp2_data_source *source,
                               void *user) {
    (void)session, (void)stream, (void)buffer, (void)source;
    nghttp2_client *client = user;
    size_t n = client->to_send < length ? client->to_send : length;
    client->to_send -= n;
    *flags = NGHTTP2_DATA_FLAG_NO_COPY | (client->to_send ? 0 : NGHTTP2_DATA_FLAG_EOF);
    return (nghttp2_ssize)n;
}

/// The body isn't copied: this is told to send it, after the frame's header.
static int send_body(nghttp2_session *session, nghttp2_frame *frame, const uint8_t *header, size_t length, nghttp2_data_source *source, void *user) {
    (void)session, (void)frame, (void)header, (void)source;
    ((nghttp2_client *)user)->sent += length;
    return 0;
}

static int nghttp2_receive(nghttp2_client *client, const uint8_t *bytes, size_t count) {
    return nghttp2_session_mem_recv2(client->session, bytes, count) == (nghttp2_ssize)count;
}

static int nghttp2_flush(nghttp2_client *client) {
    for (;;) {
        const uint8_t *bytes;
        nghttp2_ssize n = nghttp2_session_mem_send2(client->session, &bytes);
        if (n <= 0) return n == 0;
    }
}

void *nghttp2_client_new(const http2_script *script) {
    nghttp2_client *client = calloc(1, sizeof *client);
    nghttp2_session_callbacks *callbacks;
    nghttp2_session_callbacks_new(&callbacks);
    nghttp2_session_callbacks_set_on_header_callback2(callbacks, on_header);
    nghttp2_session_callbacks_set_on_data_chunk_recv_callback(callbacks, on_data);
    nghttp2_session_callbacks_set_on_stream_close_callback(callbacks, on_close);
    nghttp2_session_callbacks_set_send_data_callback(callbacks, send_body);
    client->script = script;
    if (nghttp2_session_client_new(&client->session, callbacks, client) != 0) return NULL;
    nghttp2_session_callbacks_del(callbacks);
    // HTTPBytes' settings.
    const nghttp2_settings_entry entries[] = {
        { NGHTTP2_SETTINGS_ENABLE_PUSH, 0 }, { NGHTTP2_SETTINGS_INITIAL_WINDOW_SIZE, 32 << 20 }, { NGHTTP2_SETTINGS_HEADER_TABLE_SIZE, 4096 },
    };
    if (nghttp2_submit_settings(client->session, NGHTTP2_FLAG_NONE, entries, 3) != 0) return NULL;
    if (nghttp2_session_set_local_window_size(client->session, NGHTTP2_FLAG_NONE, 0, 64 << 20) != 0) return NULL;
    if (!nghttp2_flush(client) || !nghttp2_receive(client, script->settings.bytes, script->settings.count)) return NULL;
    if (!nghttp2_receive(client, settings_acknowledged, 9) || !nghttp2_flush(client)) return NULL;
    return client;
}

uint64_t nghttp2_client_exchanges(void *context, size_t count) {
    static const nghttp2_nv request[] = REQUEST("GET");
    nghttp2_client *client = context;
    const server_frames *response = &client->script->response;
    client->total = 0;
    for (size_t i = 0; i < count; i++) {
        client->ended = 0;
        int32_t stream = nghttp2_submit_request2(client->session, NULL, request, 6, NULL, NULL);
        if (stream < 0 || !nghttp2_flush(client)) return 0;
        address(response, (uint32_t)stream);
        if (!nghttp2_receive(client, response->bytes, response->count) || !client->ended) return 0;
    }
    return client->total;
}

uint64_t nghttp2_client_download(void *context) {
    static const nghttp2_nv request[] = REQUEST("GET");
    nghttp2_client *client = context;
    const http2_script *script = client->script;
    client->total = 0;
    client->ended = 0;
    int32_t stream = nghttp2_submit_request2(client->session, NULL, request, 6, NULL, NULL);
    if (stream < 0 || !nghttp2_flush(client)) return 0;
    address(&script->head, (uint32_t)stream);
    address(&script->data, (uint32_t)stream);
    address(&script->last_data, (uint32_t)stream);
    if (!nghttp2_receive(client, script->head.bytes, script->head.count)) return 0;
    for (int i = 0; i < ROUNDS; i++) {
        if (!nghttp2_receive(client, script->data.bytes, script->data.count) || !nghttp2_flush(client)) return 0;
    }
    return nghttp2_receive(client, script->last_data.bytes, script->last_data.count) && client->ended ? client->total : 0;
}

uint64_t nghttp2_client_upload(void *context) {
    static const nghttp2_nv request[] = REQUEST("POST");
    static const nghttp2_data_provider2 body = { .read_callback = read_body };
    nghttp2_client *client = context;
    const http2_script *script = client->script;
    client->to_send = BODY;
    client->sent = 0;
    client->ended = 0;
    int32_t stream = nghttp2_submit_request2(client->session, NULL, request, 6, &body, NULL);
    if (stream < 0) return 0;
    address(&script->response, (uint32_t)stream);
    address(&script->windows, (uint32_t)stream);
    for (;;) {
        if (!nghttp2_flush(client)) return 0;
        if (client->sent == BODY) break;
        if (!nghttp2_receive(client, script->windows.bytes, script->windows.count)) return 0;
    }
    return nghttp2_receive(client, script->response.bytes, script->response.count) && client->ended ? client->sent : 0;
}

// MARK: - cursed-http

typedef struct {
    h2_conn connection;
    h2_scratch scratch;
    const http2_script *script;
    uint64_t total;
    int ended;
    uint8_t out[1 << 16];
} cursed_client;

static int cursed_on_response(h2_conn *connection, uint32_t stream, const h2_response *response, int is_end, void *user) {
    (void)connection, (void)stream, (void)is_end;
    cursed_client *client = user;
    client->total += (uint64_t)response->status;
    for (int i = 0; i < response->nfields; i++) client->total += response->fields[i].vlen;
    return 0;
}

static int cursed_on_data(h2_conn *connection, uint32_t stream, const uint8_t *data, size_t length, int is_end, void *user) {
    (void)connection, (void)stream, (void)data, (void)is_end;
    ((cursed_client *)user)->total += length;
    return 0;
}

static void cursed_on_close(h2_conn *connection, uint32_t stream, uint32_t error, void *user) {
    (void)connection, (void)stream;
    ((cursed_client *)user)->ended = error == 0;
}

static int cursed_receive(cursed_client *client, const uint8_t *bytes, size_t count) {
    return h2_recv(&client->connection, &client->scratch, bytes, count) == (int)count;
}

static size_t cursed_flush(cursed_client *client) {
    size_t sent = 0, n;
    while ((n = h2_send(&client->connection, client->out, sizeof client->out)) != 0) sent += n;
    return sent;
}

static int cursed_submit(cursed_client *client, int is_post, const uint8_t *body, size_t length) {
    static const hp_field fields[] = {
        { .name = (const uint8_t *)"user-agent", .value = (const uint8_t *)"benchmark/1.0", .nlen = 10, .vlen = 13 },
        { .name = (const uint8_t *)"accept", .value = (const uint8_t *)"*/*", .nlen = 6, .vlen = 3 },
    };
    const h_request request = {
        .method = (const uint8_t *)(is_post ? "POST" : "GET"), .scheme = (const uint8_t *)"https", .authority = (const uint8_t *)"example.com",
        .path = (const uint8_t *)"/index.html", .method_len = is_post ? 4 : 3, .scheme_len = 5, .authority_len = 11, .path_len = 11,
        .fields = fields, .nfields = 2, .content_length = -1,
    };
    client->ended = 0;
    return h2_submit(&client->connection, &request, body, length, 1);
}

void *cursed_h2_client_new(const http2_script *script) {
    static const h2_callbacks callbacks = { .on_response = cursed_on_response, .on_data = cursed_on_data, .on_close = cursed_on_close };
    cursed_client *client = calloc(1, sizeof *client);
    client->script = script;
    h2_init_client(&client->connection, &callbacks, client);
    cursed_flush(client);
    if (!cursed_receive(client, script->settings.bytes, script->settings.count) || !cursed_receive(client, settings_acknowledged, 9)) return NULL;
    cursed_flush(client);
    return client;
}

uint64_t cursed_h2_client_exchanges(void *context, size_t count) {
    cursed_client *client = context;
    const server_frames *response = &client->script->response;
    client->total = 0;
    for (size_t i = 0; i < count; i++) {
        int stream = cursed_submit(client, 0, NULL, 0);
        if (stream < 0) return 0;
        cursed_flush(client);
        address(response, (uint32_t)stream);
        if (!cursed_receive(client, response->bytes, response->count) || !client->ended) return 0;
    }
    return client->total;
}

uint64_t cursed_h2_client_download(void *context) {
    cursed_client *client = context;
    const http2_script *script = client->script;
    client->total = 0;
    int stream = cursed_submit(client, 0, NULL, 0);
    if (stream < 0) return 0;
    cursed_flush(client);
    address(&script->head, (uint32_t)stream);
    address(&script->data, (uint32_t)stream);
    address(&script->last_data, (uint32_t)stream);
    if (!cursed_receive(client, script->head.bytes, script->head.count)) return 0;
    for (int i = 0; i < ROUNDS; i++) {
        if (!cursed_receive(client, script->data.bytes, script->data.count)) return 0;
        cursed_flush(client);
    }
    return cursed_receive(client, script->last_data.bytes, script->last_data.count) && client->ended ? client->total : 0;
}

uint64_t cursed_h2_client_upload(void *context) {
    static uint8_t *body;
    if (!body) body = calloc(1, BODY);
    cursed_client *client = context;
    const http2_script *script = client->script;
    int stream = cursed_submit(client, 1, body, BODY);
    if (stream < 0) return 0;
    address(&script->response, (uint32_t)stream);
    address(&script->windows, (uint32_t)stream);
    // (What it sends is frames and headers together: a stream still open, with nothing to write, waits for its window.)
    const h2_stream *state = h2__find(&client->connection, (uint32_t)stream);
    for (;;) {
        cursed_flush(client);
        if (!state || state->flags & H2_ST_LOCAL_END) break;
        if (!cursed_receive(client, script->windows.bytes, script->windows.count)) return 0;
    }
    return cursed_receive(client, script->response.bytes, script->response.count) && client->ended ? BODY : 0;
}
